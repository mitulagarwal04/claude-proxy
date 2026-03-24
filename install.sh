#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# claude-proxy installer (Linux) — conda edition
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

CONDA_ENV_NAME="claude_proxy"

# ── Paths ─────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="$HOME/.local/share/claude-proxy"
BIN_DIR="$HOME/.local/bin"
CONFIG_DIR="$HOME/.config/claude-proxy"
SERVICE_DIR="$HOME/.config/systemd/user"
PROXY_PORT=8082

# ── Colours ───────────────────────────────────────────────────────────────────

BOLD=$'\033[1m'; GREEN=$'\033[32m'; CYAN=$'\033[36m'; YELLOW=$'\033[33m'; RESET=$'\033[0m'
step()  { echo -e "${CYAN}→${RESET} $*"; }
ok()    { echo -e "${GREEN}✓${RESET} $*"; }
warn()  { echo -e "${YELLOW}⚠${RESET} $*"; }
banner(){ echo -e "\n${BOLD}$*${RESET}"; }

banner "claude-proxy installer (conda)"

# ── Pre-flight: conda ─────────────────────────────────────────────────────────

# Source conda so we can use `conda activate` in this script
CONDA_BASE=$(conda info --base 2>/dev/null) || {
    echo "Error: conda not found. Install Miniconda/Anaconda first."
    exit 1
}
source "$CONDA_BASE/etc/profile.d/conda.sh"
ok "conda found at $CONDA_BASE"

# ── Create or reuse conda env ─────────────────────────────────────────────────

if conda env list | grep -q "^$CONDA_ENV_NAME "; then
    warn "Conda env '$CONDA_ENV_NAME' already exists — reusing it."
else
    step "Creating conda env '$CONDA_ENV_NAME' with Python 3.11..."
    conda create -y -n "$CONDA_ENV_NAME" python=3.11
    ok "Conda env '$CONDA_ENV_NAME' created"
fi

conda activate "$CONDA_ENV_NAME"

CONDA_PYTHON=$(which python3)
CONDA_PIP=$(which pip)

PYTHON_VER=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
ok "Python $PYTHON_VER (conda env: $CONDA_ENV_NAME)"

# ── Create directories ────────────────────────────────────────────────────────

step "Creating directories..."
mkdir -p "$INSTALL_DIR" "$BIN_DIR" "$CONFIG_DIR" "$SERVICE_DIR"

# ── Install Python dependencies ───────────────────────────────────────────────

step "Installing Python dependencies..."
"$CONDA_PIP" install --quiet --upgrade pip
"$CONDA_PIP" install --quiet fastapi "uvicorn[standard]" httpx pyyaml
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
sed -i "1s|.*|#!$CONDA_PYTHON|" "$BIN_DIR/claude-proxy-ctl"
chmod +x "$BIN_DIR/claude-proxy-ctl"
ok "claude-proxy-ctl → $BIN_DIR/claude-proxy-ctl"

# ── Systemd user service ──────────────────────────────────────────────────────

step "Creating systemd user service..."
cat > "$SERVICE_DIR/claude-proxy.service" << EOF
[Unit]
Description=Claude API Proxy (claude-proxy)
After=network.target

[Service]
Type=simple
WorkingDirectory=$INSTALL_DIR
ExecStart=$CONDA_PYTHON -m uvicorn proxy:app \\
    --host 127.0.0.1 \\
    --port $PROXY_PORT \\
    --log-level warning \\
    --no-access-log
Restart=always
RestartSec=3
Environment=PYTHONUNBUFFERED=1
ExecReload=/bin/kill -HUP \$MAINPID

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user enable claude-proxy
systemctl --user start claude-proxy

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
export ANTHROPIC_API_KEY=proxy-local-key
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
echo "  Conda env:       ${BOLD}conda activate $CONDA_ENV_NAME${RESET}"
echo "  Edit config:     ${BOLD}$CONFIG_DIR/config.yaml${RESET}"
echo "  Switch models:   ${BOLD}claude-proxy-ctl use <alias>${RESET}"
echo "  List models:     ${BOLD}claude-proxy-ctl list${RESET}"
echo "  Check status:    ${BOLD}claude-proxy-ctl status${RESET}"
echo "  View logs:       ${BOLD}claude-proxy-ctl logs${RESET}"
echo ""
echo "  Then just run:   ${BOLD}claude${RESET}   (in a new terminal after sourcing your shell config)"
echo ""