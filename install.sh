#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# claude-proxy installer (Linux)
#
# What this does:
#   1. Creates a Python venv at ~/.local/share/claude-proxy/
#   2. Installs: fastapi, uvicorn, httpx, pyyaml
#   3. Copies proxy.py into the venv directory
#   4. Creates ~/.config/claude-proxy/config.yaml (if not already there)
#   5. Installs claude-proxy-ctl to ~/.local/bin/
#   6. Creates and enables a systemd --user service
#   7. Prints shell env setup instructions
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

# ── Paths ─────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="$HOME/.local/share/claude-proxy"
BIN_DIR="$HOME/.local/bin"
CONFIG_DIR="$HOME/.config/claude-proxy"
SERVICE_DIR="$HOME/.config/systemd/user"
PROXY_PORT=8082

# ── Colours ───────────────────────────────────────────────────────────────────

BOLD='\033[1m'; GREEN='\033[32m'; CYAN='\033[36m'; YELLOW='\033[33m'; RESET='\033[0m'
step()  { echo -e "${CYAN}→${RESET} $*"; }
ok()    { echo -e "${GREEN}✓${RESET} $*"; }
warn()  { echo -e "${YELLOW}⚠${RESET} $*"; }
banner(){ echo -e "\n${BOLD}$*${RESET}"; }

banner "claude-proxy installer"

# ── Pre-flight checks ─────────────────────────────────────────────────────────

if ! command -v python3 &>/dev/null; then
    echo "Error: python3 not found. Install it with: sudo apt install python3 python3-venv"
    exit 1
fi

PYTHON_VER=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
PYTHON_MAJOR=$(echo "$PYTHON_VER" | cut -d. -f1)
PYTHON_MINOR=$(echo "$PYTHON_VER" | cut -d. -f2)

if [[ "$PYTHON_MAJOR" -lt 3 || ("$PYTHON_MAJOR" -eq 3 && "$PYTHON_MINOR" -lt 10) ]]; then
    echo "Error: Python 3.10+ required (found $PYTHON_VER)"
    exit 1
fi

if ! python3 -c "import venv" &>/dev/null; then
    echo "Error: python3-venv not available."
    echo "Install with: sudo apt install python3-venv"
    exit 1
fi

ok "Python $PYTHON_VER"

# ── Create directories ────────────────────────────────────────────────────────

step "Creating directories..."
mkdir -p "$INSTALL_DIR" "$BIN_DIR" "$CONFIG_DIR" "$SERVICE_DIR"

# ── Python venv ───────────────────────────────────────────────────────────────

if [[ ! -d "$INSTALL_DIR/venv" ]]; then
    step "Creating Python virtual environment..."
    python3 -m venv "$INSTALL_DIR/venv"
fi

VENV_PYTHON="$INSTALL_DIR/venv/bin/python3"
VENV_PIP="$INSTALL_DIR/venv/bin/pip"

step "Installing Python dependencies..."
"$VENV_PIP" install --quiet --upgrade pip
"$VENV_PIP" install --quiet fastapi "uvicorn[standard]" httpx pyyaml
ok "Dependencies installed"

# ── Copy proxy ────────────────────────────────────────────────────────────────

step "Installing proxy.py..."
cp "$SCRIPT_DIR/proxy.py" "$INSTALL_DIR/proxy.py"
ok "proxy.py → $INSTALL_DIR/proxy.py"

# ── Config ────────────────────────────────────────────────────────────────────

if [[ ! -f "$CONFIG_DIR/config.yaml" ]]; then
    step "Creating default config..."
    cp "$SCRIPT_DIR/config.yaml.template" "$CONFIG_DIR/config.yaml"
    ok "Config created at $CONFIG_DIR/config.yaml"
    echo "   ${YELLOW}Edit it to add your API keys before using NVIDIA models.${RESET}"
else
    warn "Config already exists at $CONFIG_DIR/config.yaml — not overwriting."
fi

# ── claude-proxy-ctl ──────────────────────────────────────────────────────────

step "Installing claude-proxy-ctl..."
cp "$SCRIPT_DIR/claude-proxy-ctl" "$BIN_DIR/claude-proxy-ctl"

# Point shebang at the venv python so httpx/yaml are available without activation
sed -i "1s|.*|#!$VENV_PYTHON|" "$BIN_DIR/claude-proxy-ctl"
chmod +x "$BIN_DIR/claude-proxy-ctl"
ok "claude-proxy-ctl → $BIN_DIR/claude-proxy-ctl"

# ── Systemd user service ──────────────────────────────────────────────────────

step "Creating systemd user service..."
cat > "$SERVICE_DIR/claude-proxy.service" << EOF
[Unit]
Description=Claude API Proxy (claude-proxy)
Documentation=https://github.com/your-repo/claude-proxy
After=network.target

[Service]
Type=simple
WorkingDirectory=$INSTALL_DIR
ExecStart=$INSTALL_DIR/venv/bin/python3 -m uvicorn proxy:app \\
    --host 127.0.0.1 \\
    --port $PROXY_PORT \\
    --log-level warning \\
    --no-access-log
Restart=always
RestartSec=3
Environment=PYTHONUNBUFFERED=1

# Automatically pick up config changes on restart
ExecReload=/bin/kill -HUP \$MAINPID

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user enable claude-proxy
systemctl --user start claude-proxy

# Wait a moment and verify it's up
sleep 1.5
if systemctl --user is-active --quiet claude-proxy; then
    ok "claude-proxy is running on http://localhost:$PROXY_PORT"
else
    warn "Service started but may not be healthy. Check: journalctl --user -u claude-proxy -n 30"
fi

# ── Shell environment ─────────────────────────────────────────────────────────

SHELL_CONFIG=""
if [[ -f "$HOME/.zshrc" ]]; then
    SHELL_CONFIG="$HOME/.zshrc"
elif [[ -f "$HOME/.bashrc" ]]; then
    SHELL_CONFIG="$HOME/.bashrc"
fi

EXPORT_BLOCK='
# ── claude-proxy ──────────────────────────────────────────────────────────────
export ANTHROPIC_BASE_URL=http://localhost:8082
# Dummy key — real keys live in ~/.config/claude-proxy/config.yaml
export ANTHROPIC_API_KEY=proxy-local-key
# Make sure ~/.local/bin is in PATH (for claude-proxy-ctl)
export PATH="$HOME/.local/bin:$PATH"
# ─────────────────────────────────────────────────────────────────────────────'

banner "Shell environment setup"

if [[ -n "$SHELL_CONFIG" ]]; then
    if grep -q "ANTHROPIC_BASE_URL=http://localhost:$PROXY_PORT" "$SHELL_CONFIG" 2>/dev/null; then
        warn "Shell config already patched ($SHELL_CONFIG). Skipping."
    else
        echo ""
        read -rp "  Auto-add proxy env vars to $SHELL_CONFIG? [Y/n] " REPLY
        REPLY="${REPLY:-Y}"
        if [[ "$REPLY" =~ ^[Yy]$ ]]; then
            echo "$EXPORT_BLOCK" >> "$SHELL_CONFIG"
            ok "Added to $SHELL_CONFIG"
            warn "Run:  source $SHELL_CONFIG   (or open a new terminal)"
        else
            echo "  Skipped. Add manually:"
            echo "$EXPORT_BLOCK"
        fi
    fi
else
    echo "  Add to your shell config:"
    echo "$EXPORT_BLOCK"
fi

# ── Done ──────────────────────────────────────────────────────────────────────

banner "Done!"
echo ""
echo "  Edit config:     ${BOLD}$CONFIG_DIR/config.yaml${RESET}"
echo "  Switch models:   ${BOLD}claude-proxy-ctl use <alias>${RESET}"
echo "  List models:     ${BOLD}claude-proxy-ctl list${RESET}"
echo "  Check status:    ${BOLD}claude-proxy-ctl status${RESET}"
echo "  View logs:       ${BOLD}claude-proxy-ctl logs${RESET}"
echo ""
echo "  Then just run:   ${BOLD}claude${RESET}   (in a new terminal after sourcing your shell config)"
echo ""
