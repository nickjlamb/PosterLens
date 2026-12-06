"""
PosterLens LLM proxy.

The iOS app never holds an OpenAI or Perplexity key. It sends chat-completion
requests here (through API Gateway); this function checks them, applies the
server-side policy below, adds the provider key from Secret Manager and passes
the provider's response back unchanged.

Rotating a key is therefore a server-only job: see rotate_key.sh.

Routes (API Gateway appends the path):
    POST /v2/llm/openai/chat
    POST /v2/llm/perplexity/chat
    GET  /v2/app-config        update prompt settings for the app

Environment:
    OPENAI_API_KEY, PERPLEXITY_API_KEY   injected from Secret Manager (--set-secrets)
    OPENAI_MODEL       model forced on every OpenAI call   (default gpt-5.6-terra)
    PERPLEXITY_MODEL   model forced on every Perplexity call (default sonar-pro)
    APPCHECK_MODE      off | monitor | enforce               (default monitor)
    RATE_LIMIT_PER_10_MIN  requests per client per instance  (default 60)
    MIN_APP_VERSION     builds below this see a blocking "please update" screen (default 0 = off)
    LATEST_APP_VERSION  builds below this see a dismissible "update available" prompt (default off)
    UPDATE_MESSAGE      optional text for the prompt
"""

import json
import os
import threading
import time
from collections import defaultdict, deque

import functions_framework
import requests
from flask import Request, make_response



def emit(**fields):
    """One JSON line per event on stdout. Cloud Run keeps these as structured logs;
    the Python logger's INFO level is dropped under functions-framework."""
    fields.setdefault("severity", "INFO")
    print(json.dumps(fields), flush=True)

UPSTREAM_TIMEOUT_S = 90
MAX_MESSAGES = 40
MAX_TOTAL_CHARS = 150_000  # long posters plus chat history fit comfortably

PROVIDERS = {
    "openai": {
        "url": "https://api.openai.com/v1/chat/completions",
        "key_env": "OPENAI_API_KEY",
        "model_env": "OPENAI_MODEL",
        "default_model": "gpt-5.6-terra",
        # Only these fields are forwarded; anything else in the body is dropped.
        "allowed_fields": {"messages", "max_completion_tokens", "reasoning_effort", "temperature"},
        "token_field": "max_completion_tokens",
        "max_tokens": 4096,
    },
    "perplexity": {
        "url": "https://api.perplexity.ai/chat/completions",
        "key_env": "PERPLEXITY_API_KEY",
        "model_env": "PERPLEXITY_MODEL",
        "default_model": "sonar-pro",
        "allowed_fields": {
            "messages", "max_tokens", "temperature", "return_citations", "return_images",
            "return_related_questions", "search_domain_filter", "search_recency_filter",
        },
        "token_field": "max_tokens",
        "max_tokens": 2000,
    },
}


# --------------------------------------------------------------------------- helpers

def error(status: int, message: str):
    """Errors use the providers' own shape so the app's existing parsers read them."""
    resp = make_response(json.dumps({"error": {"message": message, "type": "proxy_error"}}), status)
    resp.headers["Content-Type"] = "application/json"
    return resp


def provider_from_path(path: str):
    parts = [p for p in path.split("/") if p]
    # .../llm/<provider>/chat
    if len(parts) >= 3 and parts[-1] == "chat" and parts[-3] == "llm":
        return parts[-2] if parts[-2] in PROVIDERS else None
    return None


def client_id(request: Request) -> str:
    fwd = request.headers.get("X-Forwarded-For", "")
    return fwd.split(",")[0].strip() or request.remote_addr or "unknown"


class RateLimiter:
    """Sliding window per client, per instance. A brake on abuse, not a billing control:
    the provider spend caps remain the backstop."""

    def __init__(self, limit: int, window_s: int = 600):
        self.limit, self.window_s = limit, window_s
        self.hits = defaultdict(deque)
        self.lock = threading.Lock()

    def allow(self, key: str) -> bool:
        now = time.time()
        with self.lock:
            q = self.hits[key]
            while q and now - q[0] > self.window_s:
                q.popleft()
            if len(q) >= self.limit:
                return False
            q.append(now)
            return True


limiter = RateLimiter(int(os.environ.get("RATE_LIMIT_PER_10_MIN", "60")))

_firebase_app = None


def verify_app_check(token: str) -> bool:
    global _firebase_app
    try:
        import firebase_admin
        from firebase_admin import app_check
        if _firebase_app is None:
            _firebase_app = firebase_admin.initialize_app()
        app_check.verify_token(token)
        return True
    except Exception as exc:  # invalid, expired, or wrong project
        emit(severity="WARNING", event="appcheck_error", error=type(exc).__name__)
        return False


def check_app(request: Request):
    """Returns (app_check_result, error response or None)."""
    mode = os.environ.get("APPCHECK_MODE", "monitor").lower()
    if mode == "off":
        return "off", None
    token = request.headers.get("X-Firebase-AppCheck", "")
    result = "missing" if not token else ("valid" if verify_app_check(token) else "invalid")
    if result != "valid" and mode == "enforce":
        emit(severity="WARNING", event="rejected", appcheck=result, path=request.path)
        return result, error(401, "This version of PosterLens is out of date. Please update from the App Store.")
    return result, None


def build_body(provider: str, body: dict) -> dict:
    """Apply server policy. Raises ValueError with a user-safe message."""
    cfg = PROVIDERS[provider]
    messages = body.get("messages")
    if not isinstance(messages, list) or not messages:
        raise ValueError("messages must be a non-empty list")
    if len(messages) > MAX_MESSAGES:
        raise ValueError("too many messages")
    total = 0
    for m in messages:
        if not isinstance(m, dict) or m.get("role") not in {"system", "user", "assistant"} \
                or not isinstance(m.get("content"), str):
            raise ValueError("each message needs a role and string content")
        total += len(m["content"])
    if total > MAX_TOTAL_CHARS:
        raise ValueError("request too large")

    out = {k: v for k, v in body.items() if k in cfg["allowed_fields"]}
    out["model"] = os.environ.get(cfg["model_env"], cfg["default_model"])  # server decides
    out["stream"] = False
    tf = cfg["token_field"]
    try:
        requested = int(out.get(tf, cfg["max_tokens"]))
    except (TypeError, ValueError):
        requested = cfg["max_tokens"]
    out[tf] = max(1, min(requested, cfg["max_tokens"]))
    return out


# --------------------------------------------------------------------------- entry point

def app_config():
    """Read by the app at launch. Deliberately not behind App Check: out-of-date
    builds must always be able to learn that they need updating."""
    payload = {
        "minimumVersion": os.environ.get("MIN_APP_VERSION", "0").strip() or "0",
        "latestVersion": os.environ.get("LATEST_APP_VERSION", "").strip(),
        "message": os.environ.get("UPDATE_MESSAGE", "").strip(),
    }
    resp = make_response(json.dumps(payload), 200)
    resp.headers["Content-Type"] = "application/json"
    resp.headers["Cache-Control"] = "public, max-age=300"
    return resp


@functions_framework.http
def llm_proxy(request: Request):
    if request.path.rstrip("/").endswith("/app-config"):
        return app_config() if request.method == "GET" else error(405, "GET only")

    if request.method != "POST":
        return error(405, "POST only")

    provider = provider_from_path(request.path)
    if provider is None:
        return error(404, "unknown route")

    appcheck, rejected = check_app(request)
    if rejected is not None:
        return rejected

    if not limiter.allow(client_id(request)):
        return error(429, "Too many requests. Please wait a few minutes and try again.")

    body = request.get_json(silent=True)
    if not isinstance(body, dict):
        return error(400, "body must be JSON")
    try:
        upstream_body = build_body(provider, body)
    except ValueError as exc:
        return error(400, str(exc))

    cfg = PROVIDERS[provider]
    key = os.environ.get(cfg["key_env"], "").strip()
    if not key:
        emit(severity="ERROR", event="missing_key", key=cfg["key_env"])
        return error(503, f"{provider} is not configured on the server")

    started = time.time()
    try:
        upstream = requests.post(
            cfg["url"],
            headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
            data=json.dumps(upstream_body),
            timeout=UPSTREAM_TIMEOUT_S,
        )
    except requests.Timeout:
        return error(504, f"{provider} took too long to respond")
    except requests.RequestException as exc:
        emit(severity="ERROR", event="upstream_error", provider=provider, error=type(exc).__name__)
        return error(502, f"could not reach {provider}")

    # Never log prompt or response content: posters can be unpublished data.
    emit(event="request", provider=provider, model=upstream_body["model"], status=upstream.status_code,
         appcheck=appcheck, ms=int((time.time() - started) * 1000),
         req_chars=sum(len(m["content"]) for m in upstream_body["messages"]))
    if upstream.status_code == 401:
        # Our key is wrong or revoked. Don't leak the provider's message; flag it loudly in logs.
        emit(severity="ERROR", event="server_key_rejected", provider=provider)
        return error(503, f"{provider} is temporarily unavailable")

    resp = make_response(upstream.content, upstream.status_code)
    resp.headers["Content-Type"] = upstream.headers.get("Content-Type", "application/json")
    return resp
