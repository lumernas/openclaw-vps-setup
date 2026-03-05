#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# OpenClaw VPS Setup Script
# Target: Ubuntu 24.04 on RackNerd VPS
# Domain: claw.pranilaclawd.onl → 142.171.191.171
# =============================================================================

DOMAIN="claw.pranilaclawd.onl"
OPENCLAW_USER="pranilaclawd"
OPENCLAW_PORT=18789
NODE_MAJOR=22

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; }

# =============================================================================
# 1. System Updates & Dependencies
# =============================================================================
info "Updating system packages..."
apt-get update -y && apt-get upgrade -y
apt-get install -y curl wget gnupg2 ca-certificates lsb-release software-properties-common \
  ufw openssl jq

ok "System packages updated."

# =============================================================================
# 2. Create User (if not exists)
# =============================================================================
if id "$OPENCLAW_USER" &>/dev/null; then
  ok "User $OPENCLAW_USER already exists."
else
  info "Creating user $OPENCLAW_USER..."
  adduser --disabled-password --gecos "" "$OPENCLAW_USER"
  usermod -aG sudo "$OPENCLAW_USER"
  ok "User $OPENCLAW_USER created."
fi

# Always ensure passwordless sudo entry exists
info "Ensuring passwordless sudo for $OPENCLAW_USER..."
echo "$OPENCLAW_USER ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/$OPENCLAW_USER
chmod 0440 /etc/sudoers.d/$OPENCLAW_USER
ok "Passwordless sudo configured for $OPENCLAW_USER."

# =============================================================================
# 3. Copy SSH Keys
# =============================================================================
if [ -d /root/.ssh ]; then
  info "Copying SSH keys to $OPENCLAW_USER..."
  mkdir -p /home/$OPENCLAW_USER/.ssh
  cp /root/.ssh/authorized_keys /home/$OPENCLAW_USER/.ssh/ 2>/dev/null || true
  chown -R $OPENCLAW_USER:$OPENCLAW_USER /home/$OPENCLAW_USER/.ssh
  chmod 700 /home/$OPENCLAW_USER/.ssh
  chmod 600 /home/$OPENCLAW_USER/.ssh/authorized_keys 2>/dev/null || true
  ok "SSH keys copied."
fi

# =============================================================================
# 4. Install Node.js 22
# =============================================================================
if command -v node &>/dev/null && node -v | grep -q "v${NODE_MAJOR}"; then
  ok "Node.js $(node -v) already installed."
else
  info "Installing Node.js ${NODE_MAJOR}..."
  curl -fsSL https://deb.nodesource.com/setup_${NODE_MAJOR}.x | bash -
  apt-get install -y nodejs
  ok "Node.js $(node -v) installed."
fi

# =============================================================================
# 5. Install Homebrew (as user, not root)
# =============================================================================
if sudo -u "$OPENCLAW_USER" -i bash -c 'command -v brew' &>/dev/null; then
  ok "Homebrew already installed."
else
  info "Installing build dependencies for Homebrew..."
  apt-get install -y build-essential procps curl file git

  info "Installing Homebrew as $OPENCLAW_USER..."
  sudo -u "$OPENCLAW_USER" -i bash <<'BREWEOF'
NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
echo 'eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"' >> ~/.bashrc
eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
BREWEOF
  ok "Homebrew installed."
fi

# =============================================================================
# 6. Install OpenClaw
# =============================================================================
info "Installing OpenClaw globally..."
npm install -g openclaw@latest
OPENCLAW_VERSION=$(openclaw --version 2>/dev/null || echo "unknown")
ok "OpenClaw $OPENCLAW_VERSION installed."

# =============================================================================
# 7. Firewall (UFW)
# =============================================================================
info "Configuring firewall..."
ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable
ok "Firewall configured (ports 22, 80, 443)."

# =============================================================================
# 8. Stop conflicting services
# =============================================================================
info "Stopping conflicting services..."
systemctl stop nginx 2>/dev/null || true
systemctl disable nginx 2>/dev/null || true
systemctl stop apache2 2>/dev/null || true
systemctl disable apache2 2>/dev/null || true
ok "Conflicting services stopped."

# =============================================================================
# 9. Install Caddy
# =============================================================================
if command -v caddy &>/dev/null; then
  ok "Caddy already installed."
else
  info "Installing Caddy..."
  apt-get install -y debian-keyring debian-archive-keyring apt-transport-https
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | \
    gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | \
    tee /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -y
  apt-get install -y caddy
  ok "Caddy installed."
fi

# =============================================================================
# 10. Configure Caddy
# =============================================================================
info "Writing Caddy config..."
cat > /etc/caddy/Caddyfile <<CADDYEOF
${DOMAIN} {
    reverse_proxy 127.0.0.1:${OPENCLAW_PORT}
}
CADDYEOF

systemctl restart caddy
systemctl enable caddy
ok "Caddy configured for ${DOMAIN}."

# =============================================================================
# 11. Generate Gateway Password
# =============================================================================
GATEWAY_PASSWORD=$(openssl rand -base64 24)
info "Generated gateway password."

# =============================================================================
# 12. OpenClaw Configuration (run as the user)
# =============================================================================
info "Configuring OpenClaw as $OPENCLAW_USER..."

sudo -u "$OPENCLAW_USER" -i bash <<USEREOF
set -euo pipefail

# Set auth mode to password
openclaw config set gateway.auth.mode password
openclaw config set gateway.auth.password "${GATEWAY_PASSWORD}"

# Allow the custom domain in control UI origins
openclaw config set gateway.controlUi.allowedOrigins '["https://${DOMAIN}"]'

# Tool profile: give AI access to exec, file read/write, sessions, memory
openclaw config set tools.profile coding

# Exec tool: run commands on the gateway host (not in sandbox)
openclaw config set tools.exec.host gateway
openclaw config set tools.exec.security full
openclaw config set tools.exec.ask on-miss

# Enable elevated/sudo commands
openclaw config set tools.elevated.enabled true
openclaw config set tools.elevated.allowFrom.web true
openclaw config set tools.elevated.allowFrom.control-ui true
openclaw config set tools.elevated.allowFrom.telegram true

# Set default model (claude-sonnet-4.6 is the best available on GitHub Copilot)
openclaw models set "github-copilot/claude-sonnet-4.6"
openclaw models fallbacks add "github-copilot/gpt-4o" 2>/dev/null || true
openclaw models fallbacks add "github-copilot/gpt-4.1" 2>/dev/null || true

echo "OpenClaw config applied."
USEREOF

ok "OpenClaw configured with password auth."

# =============================================================================
# 13. Start Gateway
# =============================================================================
info "Starting OpenClaw gateway..."
sudo -u "$OPENCLAW_USER" -i bash <<GWEOF
pkill -9 -f openclaw-gateway 2>/dev/null || true
sleep 1
nohup openclaw gateway run --bind loopback --port ${OPENCLAW_PORT} --force > /tmp/openclaw-gateway.log 2>&1 &
sleep 3
echo "Gateway PID: \$(pgrep -f openclaw-gateway || echo 'not running')"
GWEOF

ok "Gateway started on port ${OPENCLAW_PORT}."

# =============================================================================
# 14. Set up auto-restart on reboot (crontab)
# =============================================================================
info "Setting up auto-restart on reboot..."
CRON_CMD="@reboot sleep 10 && openclaw gateway run --bind loopback --port ${OPENCLAW_PORT} --force >> /tmp/openclaw-gateway.log 2>&1"
sudo -u "$OPENCLAW_USER" -i bash -c "(crontab -l 2>/dev/null | grep -v 'openclaw gateway' ; echo '${CRON_CMD}') | crontab -"
ok "Crontab entry added for auto-restart."

# =============================================================================
# 15. Approve Web Dashboard Device
# =============================================================================
info "Waiting for dashboard to connect before approving device..."
echo ""
echo -e "${YELLOW}=========================================================${NC}"
echo -e "${YELLOW}  After the script finishes:${NC}"
echo -e "${YELLOW}  1. Open the dashboard URL below in your browser${NC}"
echo -e "${YELLOW}  2. Enter the password when prompted${NC}"
echo -e "${YELLOW}  3. If a pairing request appears, approve it with:${NC}"
echo -e "${YELLOW}     openclaw devices list${NC}"
echo -e "${YELLOW}     openclaw devices approve <requestId>${NC}"
echo -e "${YELLOW}=========================================================${NC}"
echo ""

# =============================================================================
# 16. Run Onboarding (interactive)
# =============================================================================
echo ""
echo -e "${CYAN}=========================================================${NC}"
echo -e "${CYAN}  To complete setup, SSH in as $OPENCLAW_USER and run:${NC}"
echo -e "${CYAN}    openclaw onboard${NC}"
echo -e "${CYAN}=========================================================${NC}"
echo ""

# =============================================================================
# Summary
# =============================================================================
echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN}  SETUP COMPLETE!${NC}"
echo -e "${GREEN}============================================================${NC}"
echo ""
echo -e "  Dashboard URL:  ${CYAN}https://${DOMAIN}${NC}"
echo -e "  Gateway Port:   ${CYAN}${OPENCLAW_PORT}${NC}"
echo -e "  Auth Mode:      ${CYAN}password${NC}"
echo ""
echo -e "  ${YELLOW}Gateway Password:${NC}"
echo -e "  ${RED}${GATEWAY_PASSWORD}${NC}"
echo ""
echo -e "  ${YELLOW}Save this password! It is not stored anywhere else.${NC}"
echo ""
echo -e "  SSH login:      ${CYAN}ssh ${OPENCLAW_USER}@$(curl -s ifconfig.me 2>/dev/null || echo '142.171.191.171')${NC}"
echo ""
echo -e "  Next steps:"
echo -e "    1. Open ${CYAN}https://${DOMAIN}${NC} in your browser"
echo -e "    2. Enter the gateway password above"
echo -e "    3. Click Connect"
echo -e "    4. If pairing required, run on VPS:"
echo -e "       ${CYAN}openclaw devices list${NC}"
echo -e "       ${CYAN}openclaw devices approve <requestId>${NC}"
echo -e "    5. Run onboarding: ${CYAN}openclaw onboard${NC}"
echo ""
echo -e "${GREEN}============================================================${NC}"
