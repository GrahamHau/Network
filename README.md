# singbox-isp-route

One-click, idempotent server-side residential/ISP outbound & domain split-routing manager for **sing-box (`>= 1.11`)**.

Route sensitive domains (such as PayPal, OpenAI, Claude, Meta, or custom domains) out through a dedicated static residential / ISP proxy (SOCKS5 or HTTP) directly at your VPS `sing-box` server — so **all connected clients (Mac, iOS Shadowrocket, Android Clash/sing-box)** automatically share the exact same clean residential exit IP with zero per-device proxy chain setup and zero client-side credential exposure.

## Features

- **Idempotent upsert**: Re-run with a new IP/password to rotate or update an existing `--tag` without duplicating entries.
- **Zero-downtime safety**:
  - Automatic timestamped `0600` backup under `/etc/sing-box/backups/`
  - Pre-flight outbound connectivity check (`--no-test` to skip)
  - Validates with `sing-box check -c` **before** replacing `/etc/sing-box/config.json`
  - Preserves original file ownership & permissions (e.g., `root:sing-box 0640`)
  - Automatic rollback if `sing-box` fails to restart
- **Modern `sing-box >= 1.11` routing**: Automatically ensures `{"action": "sniff"}` is present at the top of `route.rules`, while keeping `ip_is_private` rejection rules ahead of domain routes.
- **Instant iOS Safari / HTTP/3 fallback**: By default sets `network: "tcp"` on the ISP outbound and inserts a companion `network: "udp" -> action: "reject"` rule for matched domains so browsers don't hang trying QUIC/UDP 443 over TCP-only residential SOCKS5 proxies (pass `--allow-udp` to override).
- **Zero extra dependencies**: Pure `bash` + `python3` (no `jq` required).
- **Zero hardcoded secrets**: Credentials are passed via environment variables or interactive hidden prompts.

## Quick Start (One-Click)

### 1. Add / update PayPal split-routing (IPRoyal `host:port:user:pass` format)

```bash
ISP_PROXY="HOST:PORT:USER:PASS" \
curl -fsSL https://raw.githubusercontent.com/GrahamHau/singbox-isp-route/main/singbox-isp-route.sh \
| sudo -E bash -s -- apply --tag iproyal-us-isp --preset paypal
```

### 2. Custom domains + multiple presets

```bash
ISP_PASS="YOUR_PROXY_PASSWORD" \
curl -fsSL https://raw.githubusercontent.com/GrahamHau/singbox-isp-route/main/singbox-isp-route.sh \
| sudo -E bash -s -- apply \
  --tag us-isp \
  --type socks \
  --server 1.2.3.4 \
  --port 12324 \
  --user YOUR_PROXY_USER \
  --preset paypal,openai \
  --domains example.com,mybank.com
```

### 3. Inspect, test, remove, or rollback

```bash
# View current ISP outbounds (passwords masked) and split-routing rules
sudo bash singbox-isp-route.sh status

# Verify live outbound exit IP from the VPS
sudo bash singbox-isp-route.sh test --tag iproyal-us-isp

# Remove an outbound & its rules
sudo bash singbox-isp-route.sh remove --tag iproyal-us-isp

# Roll back to the latest backup
sudo bash singbox-isp-route.sh rollback
```

## Built-in Presets

| Preset | Domain Suffixes |
| --- | --- |
| `paypal` | `paypal.com`, `paypalobjects.com`, `paypal-mktg.com`, `paypal-communication.com`, `braintreegateway.com`, `braintree-api.com`, `venmo.com`, `xoom.com`, `paydiant.com` |
| `openai` | `openai.com`, `chatgpt.com`, `oaistatic.com`, `oaiusercontent.com`, `auth0.openai.com` |
| `claude` | `claude.ai`, `claude.com`, `anthropic.com`, `claudeusercontent.com`, `clau.de` |
| `meta` | `meta.com`, `meta.ai`, `muse.ai`, `facebook.com`, `instagram.com` |
| `apple` | `apple.com`, `icloud.com`, `itunes.apple.com`, `mzstatic.com` |
| `google` | `google.com`, `googleapis.com`, `googleusercontent.com`, `gstatic.com`, `gmail.com` |

## Security Notes

- Pass credentials via `ISP_PROXY` or `ISP_PASS` (or interactive prompt) rather than committing them to any script or repository.
- Prefix commands with a leading space in shells with `HISTCONTROL=ignorespace` to keep credentials out of shell history.
