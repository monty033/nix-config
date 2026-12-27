"""Cap Mnemosyne automatic context for local Ollama requests only.

The Mnemosyne memory provider appends a ``## Mnemosyne Context`` block to the
user message at turn start. Cloud routes keep the full block; requests sent
to the local Ollama endpoint get each memory line capped at 1,200 characters
so the 8 GB P4 spends fewer uncached tokens on prefill.
"""

from __future__ import annotations

import logging
import re
from urllib.parse import urlparse

logger = logging.getLogger(__name__)

_MEMORY_CAP = 1200
_MEMORY_HEADER = "## Mnemosyne Context"
_MEMORY_END = "</memory-context>"
_LINE_PREFIX = re.compile(
    r"^(?P<prefix>  \[[^\]]*\] \(importance [^)]*\)(?: \[[^\]]*\])* )"
)


def _is_ollama(provider: str | None, base_url: str | None) -> bool:
    if (provider or "").strip().lower() == "ollama":
        return True
    try:
        parsed = urlparse((base_url or "").strip())
    except ValueError:
        return False
    return parsed.hostname is not None and parsed.port == 11434


def _cap_content(content: str) -> str:
    if len(content) <= _MEMORY_CAP:
        return content
    cut = content[:_MEMORY_CAP].rstrip()
    boundary = cut.rfind(" ")
    if boundary >= max(1, _MEMORY_CAP // 2):
        cut = cut[:boundary].rstrip()
    return f"{cut}..."


def _cap_text(text: str) -> str:
    start = text.find(_MEMORY_HEADER)
    if start < 0:
        return text
    end = text.find(_MEMORY_END, start)
    if end < 0:
        end = len(text)
    lines = text[start:end].splitlines(keepends=True)
    changed = False
    capped_lines = []
    for line in lines:
        body = line.rstrip("\r\n")
        ending = line[len(body):]
        match = _LINE_PREFIX.match(body)
        if not match:
            capped_lines.append(line)
            continue
        content = body[match.end():]
        capped = _cap_content(content)
        if capped != content:
            changed = True
            capped_lines.append(match.group("prefix") + capped + ending)
        else:
            capped_lines.append(line)
    if not changed:
        return text
    return text[:start] + "".join(capped_lines) + text[end:]


def _cap_content_field(content):
    if isinstance(content, str):
        return _cap_text(content)
    if isinstance(content, list):
        changed = False
        parts = []
        for part in content:
            if isinstance(part, str):
                capped = _cap_text(part)
                if capped != part:
                    changed = True
                parts.append(capped)
            elif isinstance(part, dict) and isinstance(part.get("text"), str):
                capped = _cap_text(part["text"])
                if capped != part["text"]:
                    part = {**part, "text": capped}
                    changed = True
                parts.append(part)
            else:
                parts.append(part)
        return parts if changed else content
    return content


def _cap_request(request: dict) -> dict:
    messages = request.get("messages")
    if not isinstance(messages, list):
        return request
    changed = False
    capped_messages = []
    for message in messages:
        if isinstance(message, dict) and "content" in message:
            content = message["content"]
            capped = _cap_content_field(content)
            if capped != content:
                message = {**message, "content": capped}
                changed = True
        capped_messages.append(message)
    if not changed:
        return request
    return {**request, "messages": capped_messages}


def cap_ollama_request(*, request, provider=None, base_url=None, **kwargs):
    """LLM request middleware: cap memory context only for Ollama requests."""
    if not isinstance(request, dict):
        return None
    if not _is_ollama(provider, base_url):
        return None
    try:
        capped = _cap_request(request)
    except Exception:
        logger.debug("ollama-memory-cap: skipping request", exc_info=True)
        return None
    if capped is request:
        return None
    return {
        "request": capped,
        "source": "ollama-memory-cap",
        "reason": "capped Mnemosyne context for Ollama",
    }


def register(ctx) -> None:
    ctx.register_middleware("llm_request", cap_ollama_request)
