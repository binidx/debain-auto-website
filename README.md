# Debian Nginx + Certbot Reverse Proxy Wizard

An interactive Debian-only Bash script that publishes a local service through Nginx and optionally enables HTTPS with Let's Encrypt and automatic renewal.

## What It Does

- Prompts the operator one item at a time instead of asking for everything up front
- Installs `nginx`, `certbot`, `python3-certbot-nginx`, and `curl`
- Creates an Nginx reverse proxy site for a domain
- Requests an HTTPS certificate with Let's Encrypt
- Optionally forces `HTTP -> HTTPS`
- Enables automatic renewal with `certbot.timer`
- Prints basic verification output when finished

## Good Fit

Use this when:

- Your app is already listening on a local port such as `127.0.0.1:3377`
- You want users to visit `https://your-domain.com` instead of `http://your-domain.com:3377`
- You are running Debian with `systemd`

## Prerequisites

- Debian server
- Root access
- Domain A record already pointing at the server
- Ports `80` and `443` open in the firewall or cloud security group
- Backend service already running on the target port

## Files

- Script: `debian-nginx-certbot-wizard.sh`
- Nginx site output: `/etc/nginx/sites-available/<domain>`
- Nginx symlink: `/etc/nginx/sites-enabled/<domain>`
- Let's Encrypt certs: `/etc/letsencrypt/live/<domain>/`

## Usage

Copy the script to the server, then run:

```bash
chmod +x debian-nginx-certbot-wizard.sh
sudo bash debian-nginx-certbot-wizard.sh
```

The script asks for values in this order:

1. Domain
2. Backend port
3. Backend host, default `127.0.0.1`
4. Optional Let's Encrypt email
5. Whether to enable HTTPS
6. Whether to redirect HTTP to HTTPS
7. Whether to check DNS before making changes
8. Final confirmation

## How Auto Renewal Works

The script uses Debian's packaged `certbot` integration:

- `certbot --nginx` issues the certificate and updates Nginx
- `certbot.timer` is enabled under `systemd`
- The timer runs `certbot renew` in the background
- Renewal only happens when the certificate is close to expiry
- After renewal, the Nginx plugin updates the live certificate references automatically

Useful commands:

```bash
systemctl status certbot.timer
systemctl list-timers --all | grep certbot
certbot certificates
certbot renew --dry-run
```

## Reuse For Another Site

Run the script again and enter a different domain and backend port.

Example:

- `ai.binidx.site` -> `127.0.0.1:3377`
- `api.example.com` -> `127.0.0.1:8080`
- `admin.example.com` -> `127.0.0.1:9000`

Each domain gets its own Nginx site file and its own certificate.

## Failure Cases To Expect

- DNS does not point to the server yet
- Backend port is not listening
- Port `80` is blocked, so Let's Encrypt HTTP validation fails
- Another Nginx config is broken, so `nginx -t` fails
- Cloud provider firewall blocks `443`

## Sharing

This project is intentionally single-file and easy to share:

- Keep `debian-nginx-certbot-wizard.sh`
- Keep this `README.md`
- Upload both files to any Debian server
- Run the script as `root`

## Suggested Follow-Up Improvements

- Add CLI flags for non-interactive automation
- Add support for multiple domains on one certificate
- Add basic uninstall flow
- Add support for WebSocket-specific tuning if a target service needs it
