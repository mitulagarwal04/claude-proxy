# claude-proxy Configuration Guide

Config file location: `~/.config/claude-proxy/config.yaml`

## Quick Start

1. Fill in your API keys in `config.yaml.template`
2. Run `claude-proxy-ctl use <alias>` to switch models
3. Or set `default_model` to your preferred model on startup

Every model alias can be selected in Claude Code via `/model` (if added as a custom model) or via `claude-proxy-ctl use <alias>`.

---

## Providers

| Provider  | Base URL |
|-----------|----------|
| `nvidia`  | https://integrate.api.nvidia.com/v1 |
| `ollama`  | http://localhost:11434/v1 |
| `anthropic` | https://api.anthropic.com |

You can override `base_url` per-model inside the model block.

---

## Model Aliases

### Ollama (local, no API key needed)
- Pull models with: `ollama pull <name>`
- List pulled models: `ollama list`

| Alias | Model ID |
|-------|----------|
| `ollama-local` | llama3.2 |
| `ollama-coder` | deepseek-coder-v2 |
| `ollama-vision` | llava (multimodal) |

### NVIDIA NIM (free tier available)
- Get your API key: https://build.nvidia.com → "Get API Key"
- Browse models: https://build.nvidia.com/models
- Free credits refresh monthly.

| Alias | Model ID |
|-------|----------|
| `nvidia-llama` | meta/llama-3.3-70b-instruct |
| `nvidia-qwen` | qwen/qwen3-coder-480b-a35b-instruct |
| `nvidia-mistral` | mistralai/mistral-large-2-instruct |
| `nvidia-deepseek-r1` | deepseek-ai/deepseek-r1 (reasoning tasks) |
| `nvidia-deepseek-v3` | deepseek-ai/deepseek-v3 (fast general purpose) |
| `nvidia-nemotron` | nvidia/llama-3.1-nemotron-70b-instruct |

### Anthropic (passthrough using your real Claude API key)
Lets you fall back to real Claude without changing `ANTHROPIC_BASE_URL`.

| Alias | Model ID |
|-------|----------|
| `claude-sonnet` | claude-sonnet-4-6 |
| `claude-opus` | claude-opus-4-6 |
| `claude-haiku` | claude-haiku-4-5-20251001 |

---

## Adding a Custom Provider

Any OpenAI-compatible API works — just set the provider `base_url` correctly.

Example with Groq:

```yaml
providers:
  groq:
    base_url: https://api.groq.com/openai/v1

models:
  groq-llama:
    provider: groq
    model_id: llama-3.3-70b-versatile
    api_key: gsk_REPLACE_ME
```
