# Ubuntu 24.04 LTS deployment

This guide runs the Gateway and Gemini Live Agent as separate systemd services.
It assumes the `fix/gemini-live-82` checkout is at `/opt/visionclaw`, and that
LiveKit credentials and a Google Gemini API key are available. No Anthropic key
is needed when `AGENT_BACKEND_ENABLED=false`.

## Install

Install the system dependencies and Node.js 22:

```bash
sudo apt update
sudo apt install -y ca-certificates curl git gnupg python3-venv python3-dev build-essential ufw
curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
sudo apt install -y nodejs
```

On this 1 GB RAM VM, add 2 GB of swap if it does not already have swap enabled;
this gives package installation and brief startup peaks some headroom:

```bash
free -h
sudo fallocate -l 2G /swapfile
sudo chmod 0600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

If the checkout is not already at `/opt/visionclaw`, clone it there:

```bash
sudo git clone --branch fix/gemini-live-82 --single-branch \
  https://github.com/yasinafkan/VisionClaw.git /opt/visionclaw
```

For an existing checkout at that path, update it with:

```bash
sudo git -C /opt/visionclaw pull --ff-only origin fix/gemini-live-82
```

Create non-login service users. They can read the application but cannot write
to its source tree or read each other's secret environment files:

```bash
sudo groupadd --system visionclaw
sudo useradd --system --user-group --no-create-home --home-dir /nonexistent \
  --shell /usr/sbin/nologin visionclaw-gateway
sudo useradd --system --user-group --no-create-home --home-dir /nonexistent \
  --shell /usr/sbin/nologin visionclaw-agent
sudo usermod -aG visionclaw visionclaw-gateway
sudo usermod -aG visionclaw visionclaw-agent
sudo chown -R root:visionclaw /opt/visionclaw
sudo chmod -R g+rX,o-rwx /opt/visionclaw
```

Install dependencies as root; the services only need read access to them:

```bash
sudo npm --prefix /opt/visionclaw/gateway ci --include=dev
sudo python3 -m venv /opt/visionclaw/agent/.venv
sudo /opt/visionclaw/agent/.venv/bin/python -m pip install \
  -r /opt/visionclaw/agent/requirements.txt
sudo chown -R root:visionclaw /opt/visionclaw/gateway/node_modules \
  /opt/visionclaw/agent/.venv
sudo chmod -R g+rX,o-rwx /opt/visionclaw/gateway/node_modules \
  /opt/visionclaw/agent/.venv
```

## Private configuration

Create root-owned, service-specific environment files. Enter actual credentials
using `sudoedit`; do not put them in shell commands or commit them:

```bash
sudo install -d -o root -g root -m 0755 /etc/visionclaw
sudo install -o root -g visionclaw-gateway -m 0640 /dev/null \
  /etc/visionclaw/gateway.env
sudo install -o root -g visionclaw-agent -m 0640 /dev/null \
  /etc/visionclaw/agent.env
sudoedit /etc/visionclaw/gateway.env
sudoedit /etc/visionclaw/agent.env
```

Put these values in `gateway.env` (replace all placeholders):

```ini
PORT=8788
STORE_PATH=/var/lib/visionclaw-gateway/gateway-store.json
AGENT_BACKEND_ENABLED=false
LIVEKIT_URL=wss://your-livekit-host
LIVEKIT_API_KEY=replace-with-livekit-api-key
LIVEKIT_API_SECRET=replace-with-livekit-api-secret
GATEWAY_SERVICE_TOKEN=replace-with-a-long-random-token
GATEWAY_TOKENS=replace-with-another-long-random-token:your-user-id
PUBLIC_BASE_URL=https://gateway.example.com
```

Put these values in `agent.env`. `GATEWAY_SERVICE_TOKEN` must exactly match
the Gateway value. `GOOGLE_API_KEY` is the Google AI Studio key, not a
LiveKit credential:

```ini
LIVEKIT_URL=wss://your-livekit-host
LIVEKIT_API_KEY=replace-with-livekit-api-key
LIVEKIT_API_SECRET=replace-with-livekit-api-secret
GATEWAY_SERVICE_TOKEN=replace-with-the-same-gateway-service-token
GATEWAY_URL=http://127.0.0.1:8788
GOOGLE_API_KEY=replace-with-google-api-key
GOOGLE_GENAI_API_VERSION=v1beta
GEMINI_MODEL=gemini-3.8-live
```

The Agent environment deliberately does not include `GATEWAY_TOKENS`,
`ANTHROPIC_API_KEY`, or an OpenAI key. Reapply the ownership/modes after editing:

```bash
sudo chown root:visionclaw-gateway /etc/visionclaw/gateway.env
sudo chmod 0640 /etc/visionclaw/gateway.env
sudo chown root:visionclaw-agent /etc/visionclaw/agent.env
sudo chmod 0640 /etc/visionclaw/agent.env
```

## Start services

From the repository checkout:

```bash
sudo install -o root -g root -m 0644 deploy/systemd/*.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now visionclaw-gateway.service visionclaw-agent.service
sudo systemctl status visionclaw-gateway.service visionclaw-agent.service
sudo journalctl -u visionclaw-gateway.service -u visionclaw-agent.service -n 100 --no-pager
```

For later updates, pull the branch, reinstall dependencies if their lockfiles
changed, then restart both services:

```bash
sudo git -C /opt/visionclaw pull --ff-only origin fix/gemini-live-82
sudo npm --prefix /opt/visionclaw/gateway ci --include=dev
sudo /opt/visionclaw/agent/.venv/bin/python -m pip install \
  -r /opt/visionclaw/agent/requirements.txt
sudo systemctl restart visionclaw-gateway.service visionclaw-agent.service
```

## HTTPS

Point a DNS `A` record for `gateway.example.com` at the server's static public
IP. Do not publish an `AAAA` record unless IPv6 is configured too. Install Caddy
from its official Ubuntu repository:

```bash
sudo apt install -y debian-keyring debian-archive-keyring apt-transport-https
curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/gpg.key \
  | sudo gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt \
  | sudo tee /etc/apt/sources.list.d/caddy-stable.list
sudo apt update
sudo apt install -y caddy
```

Set the domain in `/etc/caddy/Caddyfile` and use this site block:

```caddyfile
gateway.example.com {
    reverse_proxy 127.0.0.1:8788
}
```

Reload Caddy with `sudo systemctl reload caddy`. Caddy obtains and renews the
TLS certificate automatically when DNS points to this host and inbound ports
80 and 443 are reachable. Allow only SSH, HTTP, and HTTPS through the host
firewall; keep Gateway port 8788 closed to the public internet:

```bash
sudo ufw allow OpenSSH
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw enable
```

Also allow TCP 80/443 in the Google Cloud VPC firewall. Set the iOS app's
Gateway address to `https://gateway.example.com`; WebSocket traffic is proxied
through the same TLS endpoint. Set `PUBLIC_BASE_URL` to that HTTPS origin if
OAuth callbacks are used.
