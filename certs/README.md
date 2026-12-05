Cloudflare Origin CA files for the domain in `config.env`.

- `cloudflare-origin.pem`: certificate (PEM, may include the chain). Safe to commit.
- `cloudflare-origin.key`: private key (PEM). Git-ignored by default. Copy it to the server yourself.

Both files are empty placeholders. Paste the values from Cloudflare dashboard > SSL/TLS > Origin Server > Create Certificate.
`bash setup.sh --check` validates them (parse, key match, hostname, expiry).
