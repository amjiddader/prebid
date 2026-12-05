#!/usr/bin/env bash
# Prebid Server + Prebid Cache + Redis + nginx (behind Cloudflare) on a plain Ubuntu/Debian VPS.
# No Docker, no database. Run from a checkout of this repo:  sudo bash setup.sh --help
set -Eeuo pipefail
shopt -s nullglob
shopt -u patsub_replacement 2>/dev/null || true
umask 022
TMP=""   # global on purpose: the EXIT trap runs after main() has returned

# Everything lives inside main() and the file ends with "main; exit", so bash has parsed the whole
# script before running it. That makes it safe for --update to `git pull` a newer setup.sh mid-run.

main() {
  local REPO_DIR
  REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  local SELF="$REPO_DIR/$(basename "${BASH_SOURCE[0]}")"
  local -a ORIG_ARGS=("$@")

  # ------------------------------------------------------------------ constants
  local ETC=/etc/prebid
  local DEPLOYED_ENV=$ETC/prebid.env
  local PBS_ETC=/etc/prebid-server
  local PBC_ETC=/etc/prebid-cache
  local SSL_DIR=/etc/ssl/cloudflare
  local NGINX_CONF=/etc/nginx/conf.d/prebid-ads.conf
  local NGINX_REALIP=/etc/nginx/conf.d/00-cloudflare-realip.conf
  local ADMIN_HTPASSWD=/etc/nginx/prebid-admin.htpasswd
  local REDIS_CONF=/etc/redis/redis.conf
  local CF_SCRIPT=/usr/local/sbin/prebid-refresh-cf-ips
  local CF_SNAPSHOT=/usr/local/share/prebid/cloudflare-ips.txt
  local BACKUP_DIR="/var/backups/prebid/$(date +%Y%m%d-%H%M%S)"
  local LOCK_FILE=/run/prebid-setup.lock

  # ------------------------------------------------------------------ state
  local MODE="" DRY=0 NO_PULL=0 ENV_ARG=""
  local ARCH=""
  local -A DEF=() DEP=() OVR=() ENV=()
  local -a FATAL=() BLOCKERS=() HEALTH_FAIL=() RB=()
  local CH_PBS=0 CH_PBC=0 CH_REDIS=0 CH_NGINX=0 CH_UNITS=0 FILE_CHANGED=0
  local PBS_DEB="" PBC_DEB=""

  # ------------------------------------------------------------------ output helpers
  local C_B="" C_G="" C_Y="" C_R="" C_0=""
  if [ -t 1 ]; then C_B=$'\e[1;34m' C_G=$'\e[32m' C_Y=$'\e[33m' C_R=$'\e[31m' C_0=$'\e[0m'; fi
  step()  { printf '\n%s==> %s%s\n' "$C_B" "$*" "$C_0"; }
  ok()    { printf '  %s=%s %s\n' "$C_G" "$C_0" "$*"; }
  chg()   { if [ "$DRY" -eq 1 ]; then printf '  %s~%s would: %s\n' "$C_Y" "$C_0" "$*"; else printf '  %s+%s %s\n' "$C_G" "$C_0" "$*"; fi; }
  warn()  { printf '  %s!%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
  info()  { printf '    %s\n' "$*"; }
  die()   { printf '%sERROR:%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }
  run()   { if [ "$DRY" -eq 1 ]; then printf '  %s[dry-run]%s %s\n' "$C_Y" "$C_0" "$*"; else "$@"; fi; }

  usage() {
    cat <<'EOF'
Prebid Server + Prebid Cache + Redis + nginx (Cloudflare origin) installer.

Usage: bash setup.sh COMMAND [OPTIONS]

Commands (exactly one):
  --install     First-time or repeat setup. Installs packages (nginx, redis), the prebid .deb files
                from debs/, config files, Cloudflare certificate, nginx site; starts everything.
                Safe to re-run: unchanged files are left alone, changed ones are backed up first.
  --update      Roll out a newer repo state. Runs `git pull --ff-only`, installs newer .deb files,
                re-syncs configs, certs and nginx, and restarts only what changed.
                Requires a previous --install.
  --check       Read only. Validates env values, certificate, .deb files and shows service status.
  --help, -h    This text.

Options:
  --dry-run     Show every action, change nothing (works without root). Combine with --install,
                --update or --check. Exits 1 if a real run would be blocked (e.g. empty certificate).
  --env FILE    Extra overrides file (KEY=VALUE), applied on top of ./.env.
  --no-pull     With --update: skip git pull.

Configuration
  ./.env (in the repo) is the one settings file: every option, with defaults and secrets. Empty = unset.
  Precedence: --env FILE  >  ./.env (non-empty values)  >  /etc/prebid/prebid.env (deployed).
  Values only the server knows (generated passwords) stay in /etc/prebid/prebid.env.
  The merged result is stored in /etc/prebid/prebid.env (root, mode 600). Per-service files:
  /etc/prebid/prebid-server.env and /etc/prebid/prebid-cache.env (read by systemd).
  Change a setting: edit ./.env in the repo, then run --update (add --no-pull to skip git pull).
  Add a provider/bidder: see guide.md.

Files placed on the server
  /etc/prebid/*.env                  settings (see above)
  /etc/prebid-server/                pbs.yaml, default-request.json, stored/ (JSON, no database)
  /usr/share/prebid-server/static/bidder-info/<name>.yaml   custom bidders (config/prebid-server/bidders/)
  /etc/prebid-cache/config.yaml
  /etc/ssl/cloudflare/<domain>.pem|key
  /etc/nginx/conf.d/prebid-ads.conf  and 00-cloudflare-realip.conf (real client IP from Cloudflare)
  /etc/redis/redis.conf              managed block appended (loopback, password, no persistence)
  Backups of anything replaced:      /var/backups/prebid/<timestamp>/

Examples
  bash setup.sh --install --dry-run
  sudo bash setup.sh --install
  sudo bash setup.sh --update
  bash setup.sh --check
EOF
  }

  # ------------------------------------------------------------------ args
  while [ $# -gt 0 ]; do
    case "$1" in
      --install|--update|--check)
        [ -z "$MODE" ] || die "only one of --install/--update/--check allowed"
        MODE="${1#--}"; shift ;;
      --dry-run|--dryrun) DRY=1; shift ;;
      --no-pull) NO_PULL=1; shift ;;
      --env) [ $# -ge 2 ] || die "--env needs a file"; ENV_ARG="$2"; shift 2 ;;
      --help|-h) usage; return 0 ;;
      *) usage >&2; die "unknown option: $1" ;;
    esac
  done
  [ -n "$MODE" ] || { usage >&2; return 2; }
  [ "$MODE" != check ] || DRY=1   # --check never changes anything

  [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 3 ]; } \
    || die "bash >= 4.3 required"

  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  trap 'printf "%sFailed at line %s.%s Files replaced so far were backed up in %s\n" "$C_R" "$LINENO" "$C_0" "$BACKUP_DIR" >&2' ERR

  # ------------------------------------------------------------------ env handling
  parse_env() { # file -> "KEY<TAB>VALUE" lines
    local file="$1" line k v n=0
    while IFS= read -r line || [ -n "$line" ]; do
      n=$((n + 1))
      line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
      { [ -z "$line" ] || [[ $line == \#* ]]; } && continue
      line="${line#export }"
      if [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
        k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
        if [[ $v == \"*\" ]]; then v="${v:1:${#v}-2}"
        elif [[ $v == \'*\' ]]; then v="${v:1:${#v}-2}"
        else v="${v%%[[:space:]]#*}"; v="${v%"${v##*[![:space:]]}"}"; fi
        printf '%s\t%s\n' "$k" "$v"
      else
        warn "$file:$n is not KEY=VALUE, ignored" >&2
      fi
    done < "$file"
  }

  load_env() { # file target-assoc skip-empty(0|1)
    local -n _t="$2"; local k v
    while IFS=$'\t' read -r k v; do
      if [ "$3" = 1 ] && [ -z "$v" ]; then continue; fi
      _t[$k]="$v"
    done < <(parse_env "$1")
  }

  merge_env() {
    local def="$REPO_DIR/.env" k
    [ -r "$def" ] || die "missing $def (the settings file)"
    load_env "$def" DEF 0
    if [ "$(( 0$(stat -c '%a' "$def") & 7 ))" -ne 0 ]; then
      warn "$def is readable by other users on this machine: chmod 600 $def"
    fi

    if [ -e "$DEPLOYED_ENV" ]; then
      if [ -r "$DEPLOYED_ENV" ]; then load_env "$DEPLOYED_ENV" DEP 1
      elif [ "$DRY" -eq 1 ]; then warn "$DEPLOYED_ENV exists but is not readable here (run with sudo to include it)"
      else die "cannot read $DEPLOYED_ENV"; fi
    fi

    if [ -n "$ENV_ARG" ]; then
      [ -r "$ENV_ARG" ] || die "--env file not readable: $ENV_ARG"
      load_env "$ENV_ARG" OVR 1
      info "extra overrides from $ENV_ARG"
    fi

    # --env > ./.env (non-empty) > deployed (e.g. generated passwords) > empty
    for k in "${!DEF[@]}" "${!DEP[@]}" "${!OVR[@]}"; do
      if [ -n "${OVR[$k]:-}" ]; then ENV[$k]="${OVR[$k]}"
      elif [ -n "${DEF[$k]:-}" ]; then ENV[$k]="${DEF[$k]}"
      elif [ -n "${DEP[$k]:-}" ]; then ENV[$k]="${DEP[$k]}"
      else ENV[$k]=""; fi
    done
  }

  fatal() { FATAL+=("$*"); }
  blocker() { BLOCKERS+=("$*"); }

  validate_env() {
    local k v
    for k in "${!ENV[@]}"; do
      v="${ENV[$k]}"
      if [[ $v == *'"'* || $v == *'\'* || $v == *$'\n'* || $v == *$'\r'* ]]; then
        fatal "$k: value must not contain double quotes, backslashes or newlines"
      fi
    done
    local host_re='^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$'
    ENV[DOMAIN]="${ENV[DOMAIN]:-}"; ENV[DOMAIN]="${ENV[DOMAIN],,}"
    [[ ${ENV[DOMAIN]:-} =~ $host_re ]] || fatal "DOMAIN '${ENV[DOMAIN]:-}' is not a valid hostname"
    if [ -n "${ENV[COOKIE_DOMAIN]:-}" ]; then
      ENV[COOKIE_DOMAIN]="${ENV[COOKIE_DOMAIN],,}"
      [[ ${ENV[COOKIE_DOMAIN]} =~ $host_re ]] || fatal "COOKIE_DOMAIN '${ENV[COOKIE_DOMAIN]}' is not a valid hostname"
      case ".${ENV[DOMAIN]}" in *".${ENV[COOKIE_DOMAIN]}") ;; *) fatal "COOKIE_DOMAIN must be DOMAIN or a parent of it" ;; esac
    fi
    local p
    for p in PBS_PORT PBS_ADMIN_PORT PBC_PORT PBC_ADMIN_PORT REDIS_PORT SSH_PORT; do
      if ! [[ ${ENV[$p]:-} =~ ^[0-9]+$ ]] || [ "${ENV[$p]}" -lt 1 ] || [ "${ENV[$p]}" -gt 65535 ]; then
        fatal "$p must be a port number (1-65535), got '${ENV[$p]:-}'"
      fi
    done
    local -A seen=()
    for p in PBS_PORT PBS_ADMIN_PORT PBC_PORT PBC_ADMIN_PORT REDIS_PORT; do
      [ -n "${seen[${ENV[$p]:-x}]:-}" ] && fatal "$p and ${seen[${ENV[$p]}]} use the same port ${ENV[$p]}"
      seen[${ENV[$p]:-x}]="$p"
    done
    case "${ENV[REDIS_HOST]:-}" in 127.0.0.1|localhost|::1) ;; *) fatal "REDIS_HOST must be loopback (127.0.0.1/localhost/::1): Redis is never exposed" ;; esac
    if [ -n "${ENV[REDIS_PASSWORD]:-}" ] && ! [[ ${ENV[REDIS_PASSWORD]} =~ ^[A-Za-z0-9._~+=@^*-]{12,128}$ ]]; then
      fatal "REDIS_PASSWORD must be 12-128 chars of A-Z a-z 0-9 . _ ~ + = @ ^ * - (or empty to auto-generate)"
    fi
    [[ ${ENV[REDIS_MAXMEMORY]:-} =~ ^[0-9]+([kKmMgG][bB]?)?$ ]] || fatal "REDIS_MAXMEMORY like 256mb, got '${ENV[REDIS_MAXMEMORY]:-}'"
    [[ ${ENV[CLIENT_MAX_BODY_SIZE]:-} =~ ^[0-9]+[kKmM]?$ ]] || fatal "CLIENT_MAX_BODY_SIZE like 1m, got '${ENV[CLIENT_MAX_BODY_SIZE]:-}'"
    [[ ${ENV[RATE_LIMIT_RPS]:-} =~ ^[0-9]+$ ]] && [ "${ENV[RATE_LIMIT_RPS]}" -ge 1 ] || fatal "RATE_LIMIT_RPS must be a positive integer"
    [[ ${ENV[RATE_LIMIT_BURST]:-} =~ ^[0-9]+$ ]] || fatal "RATE_LIMIT_BURST must be a non-negative integer"
    case "${ENV[PBS_GDPR_DEFAULT_VALUE]:-}" in 0|1) ;; *) fatal "PBS_GDPR_DEFAULT_VALUE must be 0 or 1" ;; esac
    for p in CF_IPS_AUTO_REFRESH FIREWALL_CLOUDFLARE_ONLY ADMIN_ENABLED ADMIN_PPROF; do
      case "${ENV[$p]:-}" in yes|no) ;; *) fatal "$p must be yes or no" ;; esac
    done
    [[ ${ENV[ADMIN_USER]:-} =~ ^[A-Za-z0-9._-]{3,32}$ ]] || fatal "ADMIN_USER must be 3-32 chars of A-Z a-z 0-9 . _ -"
    if [ -n "${ENV[ADMIN_PASSWORD]:-}" ] && ! [[ ${ENV[ADMIN_PASSWORD]} =~ ^[A-Za-z0-9._~+=@^*-]{12,128}$ ]]; then
      fatal "ADMIN_PASSWORD must be 12-128 chars of A-Z a-z 0-9 . _ ~ + = @ ^ * - (or empty to auto-generate)"
    fi
    if [ -n "${ENV[ADMIN_ALLOW_IPS]:-}" ]; then
      local ip
      IFS=',' read -r -a _ips <<<"${ENV[ADMIN_ALLOW_IPS]// /}"
      for ip in "${_ips[@]}"; do
        [[ $ip =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ ]] || fatal "ADMIN_ALLOW_IPS entry '$ip' is not an IP or CIDR"
      done
    fi
    local b U url_re='^https?://[A-Za-z0-9._~:/?#@!&()*+,=%-]+$'
    for b in $(custom_bidders); do
      U="${b^^}"
      [[ $b =~ ^[a-z0-9]+$ ]] || fatal "bidder file '$b.yaml': name must be lowercase letters/digits only"
      case "${ENV[${U}_ENABLED]:-no}" in
        no) ;;
        yes)
          [[ ${ENV[${U}_ENDPOINT]:-} =~ $url_re ]] \
            || fatal "${U}_ENDPOINT must be the provider's OpenRTB URL (http/https) when ${U}_ENABLED=yes"
          [[ ${ENV[${U}_ENDPOINT]:-} != *.invalid* ]] || fatal "${U}_ENDPOINT is still the placeholder"
          ;;
        *) fatal "${U}_ENABLED must be yes or no" ;;
      esac
    done
    [ -n "${ENV[CF_CERT_FILE]:-}" ] && [ -n "${ENV[CF_KEY_FILE]:-}" ] || fatal "CF_CERT_FILE and CF_KEY_FILE must be set"
  }

  custom_bidders() { # names of config/prebid-server/bidders/*.yaml, one per line
    local f
    for f in "$REPO_DIR"/config/prebid-server/bidders/*.yaml; do basename "$f" .yaml; done
  }

  abs_path() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$REPO_DIR" "$1" ;; esac; }

  # ------------------------------------------------------------------ checks that block a real run
  check_certs() {
    local cert key
    cert="$(abs_path "${ENV[CF_CERT_FILE]}")"; key="$(abs_path "${ENV[CF_KEY_FILE]}")"
    if [ ! -s "$cert" ]; then blocker "certificate is missing or empty: $cert (paste the Cloudflare Origin certificate)"; return; fi
    if [ ! -s "$key" ]; then blocker "private key is missing or empty: $key (paste the Cloudflare Origin private key)"; return; fi
    command -v openssl >/dev/null 2>&1 || { warn "openssl not installed yet, certificate not validated"; return; }
    if ! openssl x509 -in "$cert" -noout >/dev/null 2>&1; then blocker "$cert is not a valid PEM certificate"; return; fi
    if ! openssl pkey -in "$key" -noout -passin pass: >/dev/null 2>&1 </dev/null; then
      blocker "$key is not a valid unencrypted PEM private key"; return
    fi
    if [ "$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null)" != "$(openssl pkey -in "$key" -pubout -passin pass: 2>/dev/null </dev/null)" ]; then
      blocker "certificate and private key do not belong together"; return
    fi
    if ! openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1; then blocker "certificate has expired"; return; fi
    if ! openssl x509 -in "$cert" -noout -checkend $((14 * 86400)) >/dev/null 2>&1; then warn "certificate expires in under 14 days"; fi
    if ! openssl x509 -in "$cert" -noout -checkhost "${ENV[DOMAIN]}" 2>/dev/null | grep -q 'does match'; then
      blocker "certificate does not cover ${ENV[DOMAIN]}"; return
    fi
    ok "certificate valid for ${ENV[DOMAIN]}, expires $(openssl x509 -in "$cert" -noout -enddate | cut -d= -f2)"
  }

  pick_deb() { # package -> newest deb path for this arch (empty if none)
    local -a f=("$REPO_DIR"/debs/"$1"_*_"$ARCH".deb)
    [ "${#f[@]}" -gt 0 ] && printf '%s\n' "${f[@]}" | sort -V | tail -n 1
  }

  preflight() {
    step "Preflight"
    if [ "$DRY" -eq 0 ] && [ "$EUID" -ne 0 ]; then die "run as root: sudo bash setup.sh --$MODE"; fi
    local c
    for c in dpkg dpkg-deb systemctl curl openssl; do
      if ! command -v "$c" >/dev/null 2>&1; then
        if [ "$DRY" -eq 1 ] || [ "$c" = curl ] || [ "$c" = openssl ]; then warn "'$c' not found (installed by --install)"; else die "'$c' not found"; fi
      fi
    done
    if [ -r /etc/os-release ]; then
      # shellcheck disable=SC1091
      . /etc/os-release
      case "${ID:-}" in ubuntu|debian) ok "OS: ${PRETTY_NAME:-$ID}" ;; *) warn "untested OS '${ID:-unknown}' (built for Ubuntu/Debian)" ;; esac
    fi
    ARCH="$(dpkg --print-architecture 2>/dev/null || true)"
    case "$ARCH" in amd64|arm64) ok "architecture: $ARCH" ;; *) fatal "unsupported architecture '$ARCH' (amd64 and arm64 are built)" ;; esac

    merge_env
    validate_env
    if [ "${#FATAL[@]}" -gt 0 ]; then
      printf '%sInvalid configuration:%s\n' "$C_R" "$C_0" >&2
      printf '  - %s\n' "${FATAL[@]}" >&2
      exit 1
    fi
    ok "configuration valid (domain ${ENV[DOMAIN]})"

    local f
    for f in config/prebid-server/pbs.yaml config/prebid-server/default-request.json config/prebid-cache/config.yaml \
             config/nginx/ads.conf.template config/nginx/cloudflare-ips.txt config/redis/prebid-cache.conf \
             config/nginx/admin.location.template scripts/refresh-cloudflare-ips.sh; do
      [ -e "$REPO_DIR/$f" ] || die "repo file missing: $f"
    done
    [ -d "$REPO_DIR/config/prebid-server/bidders" ] || die "repo dir missing: config/prebid-server/bidders"
    [ -d "$REPO_DIR/config/prebid-server/stored" ] || die "repo dir missing: config/prebid-server/stored"

    PBS_DEB="$(pick_deb prebid-server || true)"; PBC_DEB="$(pick_deb prebid-cache || true)"
    [ -n "$PBS_DEB" ] || blocker "no debs/prebid-server_*_${ARCH}.deb (run the build-deb workflow, then git pull)"
    [ -n "$PBC_DEB" ] || blocker "no debs/prebid-cache_*_${ARCH}.deb (run the build-deb workflow, then git pull)"
    [ -z "$PBS_DEB" ] || ok "$(basename "$PBS_DEB")"
    [ -z "$PBC_DEB" ] || ok "$(basename "$PBC_DEB")"

    check_certs

    if [ "${#BLOCKERS[@]}" -gt 0 ]; then
      printf '%sBlocking issues:%s\n' "$C_R" "$C_0" >&2
      printf '  - %s\n' "${BLOCKERS[@]}" >&2
      if [ "$DRY" -eq 0 ]; then exit 1; fi
    fi
  }

  # ------------------------------------------------------------------ file helpers
  record_rb() { # tag dest : back up dest (if any) and remember how to undo
    local tag="$1" dest="$2" b="NONE"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
      b="$BACKUP_DIR$dest"
      mkdir -p "$(dirname "$b")"; cp -a "$dest" "$b"
    fi
    RB+=("$tag|$dest|$b")
  }

  rollback() { # tag
    local i e tag dest b
    for ((i = ${#RB[@]} - 1; i >= 0; i--)); do
      IFS='|' read -r tag dest b <<<"${RB[$i]}"
      [ "$tag" = "$1" ] || continue
      if [ "$b" = NONE ]; then rm -rf "$dest"; else rm -rf "$dest"; cp -a "$b" "$dest"; fi
      warn "restored $dest"
    done
  }

  install_file() { # src dest mode owner:group [tag]
    local src="$1" dest="$2" mode="$3" owner="$4" tag="${5:-misc}"
    FILE_CHANGED=0
    if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
      if [ "$(stat -c '%a %U:%G' "$dest")" != "$mode $owner" ]; then
        chg "fix mode/owner of $dest ($mode $owner)"
        run chmod "$mode" "$dest"; run chown "$owner" "$dest"
      else
        ok "unchanged $dest"
      fi
      return 0
    fi
    FILE_CHANGED=1
    if [ -e "$dest" ]; then chg "update $dest (backup in $BACKUP_DIR)"; else chg "create $dest"; fi
    if [ "$DRY" -eq 0 ]; then
      record_rb "$tag" "$dest"
      install -D -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$src" "$dest"
    fi
  }

  install_content() { # content dest mode owner [tag]
    local f="$TMP/gen.$RANDOM$RANDOM"
    printf '%s\n' "$1" > "$f"
    install_file "$f" "${@:2}"
  }

  sync_dir() { # src dest tag : make dest an exact copy of src (JSON data dirs)
    local src="$1" dest="$2" tag="$3"
    FILE_CHANGED=0
    if [ -d "$dest" ] && diff -rq "$src" "$dest" >/dev/null 2>&1; then ok "unchanged $dest/"; return 0; fi
    FILE_CHANGED=1
    if [ -d "$dest" ]; then chg "replace $dest/ (backup in $BACKUP_DIR)"; else chg "create $dest/"; fi
    if [ "$DRY" -eq 0 ]; then
      record_rb "$tag" "$dest"
      rm -rf "$dest"; mkdir -p "$dest"; cp -a "$src/." "$dest/"
      find "$dest" -type d -exec chmod 755 {} +; find "$dest" -type f -exec chmod 644 {} +
      chown -R root:root "$dest"
    fi
  }

  render() { # template -> stdout, substitutes @@KEY@@ from ENV plus extra "KEY=VALUE" args
    local tpl="$1" c; c="$(<"$1")"; shift
    local k v kv
    for k in "${!ENV[@]}"; do c="${c//@@$k@@/${ENV[$k]}}"; done
    for kv in "$@"; do k="${kv%%=*}"; v="${kv#*=}"; c="${c//@@$k@@/$v}"; done
    if [[ $c =~ @@[A-Z_]+@@ ]]; then die "unresolved placeholder ${BASH_REMATCH[0]} in $tpl"; fi
    printf '%s' "$c"
  }

  # ------------------------------------------------------------------ steps
  step_git_pull() {
    [ "$MODE" = update ] && [ "$NO_PULL" -eq 0 ] || return 0
    step "Pull latest repo state"
    if [ ! -d "$REPO_DIR/.git" ]; then warn "not a git checkout, skipping pull"; return 0; fi
    if [ "$DRY" -eq 1 ]; then run git -C "$REPO_DIR" pull --ff-only; return 0; fi
    local before after
    before="$(sha256sum "$SELF" | cut -d' ' -f1)"
    git -C "$REPO_DIR" pull --ff-only || die "git pull failed (local changes or diverged history). Fix it or use --no-pull."
    after="$(sha256sum "$SELF" | cut -d' ' -f1)"
    if [ "$before" != "$after" ]; then
      ok "setup.sh itself changed, restarting with the new version"
      exec bash "$SELF" "${ORIG_ARGS[@]}" --no-pull
    fi
  }

  step_packages() {
    step "System packages"
    local -a need=(nginx redis-server curl ca-certificates openssl) missing=()
    [ "${ENV[FIREWALL_CLOUDFLARE_ONLY]}" = yes ] && need+=(ufw)
    local p
    for p in "${need[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
    if [ "${#missing[@]}" -eq 0 ]; then ok "all present: ${need[*]}"; return 0; fi
    chg "apt install ${missing[*]}"
    if [ "$DRY" -eq 0 ]; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y -qq --no-install-recommends "${missing[@]}"
    fi
  }

  install_deb() { # package deb-path flag-var-name
    local pkg="$1" deb="$2" new cur
    local -n _flag="$3"
    new="$(dpkg-deb -f "$deb" Version)"
    cur="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)"
    if [ "$cur" = "$new" ]; then ok "$pkg $new already installed"; return 0; fi
    chg "install $pkg ${cur:+$cur -> }$new"
    run dpkg -i "$deb"
    _flag=1; CH_UNITS=1
  }

  step_debs() {
    step "Prebid packages"
    install_deb prebid-server "$PBS_DEB" CH_PBS
    install_deb prebid-cache "$PBC_DEB" CH_PBC
    run install -d -m 750 -o root -g prebid "$ETC"
    run install -d -m 755 "$PBS_ETC" "$PBC_ETC"
  }

  gen_deployed_env() { # prints the merged env, laid out like ./.env
    local line k extra=() seen=" "
    while IFS= read -r line || [ -n "$line" ]; do
      if [[ $line =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)= ]]; then
        k="${BASH_REMATCH[2]}"; seen+="$k "
        printf '%s="%s"\n' "$k" "${ENV[$k]:-}"
      else
        printf '%s\n' "$line"
      fi
    done < "$REPO_DIR/.env"
    for k in $(printf '%s\n' "${!ENV[@]}" | sort); do
      [[ $seen == *" $k "* ]] || extra+=("$k")
    done
    if [ "${#extra[@]}" -gt 0 ]; then
      printf '\n# ---- extra keys carried over from the previous deploy / --env ----\n'
      for k in "${extra[@]}"; do printf '%s="%s"\n' "$k" "${ENV[$k]}"; done
    fi
  }

  gen_service_env() { # PBS|PBC
    local prefix="$1" k
    local -A o=()
    if [ "$prefix" = PBS ]; then
      if [ "${ENV[ADMIN_ENABLED]}" = no ]; then o[PBS_ADMIN_ENABLED]=false; fi
      o[PBS_EXTERNAL_URL]="https://${ENV[DOMAIN]}"
      [ -z "${ENV[COOKIE_DOMAIN]:-}" ] || o[PBS_HOST_COOKIE_DOMAIN]="${ENV[COOKIE_DOMAIN]}"
      o[PBS_CACHE_SCHEME]=http
      o[PBS_CACHE_HOST]="127.0.0.1:${ENV[PBC_PORT]}"
      o[PBS_EXTERNAL_CACHE_SCHEME]=https
      o[PBS_EXTERNAL_CACHE_HOST]="${ENV[DOMAIN]}"
      o[PBS_EXTERNAL_CACHE_PATH]=/cache
      local b U
      for b in $(custom_bidders); do
        U="${b^^}"
        if [ "${ENV[${U}_ENABLED]:-no}" = yes ]; then
          o[PBS_ADAPTERS_${U}_DISABLED]=false
          o[PBS_ADAPTERS_${U}_ENDPOINT]="${ENV[${U}_ENDPOINT]}"
        fi
      done
    else
      o[PBC_BACKEND_REDIS_HOST]="${ENV[REDIS_HOST]}"
      o[PBC_BACKEND_REDIS_PORT]="${ENV[REDIS_PORT]}"
      o[PBC_BACKEND_REDIS_PASSWORD]="${ENV[REDIS_PASSWORD]}"
    fi
    for k in "${!ENV[@]}"; do
      [[ $k == "${prefix}_"* ]] && [ -n "${ENV[$k]}" ] && o[$k]="${ENV[$k]}"
    done
    printf '# Generated by setup.sh from /etc/prebid/prebid.env. Do not edit.\n'
    for k in $(printf '%s\n' "${!o[@]}" | sort); do printf '%s="%s"\n' "$k" "${o[$k]}"; done
  }

  step_env() {
    step "Settings (/etc/prebid)"
    if [ -z "${ENV[REDIS_PASSWORD]:-}" ]; then
      if [ "$DRY" -eq 1 ]; then ENV[REDIS_PASSWORD]="dry-run-generated-password"
      else ENV[REDIS_PASSWORD]="$(openssl rand -hex 24)"; fi
      chg "generate REDIS_PASSWORD"
    fi
    if [ "${ENV[ADMIN_ENABLED]}" = yes ] && [ -z "${ENV[ADMIN_PASSWORD]:-}" ]; then
      if [ "$DRY" -eq 1 ]; then ENV[ADMIN_PASSWORD]="dry-run-generated-admin-password"
      else ENV[ADMIN_PASSWORD]="$(openssl rand -hex 16)"; fi
      chg "generate ADMIN_PASSWORD (kept in $DEPLOYED_ENV)"
    fi
    install_content "$(gen_deployed_env)" "$DEPLOYED_ENV" 600 root:root env
    install_content "$(gen_service_env PBS)" "$ETC/prebid-server.env" 640 root:prebid env
    [ "$FILE_CHANGED" -eq 1 ] && CH_PBS=1
    install_content "$(gen_service_env PBC)" "$ETC/prebid-cache.env" 640 root:prebid env
    [ "$FILE_CHANGED" -eq 1 ] && CH_PBC=1
    return 0
  }

  step_configs() {
    step "Prebid config files (from repo)"
    local c="$REPO_DIR/config"
    install_file "$c/prebid-server/pbs.yaml" "$PBS_ETC/pbs.yaml" 644 root:root cfg
    [ "$FILE_CHANGED" -eq 1 ] && CH_PBS=1
    install_file "$c/prebid-server/default-request.json" "$PBS_ETC/default-request.json" 644 root:root cfg
    [ "$FILE_CHANGED" -eq 1 ] && CH_PBS=1
    sync_dir "$c/prebid-server/stored" "$PBS_ETC/stored" cfg
    [ "$FILE_CHANGED" -eq 1 ] && CH_PBS=1
    install_file "$c/prebid-cache/config.yaml" "$PBC_ETC/config.yaml" 644 root:root cfg
    [ "$FILE_CHANGED" -eq 1 ] && CH_PBC=1
    sync_bidders
    return 0
  }

  # Custom bidders are bidder-info YAML files. Prebid Server only reads them from ./static/bidder-info
  # (relative to its working directory), next to the files shipped in the .deb.
  sync_bidders() {
    local dir=/usr/share/prebid-server/static/bidder-info manifest="$PBS_ETC/custom-bidders.list"
    local b old
    local -a names
    mapfile -t names < <(custom_bidders)
    for b in "${names[@]}"; do
      install_file "$REPO_DIR/config/prebid-server/bidders/$b.yaml" "$dir/$b.yaml" 644 root:root cfg
      [ "$FILE_CHANGED" -eq 1 ] && CH_PBS=1
    done
    if [ -r "$manifest" ]; then
      while IFS= read -r old; do
        [ -n "$old" ] || continue
        if ! printf '%s\n' "${names[@]}" | grep -qx "$old" && [ -f "$dir/$old.yaml" ]; then
          chg "remove custom bidder $old (no longer in repo)"
          run rm -f "$dir/$old.yaml"; CH_PBS=1
        fi
      done < "$manifest"
    fi
    install_content "$(printf '%s\n' "${names[@]}")" "$manifest" 644 root:root cfg
    return 0
  }

  step_redis() {
    step "Redis (loopback only, prebid-cache backend)"
    local block new="$TMP/redis.conf"
    block="# BEGIN prebid-managed (setup.sh)
$(render "$REPO_DIR/config/redis/prebid-cache.conf")
# END prebid-managed"
    if [ -f "$REDIS_CONF" ]; then
      awk '/^# BEGIN prebid-managed/{s=1} !s{print} /^# END prebid-managed/{s=0}' "$REDIS_CONF" > "$new"
    else
      : > "$new"
    fi
    printf '%s\n' "$block" >> "$new"
    local mode="640" owner="redis:redis"
    if [ -f "$REDIS_CONF" ]; then mode="$(stat -c '%a' "$REDIS_CONF")"; owner="$(stat -c '%U:%G' "$REDIS_CONF")"; fi
    install_file "$new" "$REDIS_CONF" "$mode" "$owner" redis
    [ "$FILE_CHANGED" -eq 1 ] && CH_REDIS=1
    return 0
  }

  step_certs() {
    step "Cloudflare origin certificate"
    local cert key d="${ENV[DOMAIN]}"
    cert="$(abs_path "${ENV[CF_CERT_FILE]}")"; key="$(abs_path "${ENV[CF_KEY_FILE]}")"
    run install -d -m 750 -o root -g root "$SSL_DIR"
    if [ -s "$cert" ] && [ -s "$key" ]; then
      install_file "$cert" "$SSL_DIR/$d.pem" 644 root:root nginx
      [ "$FILE_CHANGED" -eq 1 ] && CH_NGINX=1
      install_file "$key" "$SSL_DIR/$d.key" 600 root:root nginx
      [ "$FILE_CHANGED" -eq 1 ] && CH_NGINX=1
    else
      chg "install certificate and key (currently empty in the repo)"
    fi
    return 0
  }

  step_cf_ips() {
    step "Cloudflare real-IP trust list"
    install_file "$REPO_DIR/scripts/refresh-cloudflare-ips.sh" "$CF_SCRIPT" 755 root:root nginx
    install_file "$REPO_DIR/config/nginx/cloudflare-ips.txt" "$CF_SNAPSHOT" 644 root:root nginx
    if [ "$DRY" -eq 1 ]; then
      run "$CF_SCRIPT" --snapshot "$CF_SNAPSHOT" --no-reload
    else
      record_rb nginx "$NGINX_REALIP"
      if "$CF_SCRIPT" --snapshot "$CF_SNAPSHOT" --no-reload; then CH_NGINX=1
      else rollback nginx; die "could not generate $NGINX_REALIP"; fi
    fi

    local unit=/etc/systemd/system
    local svc="[Unit]
Description=Refresh Cloudflare IP ranges for nginx real-IP

[Service]
Type=oneshot
ExecStart=$CF_SCRIPT --snapshot $CF_SNAPSHOT"
    local tim="[Unit]
Description=Weekly Cloudflare IP range refresh

[Timer]
OnCalendar=weekly
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target"
    if [ "${ENV[CF_IPS_AUTO_REFRESH]}" = yes ]; then
      install_content "$svc" "$unit/prebid-cf-ips.service" 644 root:root units
      [ "$FILE_CHANGED" -eq 1 ] && CH_UNITS=1
      install_content "$tim" "$unit/prebid-cf-ips.timer" 644 root:root units
      [ "$FILE_CHANGED" -eq 1 ] && CH_UNITS=1
    elif [ -e "$unit/prebid-cf-ips.timer" ]; then
      chg "disable prebid-cf-ips.timer"
      run systemctl disable --now prebid-cf-ips.timer
    fi
    return 0
  }

  apr1() { # password [salt] : nginx-compatible apr1 hash, password via stdin (never in argv)
    if [ -n "${2:-}" ]; then printf '%s' "$1" | openssl passwd -apr1 -stdin -salt "$2"
    else printf '%s' "$1" | openssl passwd -apr1 -stdin; fi
  }

  step_admin_auth() {
    local f="$ADMIN_HTPASSWD" cur="" hash="" salt="" _a _b
    if [ "${ENV[ADMIN_ENABLED]}" != yes ]; then
      if [ -e "$f" ]; then chg "remove $f (ADMIN_ENABLED=no)"; run rm -f "$f"; CH_NGINX=1; fi
      return 0
    fi
    # Reuse the existing hash while the password is unchanged, so re-runs do not reload nginx.
    if [ -r "$f" ]; then
      cur="$(head -n 1 "$f")"
      if [ "${cur%%:*}" = "${ENV[ADMIN_USER]}" ]; then
        hash="${cur#*:}"
        IFS='$' read -r _a _b salt _ <<<"$hash"
        if [ -n "$salt" ] && [ "$(apr1 "${ENV[ADMIN_PASSWORD]}" "$salt")" = "$hash" ]; then cur="keep"; fi
      fi
    fi
    local grp=www-data
    getent group www-data >/dev/null 2>&1 || grp=nginx
    if [ "$cur" = keep ]; then
      install_content "${ENV[ADMIN_USER]}:$hash" "$f" 640 "root:$grp" nginx
    else
      install_content "${ENV[ADMIN_USER]}:$(apr1 "${ENV[ADMIN_PASSWORD]}")" "$f" 640 "root:$grp" nginx
    fi
    [ "$FILE_CHANGED" -eq 1 ] && CH_NGINX=1
    return 0
  }

  admin_block() { # prints the rendered admin locations (empty when disabled)
    [ "${ENV[ADMIN_ENABLED]}" = yes ] || return 0
    local paths='version|currency/rates' link='' guard ip
    if [ "${ENV[ADMIN_PPROF]}" = yes ]; then paths+='|debug/pprof/.*'; link='<li><a href="/admin/debug/pprof/">pprof</a>'; fi
    guard="        auth_basic \"Prebid admin\";
        auth_basic_user_file $ADMIN_HTPASSWD;"
    if [ -n "${ENV[ADMIN_ALLOW_IPS]:-}" ]; then
      local -a ips
      IFS=',' read -r -a ips <<<"${ENV[ADMIN_ALLOW_IPS]// /}"
      for ip in "${ips[@]}"; do guard+=$'\n'"        allow $ip;"; done
      guard+=$'\n'"        deny all;"
    fi
    guard+="
        limit_req zone=admin_rl burst=10 nodelay;
        add_header Cache-Control \"no-store\" always;"
    render "$REPO_DIR/config/nginx/admin.location.template" "ADMIN_GUARD=$guard" "ADMIN_PATHS=$paths" "ADMIN_PPROF_LINK=$link"
  }

  step_nginx() {
    step "nginx site for ${ENV[DOMAIN]}"
    step_admin_auth
    install_content "$(render "$REPO_DIR/config/nginx/ads.conf.template" \
      "SSL_CERT=$SSL_DIR/${ENV[DOMAIN]}.pem" "SSL_KEY=$SSL_DIR/${ENV[DOMAIN]}.key" \
      "ADMIN_BLOCK=$(admin_block)")" \
      "$NGINX_CONF" 644 root:root nginx
    [ "$FILE_CHANGED" -eq 1 ] && CH_NGINX=1
    if [ "$DRY" -eq 0 ]; then
      if ! nginx -t 2>"$TMP/nginx-t.log"; then
        cat "$TMP/nginx-t.log" >&2
        rollback nginx
        die "nginx -t failed, nginx files were restored"
      fi
      ok "nginx -t passed"
    else
      run nginx -t
    fi
    return 0
  }

  step_firewall() {
    [ "${ENV[FIREWALL_CLOUDFLARE_ONLY]}" = yes ] || return 0
    step "Firewall (ufw): 80/443 from Cloudflare only, SSH ${ENV[SSH_PORT]} open"
    local r
    local -a ranges
    mapfile -t ranges < <(bash "$REPO_DIR/scripts/refresh-cloudflare-ips.sh" --snapshot "$REPO_DIR/config/nginx/cloudflare-ips.txt" --print)
    [ "${#ranges[@]}" -ge 8 ] || die "refusing to build firewall rules from ${#ranges[@]} ranges"
    run ufw allow "${ENV[SSH_PORT]}/tcp"
    for r in "${ranges[@]}"; do run ufw allow from "$r" to any port 80,443 proto tcp; done
    run ufw default deny incoming
    run ufw default allow outgoing
    run ufw --force enable
    info "ranges are applied at --install/--update time; re-run --update to resync after Cloudflare changes them"
  }

  svc_apply() { # unit changed-flag
    local u="$1" ch="$2"
    run systemctl enable "$u"
    if [ "$DRY" -eq 1 ]; then
      if [ "$ch" -eq 1 ]; then chg "restart $u"; fi
    elif ! systemctl is-active --quiet "$u"; then chg "start $u"; systemctl start "$u"
    elif [ "$ch" -eq 1 ]; then chg "restart $u"; systemctl restart "$u"
    else ok "$u running, no change"; fi
  }

  step_services() {
    step "Services"
    [ "$CH_UNITS" -eq 0 ] || run systemctl daemon-reload
    svc_apply redis-server "$CH_REDIS"
    svc_apply prebid-cache "$CH_PBC"
    svc_apply prebid-server "$CH_PBS"
    run systemctl enable nginx
    if [ "$DRY" -eq 1 ]; then
      [ "$CH_NGINX" -eq 0 ] || chg "reload nginx"
    elif ! systemctl is-active --quiet nginx; then chg "start nginx"; systemctl start nginx
    elif [ "$CH_NGINX" -eq 1 ]; then chg "reload nginx"; systemctl reload nginx
    else ok "nginx running, no change"; fi
    if [ "${ENV[CF_IPS_AUTO_REFRESH]}" = yes ]; then run systemctl enable --now prebid-cf-ips.timer; fi
  }

  # ------------------------------------------------------------------ health checks
  hc_fail() { HEALTH_FAIL+=("$1"); warn "FAIL $1"; }

  wait_for() { # description seconds cmd...
    local desc="$1" secs="$2" i; shift 2
    for ((i = 0; i < secs; i++)); do
      if "$@" >/dev/null 2>&1; then ok "$desc"; return 0; fi
      sleep 1
    done
    hc_fail "$desc"
    return 1
  }

  step_health() {
    step "Health checks"
    [ "$DRY" -eq 0 ] || { info "skipped in dry-run"; return 0; }
    local d="${ENV[DOMAIN]}" pw="${ENV[REDIS_PASSWORD]}"
    local -a via=(curl -ksS --max-time 5 --resolve "$d:443:127.0.0.1")

    redis_ping() { [ "$(REDISCLI_AUTH="$pw" redis-cli -h 127.0.0.1 -p "${ENV[REDIS_PORT]}" ping 2>/dev/null)" = PONG ]; }
    wait_for "redis answers PING (password auth)" 10 redis_ping || true

    local binds
    binds="$(ss -H -ltn "sport = :${ENV[REDIS_PORT]}" 2>/dev/null | awk '{print $4}')"
    if [ -n "$binds" ] && ! grep -qvE '^(127\.0\.0\.1|\[::1\]):' <<<"$binds"; then ok "redis listens on loopback only"
    else hc_fail "redis listener is not loopback-only: ${binds:-none}"; fi
    binds="$(ss -H -ltn "sport = :${ENV[PBS_PORT]}" 2>/dev/null | awk '{print $4}')"
    if [ -n "$binds" ] && ! grep -qvE '^(127\.0\.0\.1|\[::1\]):' <<<"$binds"; then ok "prebid-server listens on loopback only"
    else hc_fail "prebid-server listener is not loopback-only: ${binds:-none}"; fi

    pbs_up() { [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${ENV[PBS_PORT]}/status")" = 200 ]; }
    pbc_up() { [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${ENV[PBC_PORT]}/")" = 200 ]; }
    ngx_up() { [ "$("${via[@]}" -o /dev/null -w '%{http_code}' "https://$d/status")" = 200 ]; }
    wait_for "prebid-server /status = 200" 30 pbs_up || true
    wait_for "prebid-cache / = 200" 20 pbc_up || true
    wait_for "nginx https://$d/status = 200 (through to prebid-server)" 10 ngx_up || true

    local resp uuid
    resp="$("${via[@]}" -H 'Content-Type: application/json' \
      -d '{"puts":[{"type":"json","value":{"healthcheck":true},"ttlseconds":30}]}' "https://$d/cache" || true)"
    uuid="$(sed -n 's/.*"uuid" *: *"\([^"]*\)".*/\1/p' <<<"$resp")"
    if [ -n "$uuid" ] && "${via[@]}" "https://$d/cache?uuid=$uuid" | grep -q healthcheck; then ok "cache write+read through nginx and Redis"
    else hc_fail "cache round trip via https://$d/cache (response: ${resp:0:120})"; fi

    if [ "${ENV[ADMIN_ENABLED]}" = yes ]; then
      local code
      code="$("${via[@]}" -o /dev/null -w '%{http_code}' "https://$d/admin/version" || true)"
      [ "$code" = 401 ] && ok "/admin/version rejects requests without credentials (401)" || hc_fail "/admin/version without login returned $code, expected 401"
      code="$("${via[@]}" -o /dev/null -w '%{http_code}' "https://$d/admin/" || true)"
      [ "$code" = 401 ] && ok "/admin/ index rejects requests without credentials (401)" || hc_fail "/admin/ without login returned $code, expected 401"
      code="$("${via[@]}" -K - -o /dev/null -w '%{http_code}' "https://$d/admin/version" <<<"user = \"${ENV[ADMIN_USER]}:${ENV[ADMIN_PASSWORD]}\"" || true)"
      [ "$code" = 200 ] && ok "/admin/version with login = 200" || hc_fail "/admin/version with login returned $code, expected 200"
    fi

    # A direct (non-Cloudflare) client must not be able to forge its IP via CF-Connecting-IP.
    "${via[@]}" -o /dev/null -H 'CF-Connecting-IP: 203.0.113.77' "https://$d/status" || true
    sleep 1
    if tail -n 20 /var/log/nginx/prebid-ads.access.log 2>/dev/null | grep -q '^203\.0\.113\.77 '; then
      hc_fail "nginx trusted a forged CF-Connecting-IP from a non-Cloudflare address"
    else ok "forged CF-Connecting-IP from non-Cloudflare address is ignored"; fi
  }

  show_status() {
    step "Status"
    local p v u
    for p in prebid-server prebid-cache; do
      v="$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null || true)"
      if [ -n "$v" ]; then ok "$p installed: $v"; else info "$p not installed"; fi
    done
    for u in redis-server prebid-cache prebid-server nginx prebid-cf-ips.timer; do
      info "$(printf '%-22s' "$u") $(systemctl is-active "$u" 2>/dev/null || true)"
    done
    [ -e "$DEPLOYED_ENV" ] && ok "$DEPLOYED_ENV present" || info "$DEPLOYED_ENV not present (not installed yet)"
  }

  summary() {
    step "Done"
    if [ "$DRY" -eq 1 ]; then
      info "dry-run finished, nothing was changed."
      if [ "${#BLOCKERS[@]}" -gt 0 ]; then
        info "a real run would STOP on: ${#BLOCKERS[@]} blocking issue(s) listed above."
        return 1
      fi
      return 0
    fi
    if [ "${#HEALTH_FAIL[@]}" -gt 0 ]; then
      printf '%s%d health check(s) failed.%s Logs:\n' "$C_R" "${#HEALTH_FAIL[@]}" "$C_0" >&2
      info "journalctl -u prebid-server -u prebid-cache -u redis-server -n 50 --no-pager"
      info "tail /var/log/nginx/prebid-ads.error.log"
      return 1
    fi
    if [ "${ENV[ADMIN_ENABLED]}" = yes ]; then
      info "admin: https://${ENV[DOMAIN]}/admin/  user '${ENV[ADMIN_USER]}'  password: sudo grep ^ADMIN_PASSWORD $DEPLOYED_ENV"
    fi
    ok "https://${ENV[DOMAIN]} is live. Cloudflare SSL mode must be 'Full (strict)'."
    info "backups of replaced files: $BACKUP_DIR (if any)"
    info "next time: git pull && sudo bash setup.sh --update"
  }

  # ------------------------------------------------------------------ run
  if [ "$DRY" -eq 1 ]; then printf '%s[dry-run] no changes will be made%s\n' "$C_Y" "$C_0"; fi

  if [ "$DRY" -eq 0 ]; then
    exec 9>"$LOCK_FILE"
    flock -n 9 || die "another setup.sh run is in progress"
    mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
  fi

  if [ "$MODE" = update ] && [ "$DRY" -eq 0 ] && [ ! -e "$DEPLOYED_ENV" ]; then
    die "nothing to update: $DEPLOYED_ENV not found. Run --install first."
  fi

  step_git_pull
  preflight

  if [ "$MODE" = check ]; then
    show_status
    step "Result"
    if [ "${#BLOCKERS[@]}" -gt 0 ]; then info "NOT ready: ${#BLOCKERS[@]} blocking issue(s) listed above."; return 1; fi
    ok "ready for --install / --update"
    return 0
  fi

  step_packages
  step_debs
  step_env
  step_configs
  step_redis
  step_certs
  step_cf_ips
  step_nginx
  step_firewall
  step_services
  step_health
  summary
}

main "$@"; exit $?
