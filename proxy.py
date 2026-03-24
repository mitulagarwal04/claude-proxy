#!/usr/bin/env python3
"""
claude-proxy — local API proxy between Claude Code and LLM providers.

Translates Anthropic /v1/messages ↔ OpenAI-compatible format.
Supports: NVIDIA NIM, Ollama, Anthropic passthrough.
Config: ~/.config/claude-proxy/config.yaml
"""

import json
import logging
import os
import time
import uuid
from pathlib import Path
from typing import AsyncGenerator

import httpx
import yaml
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse, StreamingResponse

# ─── Paths ────────────────────────────────────────────────────────────────────

CONFIG_DIR = Path.home() / ".config" / "claude-proxy"
CONFIG_FILE = CONFIG_DIR / "config.yaml"
ACTIVE_MODEL_FILE = CONFIG_DIR / "active_model"

# ─── App setup ────────────────────────────────────────────────────────────────

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    datefmt="%H:%M:%S",
)
log = logging.getLogger("claude-proxy")

app = FastAPI(title="claude-proxy", version="1.0.0")

# ─── Config helpers ───────────────────────────────────────────────────────────


def load_config() -> dict:
    if not CONFIG_FILE.exists():
        raise RuntimeError(f"Config not found: {CONFIG_FILE}. Run install.sh first.")
    with open(CONFIG_FILE) as f:
        return yaml.safe_load(f)


def get_active_model(config: dict) -> str:
    """Return the currently active model alias."""
    if ACTIVE_MODEL_FILE.exists():
        alias = ACTIVE_MODEL_FILE.read_text().strip()
        if alias in config["models"]:
            return alias
    return config.get("default_model", next(iter(config["models"])))


def set_active_model(alias: str) -> None:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    ACTIVE_MODEL_FILE.write_text(alias)


# ─── Format conversion: Anthropic → OpenAI ────────────────────────────────────


def extract_text_from_content(content) -> str:
    """Flatten Anthropic content (str or list of blocks) into a plain string."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for block in content:
            if isinstance(block, dict):
                if block.get("type") == "text":
                    parts.append(block.get("text", ""))
                # tool_result, image, etc. — skip for now
        return "\n".join(parts)
    return str(content)


def anthropic_to_openai(body: dict, model_id: str) -> dict:
    """Convert an Anthropic /v1/messages request body to OpenAI chat completions."""
    messages = []

    # System prompt (Anthropic has a top-level field; OpenAI uses a system role message)
    system = body.get("system")
    if system:
        messages.append({"role": "system", "content": extract_text_from_content(system)})

    # Conversation turns
    for msg in body.get("messages", []):
        role = msg["role"]
        content = extract_text_from_content(msg["content"])
        messages.append({"role": role, "content": content})

    oai: dict = {
        "model": model_id,
        "messages": messages,
        "stream": body.get("stream", False),
    }

    # Forward optional sampling params
    for key in ("max_tokens", "temperature", "top_p", "stop"):
        if key in body:
            oai[key] = body[key]

    return oai


# ─── Format conversion: OpenAI → Anthropic ────────────────────────────────────


def openai_to_anthropic(oai_resp: dict, model_alias: str) -> dict:
    """Convert an OpenAI chat completion response to Anthropic message format."""
    choice = oai_resp["choices"][0]
    text = choice["message"].get("content") or ""

    finish = choice.get("finish_reason", "stop")
    stop_reason = "max_tokens" if finish == "length" else "end_turn"

    usage = oai_resp.get("usage", {})
    return {
        "id": f"msg_{uuid.uuid4().hex[:24]}",
        "type": "message",
        "role": "assistant",
        "content": [{"type": "text", "text": text}],
        "model": model_alias,
        "stop_reason": stop_reason,
        "stop_sequence": None,
        "usage": {
            "input_tokens": usage.get("prompt_tokens", 0),
            "output_tokens": usage.get("completion_tokens", 0),
        },
    }


# ─── Streaming: OpenAI SSE → Anthropic SSE ────────────────────────────────────


def _sse(event: str, data: dict) -> str:
    return f"event: {event}\ndata: {json.dumps(data)}\n\n"


async def stream_openai_to_anthropic(
    response: httpx.Response,
    model_alias: str,
    msg_id: str,
) -> AsyncGenerator[str, None]:
    """
    Consume an OpenAI streaming response and re-emit it as Anthropic SSE events.

    OpenAI stream:
        data: {"choices":[{"delta":{"content":"Hi"},"finish_reason":null}]}
        data: [DONE]

    Anthropic stream:
        event: message_start
        event: content_block_start
        event: content_block_delta  (repeated)
        event: content_block_stop
        event: message_delta
        event: message_stop
    """
    # ── Preamble ──────────────────────────────────────────────────────────────
    yield _sse("message_start", {
        "type": "message_start",
        "message": {
            "id": msg_id,
            "type": "message",
            "role": "assistant",
            "content": [],
            "model": model_alias,
            "stop_reason": None,
            "stop_sequence": None,
            "usage": {"input_tokens": 0, "output_tokens": 1},
        },
    })
    yield _sse("content_block_start", {
        "type": "content_block_start",
        "index": 0,
        "content_block": {"type": "text", "text": ""},
    })
    yield _sse("ping", {"type": "ping"})

    # ── Token stream ──────────────────────────────────────────────────────────
    output_tokens = 0
    finish_reason = "stop"

    async for raw_line in response.aiter_lines():
        if not raw_line.startswith("data: "):
            continue
        payload = raw_line[6:].strip()
        if payload == "[DONE]":
            break
        try:
            chunk = json.loads(payload)
        except json.JSONDecodeError:
            continue

        choices = chunk.get("choices", [])
        if not choices:
            continue

        choice = choices[0]
        delta = choice.get("delta", {})
        text = delta.get("content") or ""
        reason = choice.get("finish_reason")
        if reason:
            finish_reason = reason

        if text:
            output_tokens += 1
            yield _sse("content_block_delta", {
                "type": "content_block_delta",
                "index": 0,
                "delta": {"type": "text_delta", "text": text},
            })

    # ── Epilogue ──────────────────────────────────────────────────────────────
    yield _sse("content_block_stop", {"type": "content_block_stop", "index": 0})

    stop_reason = "max_tokens" if finish_reason == "length" else "end_turn"
    yield _sse("message_delta", {
        "type": "message_delta",
        "delta": {"stop_reason": stop_reason, "stop_sequence": None},
        "usage": {"output_tokens": output_tokens},
    })
    yield _sse("message_stop", {"type": "message_stop"})


# ─── Provider dispatch helpers ────────────────────────────────────────────────


def resolve_model(body: dict, config: dict) -> tuple[str, dict]:
    """
    Return (alias, model_config) for this request.

    Priority:
      1. If the request's `model` field matches a known alias → use it directly.
      2. Otherwise fall back to the active model from disk.
    """
    requested = body.get("model", "")
    if requested in config["models"]:
        return requested, config["models"][requested]
    alias = get_active_model(config)
    return alias, config["models"][alias]


def build_openai_headers(api_key: str) -> dict:
    return {
        "Authorization": f"Bearer {api_key}",
        "Content-Type": "application/json",
    }


# ─── Routes ───────────────────────────────────────────────────────────────────


@app.post("/v1/messages")
async def messages(request: Request):
    config = load_config()
    body = await request.json()
    is_streaming = body.get("stream", False)

    alias, model_cfg = resolve_model(body, config)
    provider_name = model_cfg["provider"]
    provider_cfg = config.get("providers", {}).get(provider_name, {})

    log.info("→ %s  provider=%s  model=%s  stream=%s",
             alias, provider_name, model_cfg["model_id"], is_streaming)

    # ── Anthropic passthrough ─────────────────────────────────────────────────
    if provider_name == "anthropic":
        base_url = provider_cfg.get("base_url", "https://api.anthropic.com")
        api_key = model_cfg.get("api_key") or os.environ.get("ANTHROPIC_API_KEY", "")

        fwd_body = {**body, "model": model_cfg["model_id"]}

        fwd_headers = {
            "x-api-key": api_key,
            "anthropic-version": request.headers.get("anthropic-version", "2023-06-01"),
            "content-type": "application/json",
        }
        # Forward any beta feature headers Claude Code sends
        for h in ("anthropic-beta", "anthropic-dangerous-direct-browser-access"):
            if h in request.headers:
                fwd_headers[h] = request.headers[h]

        if is_streaming:
            async def _anthropic_stream():
                async with httpx.AsyncClient(timeout=300) as client:
                    async with client.stream(
                        "POST", f"{base_url}/v1/messages",
                        json=fwd_body, headers=fwd_headers
                    ) as resp:
                        if resp.status_code != 200:
                            body_bytes = await resp.aread()
                            log.error("Anthropic error %d: %s", resp.status_code, body_bytes)
                            yield body_bytes
                            return
                        async for chunk in resp.aiter_bytes():
                            yield chunk

            return StreamingResponse(_anthropic_stream(), media_type="text/event-stream")

        async with httpx.AsyncClient(timeout=120) as client:
            resp = await client.post(
                f"{base_url}/v1/messages", json=fwd_body, headers=fwd_headers
            )
        if resp.status_code != 200:
            raise HTTPException(status_code=resp.status_code, detail=resp.text)
        return JSONResponse(resp.json())

    # ── OpenAI-compatible providers (NVIDIA NIM, Ollama, …) ──────────────────
    base_url = provider_cfg.get("base_url", "http://localhost:11434/v1")
    api_key = model_cfg.get("api_key", "ollama")  # Ollama accepts any non-empty key

    oai_body = anthropic_to_openai(body, model_cfg["model_id"])
    headers = build_openai_headers(api_key)
    endpoint = f"{base_url.rstrip('/')}/chat/completions"

    if is_streaming:
        msg_id = f"msg_{uuid.uuid4().hex[:24]}"

        async def _openai_stream():
            async with httpx.AsyncClient(timeout=300) as client:
                async with client.stream(
                    "POST", endpoint, json=oai_body, headers=headers
                ) as resp:
                    if resp.status_code != 200:
                        err = await resp.aread()
                        log.error("Provider error %d: %s", resp.status_code, err)
                        yield _sse("error", {
                            "type": "error",
                            "error": {"type": "api_error", "message": err.decode(errors="replace")},
                        })
                        return
                    async for event in stream_openai_to_anthropic(resp, alias, msg_id):
                        yield event

        return StreamingResponse(_openai_stream(), media_type="text/event-stream")

    # Non-streaming
    async with httpx.AsyncClient(timeout=120) as client:
        resp = await client.post(endpoint, json=oai_body, headers=headers)

    if resp.status_code != 200:
        log.error("Provider error %d: %s", resp.status_code, resp.text)
        raise HTTPException(status_code=resp.status_code, detail=resp.text)

    return JSONResponse(openai_to_anthropic(resp.json(), alias))


@app.get("/health")
async def health():
    config = load_config()
    alias = get_active_model(config)
    cfg = config["models"][alias]
    return {
        "status": "ok",
        "active_model": alias,
        "provider": cfg["provider"],
        "model_id": cfg["model_id"],
    }


@app.get("/v1/models")
async def list_models():
    """Stub so Claude Code's model switcher doesn't 404."""
    config = load_config()
    return {
        "object": "list",
        "data": [
            {
                "id": alias,
                "object": "model",
                "created": int(time.time()),
                "owned_by": cfg.get("provider", "unknown"),
            }
            for alias, cfg in config["models"].items()
        ],
    }


@app.post("/proxy/model/{alias}")
async def switch_model(alias: str):
    """Internal endpoint used by claude-proxy-ctl to switch active model."""
    config = load_config()
    if alias not in config["models"]:
        raise HTTPException(
            status_code=404,
            detail=f"Model alias '{alias}' not in config. Available: {list(config['models'].keys())}",
        )
    set_active_model(alias)
    cfg = config["models"][alias]
    log.info("Switched to %s (%s / %s)", alias, cfg["provider"], cfg["model_id"])
    return {"status": "ok", "active_model": alias, "model_id": cfg["model_id"]}
