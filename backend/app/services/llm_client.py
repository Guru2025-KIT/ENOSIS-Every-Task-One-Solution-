"""
AI text/vision client for the CO-PO helpers (screenshot reader, non-attainment analysis).

Order of use: Groq first (the key the AI assistant already uses), Gemini only as an optional fallback.

* ``generate``      - text or JSON answer; optionally with an image and/or live web search.
* ``extract_json``  - the first JSON object found in a model answer.

Groq models:  text -> GROQ_MODEL, picture -> GROQ_VISION_MODEL, web search -> GROQ_SEARCH_MODEL (groq/compound).
Nothing is sent anywhere when neither GROQ_API_KEY nor GEMINI_API_KEY is set.
"""
from __future__ import annotations

import base64
import json
import logging
import re
import time
import urllib.error
import urllib.request
from typing import Any, Dict, List, Optional, Tuple

from app.core.config import settings

logger = logging.getLogger("gemini_client")

_ENDPOINT = "https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent"
_FALLBACK_MODELS = ["gemini-2.5-flash", "gemini-2.5-flash-lite", "gemini-flash-latest"]
_LIST_ENDPOINT = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200"
_GOOD_MODEL = {}  # kind -> model that last worked (so a retired model is not retried every call)

_GENERIC_ERROR = ("The AI service is not available right now. Please try again in a minute. "
                  "If this keeps happening, ask the administrator to check the AI settings.")


class LlmError(Exception):
    """The AI call failed; the message is safe to show to the faculty."""





def gemini_configured() -> bool:
    return bool(settings.GEMINI_API_KEY.strip())


def _models() -> List[str]:
    first = [_GOOD_MODEL["gemini"]] if _GOOD_MODEL.get("gemini") else []
    return [m for m in dict.fromkeys([*first, settings.GEMINI_MODEL, *_FALLBACK_MODELS]) if m]


def _gemini_discover() -> List[str]:
    """Asks Google which models this key can use (newest flash models first). Used only when the fixed list failed."""
    try:
        req = urllib.request.Request(_LIST_ENDPOINT, headers={"x-goog-api-key": settings.GEMINI_API_KEY.strip()})
        with urllib.request.urlopen(req, timeout=20) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except Exception as exc:
        logger.warning("Gemini model list failed: %s", exc)
        return []
    names = []
    for m in data.get("models", []):
        name = str(m.get("name", "")).replace("models/", "")
        if "generateContent" not in (m.get("supportedGenerationMethods") or []):
            continue
        if "flash" not in name or re.search(r"image|tts|live|audio|embed|preview-0|exp|thinking|robotics|computer", name):
            continue
        names.append(name)
    return sorted(set(names), reverse=True)[:6]


def _post(model: str, body: Dict[str, Any]) -> Dict[str, Any]:
    req = urllib.request.Request(
        _ENDPOINT.format(model=model),
        data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json", "x-goog-api-key": settings.GEMINI_API_KEY.strip()},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=settings.GEMINI_TIMEOUT_SECONDS) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _gemini_generate(
    prompt: str,
    *,
    system: Optional[str] = None,
    image: Optional[Tuple[bytes, str]] = None,
    search: bool = False,
    json_mode: bool = False,
    temperature: float = 0.2,
) -> Tuple[str, List[Dict[str, str]]]:
    """Returns (answer text, [{"title", "url"}] sources used by Google Search grounding)."""
    if not gemini_configured():
        raise LlmError("Gemini is not configured.")
    parts: List[Dict[str, Any]] = [{"text": prompt}]
    if image is not None:
        data, mime = image
        parts.append({"inline_data": {"mime_type": mime, "data": base64.b64encode(data).decode()}})
    body: Dict[str, Any] = {
        "contents": [{"role": "user", "parts": parts}],
        "generationConfig": {"temperature": temperature},
    }
    if system:
        body["systemInstruction"] = {"parts": [{"text": system}]}
    if search:
        body["tools"] = [{"google_search": {}}]
    if json_mode and not search:  # Gemini cannot combine search grounding with JSON mode
        body["generationConfig"]["responseMimeType"] = "application/json"

    last: Optional[str] = None
    tried: List[str] = []
    queue = list(_models())
    discovered = False
    while queue:
        model = queue.pop(0)
        if model in tried:
            continue
        tried.append(model)
        try:
            data = _post(model, body)
        except urllib.error.HTTPError as exc:
            detail = ""
            try:
                detail = json.loads(exc.read().decode("utf-8")).get("error", {}).get("message", "")
            except Exception:
                pass
            last = f"{exc.code} {detail}".strip()
            logger.warning("Gemini %s failed: %s", model, last)
            if exc.code in (400, 401, 403):
                if "API key" in detail or exc.code in (401, 403):
                    raise LlmError("The Gemini API key was rejected. Check GEMINI_API_KEY.") from exc
            if not queue and not discovered:  # every fixed model failed (e.g. retired) -> ask Google what exists
                discovered = True
                queue.extend(_gemini_discover())
            continue
        except Exception as exc:  # timeout / network
            last = str(exc)
            logger.warning("Gemini %s failed: %s", model, last)
            if not queue and not discovered:
                discovered = True
                queue.extend(_gemini_discover())
            continue
        cands = data.get("candidates") or []
        if not cands:
            last = "empty answer"
            continue
        cand = cands[0]
        text = "".join(p.get("text", "") for p in (cand.get("content", {}).get("parts") or []))
        if not text.strip():
            last = "empty answer"
            continue
        sources: List[Dict[str, str]] = []
        for ch in (cand.get("groundingMetadata", {}).get("groundingChunks") or []):
            web = ch.get("web") or {}
            if web.get("uri"):
                sources.append({"title": web.get("title", "") or web["uri"], "url": web["uri"]})
        seen, uniq = set(), []
        for s in sources:
            if s["url"] not in seen:
                seen.add(s["url"])
                uniq.append(s)
        _GOOD_MODEL["gemini"] = model
        return text, uniq
    logger.error("Gemini gave no answer (%s)", last)
    raise LlmError(_GENERIC_ERROR)


def extract_json(text: str) -> Any:
    """Parses the JSON object/array in a model answer (reasoning tags, code fences, and chatter are ignored)."""
    t = re.sub(r"<think>.*?</think>", "", text, flags=re.S | re.I).strip()
    fence = re.search(r"```(?:json)?\s*([\s\S]*?)\s*```", t, flags=re.I)
    if fence:
        t = fence.group(1).strip()
    try:
        return json.loads(t)
    except ValueError:
        pass
    decoder = json.JSONDecoder()
    for idx, ch in enumerate(t):
        if ch in "{[":
            try:
                obj, _ = decoder.raw_decode(t, idx)
                return obj
            except ValueError:
                continue
    raise LlmError("The AI answer could not be understood. Try again.")


# ───────────────────────────── Groq (first choice) ──────────────────────────

def groq_configured() -> bool:
    return bool(settings.GROQ_API_KEY.strip())


def is_configured() -> bool:
    return groq_configured() or gemini_configured()


def provider_names() -> List[str]:
    return [n for n, ok in (("groq", groq_configured()), ("gemini", gemini_configured())) if ok]


def _groq_sources(message: Any) -> List[Dict[str, str]]:
    """Web pages used by the compound (search) model."""
    out: List[Dict[str, str]] = []
    tools = getattr(message, "executed_tools", None) or []
    for t in tools:
        sr = getattr(t, "search_results", None)
        results = getattr(sr, "results", None) if sr is not None else None
        if results is None and isinstance(sr, dict):
            results = sr.get("results")
        for r in results or []:
            url = r.get("url") if isinstance(r, dict) else getattr(r, "url", None)
            title = r.get("title") if isinstance(r, dict) else getattr(r, "title", None)
            if url:
                out.append({"title": title or url, "url": url})
    return out


_GROQ_VISION_FALLBACKS = [
    "meta-llama/llama-4-scout-17b-16e-instruct",
    "meta-llama/llama-4-maverick-17b-128e-instruct",
    "llama-3.2-90b-vision-preview",
    "llama-3.2-11b-vision-preview",
]


def _groq_discover_vision(client: Any) -> List[str]:
    try:
        ids = [getattr(m, "id", "") for m in client.models.list().data]
    except Exception as exc:
        logger.warning("Groq model list failed: %s", exc)
        return []
    return [i for i in ids if re.search(r"vision|llama-4|scout|maverick|-vl", i or "") and "guard" not in i]


def _groq_generate(
    prompt: str, system: Optional[str], image: Optional[Tuple[bytes, str]], search: bool,
    json_mode: bool, temperature: float,
) -> Tuple[str, List[Dict[str, str]]]:
    from groq import Groq

    client = Groq(api_key=settings.GROQ_API_KEY.strip(), timeout=max(settings.GEMINI_TIMEOUT_SECONDS, 60), max_retries=1)
    messages: List[Dict[str, Any]] = []
    if system:
        messages.append({"role": "system", "content": system})
    if image is not None:
        data, mime = image
        url = f"data:{mime};base64,{base64.b64encode(data).decode()}"
        messages.append({"role": "user", "content": [
            {"type": "text", "text": prompt}, {"type": "image_url", "image_url": {"url": url}}]})
        models = [_GOOD_MODEL.get("groq_vision"), settings.GROQ_VISION_MODEL, *_GROQ_VISION_FALLBACKS]
        kind = "groq_vision"
    elif search:
        messages.append({"role": "user", "content": prompt})
        models = [_GOOD_MODEL.get("groq_search"), settings.GROQ_SEARCH_MODEL, "groq/compound-mini"]
        kind = "groq_search"
    else:
        messages.append({"role": "user", "content": prompt})
        models = [_GOOD_MODEL.get("groq_text"), settings.GROQ_MODEL, "llama-3.3-70b-versatile",
                  "openai/gpt-oss-20b", "openai/gpt-oss-120b"]
        kind = "groq_text"
    models = [m for m in dict.fromkeys(models) if m]
    last: Optional[str] = None
    discovered = False
    queue = list(models)
    while queue:
        model = queue.pop(0)
        for use_json in ((True, False) if (json_mode and not search) else (False,)):
            try:
                kwargs: Dict[str, Any] = {"model": model, "messages": messages, "temperature": temperature}
                if use_json:
                    kwargs["response_format"] = {"type": "json_object"}
                resp = client.chat.completions.create(**kwargs)
                msg = resp.choices[0].message
                text = (msg.content or "").strip()
                if text:
                    if json_mode and not search:
                        extract_json(text)  # ensure valid JSON before accepting; otherwise try fallback model
                    _GOOD_MODEL[kind] = model
                    return text, (_groq_sources(msg) if search else [])
                last = "empty answer"
            except Exception as exc:
                last = str(exc)[:300]
                logger.warning("Groq %s failed: %s", model, last)
                if "401" in last or "invalid api key" in last.lower():
                    raise LlmError("The Groq API key was rejected. Check GROQ_API_KEY.") from exc
                if "rate" in last.lower() and "limit" in last.lower():
                    time.sleep(2)
                if re.search(r"404|not_found|does not exist|decommission|no access|not available", last, re.I):
                    break  # a missing/retired model is not fixed by retrying it without JSON mode
        if not queue and not discovered and image is not None and kind == "groq_vision":
            discovered = True  # every fixed vision model failed -> ask Groq which vision models this key has
            queue.extend(m for m in _groq_discover_vision(client) if m not in models)
    logger.error("Groq gave no answer (%s)", last)
    raise LlmError(_GENERIC_ERROR)


def generate(
    prompt: str,
    *,
    system: Optional[str] = None,
    image: Optional[Tuple[bytes, str]] = None,
    search: bool = False,
    json_mode: bool = False,
    temperature: float = 0.2,
) -> Tuple[str, List[Dict[str, str]]]:
    """Groq first; Gemini when Groq is not configured or fails. Returns (text, web sources)."""
    if not is_configured():
        raise LlmError("The AI helper is not set up. Add GROQ_API_KEY (or GEMINI_API_KEY) to the backend .env file.")
    errors: List[str] = []
    if groq_configured():
        try:
            return _groq_generate(prompt, system, image, search, json_mode, temperature)
        except LlmError as exc:
            errors.append(str(exc))
            if "key was rejected" in str(exc) and not gemini_configured():
                raise
    if gemini_configured():
        try:
            return _gemini_generate(prompt, system=system, image=image, search=search,
                                    json_mode=json_mode, temperature=temperature)
        except LlmError as exc:
            errors.append(str(exc))
    logger.error("All AI providers failed: %s", " | ".join(errors))
    if any("key was rejected" in e for e in errors):
        raise LlmError(next(e for e in errors if "key was rejected" in e))
    raise LlmError(_GENERIC_ERROR)


def active_model(kind: str = "text") -> str:
    if groq_configured():
        return {"vision": settings.GROQ_VISION_MODEL, "search": settings.GROQ_SEARCH_MODEL}.get(kind, settings.GROQ_MODEL)
    return _models()[0]
