# claude-proxy

A local API proxy that sits between **Claude Code** and any LLM provider.
Claude Code thinks it's talking to Anthropic — the proxy translates everything
on the fly.

```
Claude Code  ──►  localhost:8082  ──►  NVIDIA NIM   (cloud)
                  (claude-proxy)  ──►  Ollama        (local)
                                  ──►  Anthropic     (passthrough)
```

Supports full **streaming**, hot model switching, and a `config.yaml` that
maps friendly aliases to providers + API keys.

---

## Quick start

```bash
# 1. Clone / copy this folder somewhere
cd claude-proxy

# 2. Run the installer
bash install.sh

# 3. Edit your config and add API keys
nano ~/.config/claude-proxy/config.yaml

# 4. Open a new terminal (so shell env vars take effect), then:
claude-proxy-ctl list        # see all configured models
claude-proxy-ctl use ollama-local   # pick one
claude                       # start Claude Code — it uses the proxy automatically
```

---

## How it works

Claude Code reads `ANTHROPIC_BASE_URL` at startup. The installer sets this to
`http://localhost:8082`, so every API call goes to the proxy instead of
Anthropic directly.

- For **Anthropic** provider entries: the proxy forwards your request as-is,
  swapping in the real API key and model name.
- For **NVIDIA NIM / Ollama** entries: the proxy converts the Anthropic
  request format → OpenAI chat completions format, calls the provider, then
  converts the response back to Anthropic format — including streaming.

The proxy reads config on every request, so you can edit `config.yaml` without
restarting anything.

---

## Installation layout

```
~/.local/share/claude-proxy/
├── proxy.py          ← the FastAPI server
└── venv/             ← isolated Python environment

~/.config/claude-proxy/
├── config.yaml       ← your models + API keys
└── active_model      ← which alias is currently active (written by ctl)

~/.local/bin/
└── claude-proxy-ctl  ← management CLI

~/.config/systemd/user/
└── claude-proxy.service
```

---

## config.yaml reference

```yaml
default_model: ollama-local   # used on startup / when no model is active

providers:
  nvidia:
    base_url: https://integrate.api.nvidia.com/v1
  ollama:
    base_url: http://localhost:11434/v1
  anthropic:
    base_url: https://api.anthropic.com

models:
  # Ollama — no API key needed, models run locally
  ollama-local:
    provider: ollama
    model_id: llama3.2        # must be pulled first: ollama pull llama3.2

  # NVIDIA NIM — free tier at build.nvidia.com
  nvidia-llama:
    provider: nvidia
    model_id: meta/llama-3.3-70b-instruct
    api_key: nvapi-xxxx

  # Anthropic passthrough
  claude-sonnet:
    provider: anthropic
    model_id: claude-sonnet-4-6
    api_key: sk-ant-xxxx
```

### Adding a custom provider

Any OpenAI-compatible API works:

```yaml
providers:
  groq:
    base_url: https://api.groq.com/openai/v1

models:
  groq-llama:
    provider: groq
    model_id: llama-3.3-70b-versatile
    api_key: gsk_xxxx
```

---

## CLI reference

```
claude-proxy-ctl list              List all aliases and which is active
claude-proxy-ctl use <alias>       Switch active model
claude-proxy-ctl status            Show proxy health + current model info
claude-proxy-ctl logs              Follow logs (journalctl -f)
claude-proxy-ctl restart           Restart the systemd service
```

---

## Systemd service management

```bash
systemctl --user status  claude-proxy
systemctl --user start   claude-proxy
systemctl --user stop    claude-proxy
systemctl --user restart claude-proxy

journalctl --user -u claude-proxy -f     # live logs
journalctl --user -u claude-proxy -n 50  # last 50 lines
```

The service auto-starts on login (`WantedBy=default.target`).

---

## Updating proxy.py

```bash
# Pull latest proxy.py into the install directory, then restart
cp proxy.py ~/.local/share/claude-proxy/proxy.py
systemctl --user restart claude-proxy
```

---

## Troubleshooting

**Proxy won't start**
```bash
journalctl --user -u claude-proxy -n 40
# Common cause: port 8082 already in use
ss -tlnp | grep 8082
```

**Claude Code still hitting Anthropic directly**
```bash
echo $ANTHROPIC_BASE_URL    # should be http://localhost:8082
# If empty: source your ~/.bashrc or ~/.zshrc, or open a new terminal
```

**Ollama model not found**
```bash
ollama list                  # see what's pulled
ollama pull llama3.2         # pull the model you want
# Then update model_id in config.yaml to match
```

**NVIDIA 401 Unauthorized**
- Check `api_key` in config.yaml (should start with `nvapi-`)
- Get a key at https://build.nvidia.com (top-right corner)

**Streaming feels slow / cuts off**
- NVIDIA NIM free tier has rate limits — switch to Ollama for local speed
- Check proxy logs: `claude-proxy-ctl logs`

---

## NVIDIA NIM model IDs

Popular models available on the free tier:

| Alias suggestion    | model_id                                        |
|---------------------|-------------------------------------------------|
| nvidia-llama        | `meta/llama-3.3-70b-instruct`                  |
| nvidia-llama-small  | `meta/llama-3.2-3b-instruct`                   |
| nvidia-qwen         | `qwen/qwen2.5-72b-instruct`                    |
| nvidia-deepseek-r1  | `deepseek-ai/deepseek-r1`                      |
| nvidia-deepseek-v3  | `deepseek-ai/deepseek-v3`                      |
| nvidia-mistral      | `mistralai/mistral-large-2-instruct`           |
| nvidia-nemotron     | `nvidia/llama-3.1-nemotron-70b-instruct`       |
| nvidia-phi          | `microsoft/phi-4`                              |

Full list: https://build.nvidia.com/models

---

## Ollama model suggestions

```bash
ollama pull llama3.2              # general purpose, fast
ollama pull deepseek-coder-v2     # code-focused
ollama pull mistral               # good balance
ollama pull llava                 # multimodal (images)
ollama pull qwen2.5-coder:7b      # lightweight coder
```

---

## Architecture notes

The streaming pipeline:

```
Claude Code  ──SSE──►  proxy (FastAPI/uvicorn)
                            │
                            ├─ Anthropic provider:  raw passthrough
                            │
                            └─ NVIDIA/Ollama:
                                  1. Anthropic req  →  OpenAI req
                                  2. Stream OpenAI chunks
                                  3. OpenAI SSE  →  Anthropic SSE events:
                                       message_start
                                       content_block_start
                                       content_block_delta  (×N)
                                       content_block_stop
                                       message_delta
                                       message_stop
```

The proxy is stateless — config is re-read on every request, and the active
model file is checked on every request. This means you can switch models and
the very next Claude Code message uses it.
