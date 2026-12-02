"""Saved model connections (ai-connections.json), loopback-only endpoints and capability checks.

Mirrors windows/src/AiGym/AiConnections.cs and AiChat.cs. Keys never go into the shared file:
macOS and Linux keep a remembered key in the desktop keyring, keyed by the connection Id.
"""
from __future__ import annotations

import http.client
import ipaddress
import json
import re
import threading
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any, Callable
from urllib.parse import urlsplit

from . import netjson, store

MODELS, CHAT = 0, 1
CAPABILITY_NAMES = {0: "Models", 1: "Chat", 2: "Embeddings", 3: "Reranking"}
FILE = "ai-connections.json"


class EndpointError(ValueError):
    pass


def validate_endpoint(value: str) -> str:
    """LocalAiClient.ValidateEndpoint: loopback only, never resolved through DNS; returns the normalized base URL."""
    text = (value or "").strip()
    parts = urlsplit(text)
    if parts.scheme not in ("http", "https") or not parts.netloc:
        raise EndpointError("Use an http or https address such as http://127.0.0.1:8080/.")
    if parts.username or parts.password or parts.query or parts.fragment:
        raise EndpointError("Remove the user name, query or fragment from the address.")
    host = (parts.hostname or "").strip("[]")
    if host.lower() == "localhost":
        host = "127.0.0.1"
    else:
        try:
            address = ipaddress.ip_address(host)
        except ValueError:
            raise EndpointError("Use localhost or a loopback address. AI Gym only connects to servers on this computer.") from None
        if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped is not None:
            raise EndpointError("Use 127.0.0.1 instead of an IPv4-mapped address.")
        if not address.is_loopback:
            raise EndpointError("Use localhost or a loopback address. AI Gym only connects to servers on this computer.")
        host = str(address)
    if parts.path not in ("", "/", "/v1", "/v1/"):
        raise EndpointError("Use the server root or /v1 as the path.")
    try:
        port = parts.port
    except ValueError:
        raise EndpointError("The port is not valid.") from None
    default = 80 if parts.scheme == "http" else 443
    shown = f"[{host}]" if ":" in host else host
    return f"{parts.scheme}://{shown}{'' if port in (None, default) else f':{port}'}/"


def now_text() -> netjson.Verbatim:
    value = datetime.now(timezone.utc)
    return netjson.Verbatim(value.strftime("%Y-%m-%dT%H:%M:%S") + f".{value.microsecond * 10:07d}+00:00")


@dataclass
class Connection:
    id: str
    name: str
    endpoint: str
    model: str
    managed_capability: int | None = None
    request_budget: int | None = None
    observed_context: dict | None = None
    checks: list[dict] = field(default_factory=list)
    extra: dict = field(default_factory=dict)

    @property
    def display_name(self) -> str:
        return self.name.replace(" · managed chat", "")

    def last_check(self, capability: int) -> dict | None:
        return next((c for c in reversed(self.checks) if c.get("Capability") == capability), None)

    @classmethod
    def from_json(cls, raw: dict) -> "Connection":
        known = {"Id", "Name", "Endpoint", "Model", "ManagedCapability", "Secret", "RequestBudgetTokens", "ObservedContext", "Checks"}
        return cls(str(raw.get("Id", "")).lower(), raw.get("Name") or "Local AI connection", raw.get("Endpoint") or "",
                   raw.get("Model") or "", raw.get("ManagedCapability"), raw.get("RequestBudgetTokens"),
                   raw.get("ObservedContext"), list(raw.get("Checks") or []), {k: v for k, v in raw.items() if k not in known})

    def to_json(self) -> dict:
        def check(c: dict) -> dict:
            return {"Capability": c.get("Capability"), "State": c.get("State"), "Detail": c.get("Detail"),
                    "At": netjson.Verbatim(c["At"]) if c.get("At") else None, "Models": c.get("Models")}
        context = None
        if self.observed_context:
            context = dict(self.observed_context)
            if context.get("At"):
                context["At"] = netjson.Verbatim(context["At"])
        return {"Id": self.id, "Name": self.name, "Endpoint": self.endpoint, "Model": self.model,
                "ManagedCapability": self.managed_capability, "Secret": "", "RequestBudgetTokens": self.request_budget,
                "ObservedContext": context, "Checks": [check(c) for c in self.checks], **self.extra}


_lock = threading.Lock()


UNREADABLE = "AI settings could not be read. Existing file preserved. Repair ai-connections.json before saving."


class Unreadable(ValueError):
    """ai-connections.json exists but could not be read; it is kept as it is and nothing overwrites it."""


def load_error() -> str | None:
    """Why ai-connections.json could not be read, or None when it reads (or does not exist yet)."""
    try:
        _read()
        return None
    except Unreadable as error:
        return str(error)


def _read() -> list:
    try:
        raw = store.read_json(FILE, [])
    except (OSError, ValueError, UnicodeDecodeError) as error:
        raise Unreadable(f"{UNREADABLE} ({error})") from error
    if raw is None:
        return []
    if not isinstance(raw, list) or not all(isinstance(x, dict) for x in raw):
        raise Unreadable(f"{UNREADABLE} (It does not hold a list of connections.)")
    return raw


def load() -> list[Connection]:
    """Saved connections; an unreadable file reads as none, and save_all then refuses to replace it."""
    try:
        raw = _read()
    except Unreadable:
        return []
    return [Connection.from_json(x) for x in raw]


def save_all(items: list[Connection]) -> None:
    with _lock:
        _read()
        store.write_json(FILE, [c.to_json() for c in items])


def upsert(connection: Connection) -> None:
    """Others first, then the changed or added one, as Windows writes it."""
    items = [c for c in load() if c.id != connection.id]
    save_all(items + [connection])


def remove(connection_id: str) -> None:
    save_all([c for c in load() if c.id != connection_id])
    keys.forget(connection_id)


def new_id() -> str:
    return str(uuid.uuid4())


# ---- API keys: the desktop keyring when available, otherwise this session only ----
class _Keys:
    def __init__(self) -> None:
        self.session: dict[str, str] = {}
        self._secret = None
        try:
            import gi
            gi.require_version("Secret", "1")
            from gi.repository import Secret
            self._secret = Secret
            self._schema = Secret.Schema.new("site.ai-gym.connection", Secret.SchemaFlags.NONE, {"id": Secret.SchemaAttributeType.STRING})
        except (ImportError, ValueError):
            self._secret = None

    @property
    def can_remember(self) -> bool:
        return self._secret is not None

    def get(self, connection_id: str) -> str:
        if connection_id in self.session:
            return self.session[connection_id]
        if self._secret:
            try:
                return self._secret.password_lookup_sync(self._schema, {"id": connection_id}, None) or ""
            except Exception:  # noqa: BLE001 - a locked or missing keyring means no remembered key
                return ""
        return ""

    def set(self, connection_id: str, key: str, remember: bool) -> None:
        self.session[connection_id] = key
        if self._secret:
            try:
                if remember and key:
                    self._secret.password_store_sync(self._schema, {"id": connection_id}, self._secret.COLLECTION_DEFAULT, "AI Gym connection key", key, None)
                else:
                    self._secret.password_clear_sync(self._schema, {"id": connection_id}, None)
            except Exception:  # noqa: BLE001
                pass

    def remembered(self, connection_id: str) -> bool:
        """Whether the keyring holds a key for this connection (Windows: a saved Secret)."""
        if not self._secret:
            return False
        try:
            return bool(self._secret.password_lookup_sync(self._schema, {"id": connection_id}, None))
        except Exception:  # noqa: BLE001
            return False

    def forget(self, connection_id: str) -> None:
        self.set(connection_id, "", False)
        self.session.pop(connection_id, None)


keys = _Keys()


# ---- HTTP: loopback only, no proxy, no redirects ----
class HttpError(Exception):
    def __init__(self, status: int, body: str = "") -> None:
        super().__init__(f"HTTP {status}")
        self.status, self.body = status, body


def _connection(endpoint: str, timeout: float) -> tuple[http.client.HTTPConnection, str]:
    parts = urlsplit(validate_endpoint(endpoint))
    cls = http.client.HTTPSConnection if parts.scheme == "https" else http.client.HTTPConnection
    return cls(parts.hostname, parts.port, timeout=timeout), parts.netloc


def request(endpoint: str, method: str, path: str, key: str = "", body: Any = None, timeout: float = 60, limit: int = 32 << 20) -> Any:
    conn, host = _connection(endpoint, timeout)
    headers = {"Host": host, "Accept": "application/json"}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    if key:
        headers["Authorization"] = "Bearer " + key
    try:
        conn.request(method, "/" + path.lstrip("/"), body=data, headers=headers)
        response = conn.getresponse()
        raw = response.read(limit + 1)
        if len(raw) > limit:
            raise ValueError("The response is larger than expected.")
        if not 200 <= response.status < 300:
            raise HttpError(response.status, raw[:2000].decode("utf-8", "replace"))
        return json.loads(raw.decode("utf-8")) if raw else None
    finally:
        conn.close()


MODEL_REQUIRED = "Choose or enter the exact model ID before testing inference."


def _failure(error: Exception) -> tuple[str, str]:
    """LocalAiClient.Check's failure states, in Windows' words."""
    if isinstance(error, HttpError):
        if error.status in (404, 405, 501):
            return "Unavailable", (f"HTTP {error.status}: this endpoint does not expose this capability in its current configuration. "
                                   "Other capabilities can still work. Check the server route and configuration.")
        if error.status in (401, 403):
            return "Failed", f"HTTP {error.status}: check this connection's API key and server access settings."
        return "Failed", f"HTTP {error.status}: the server could not complete this check. Retry or inspect its local logs."
    if isinstance(error, TimeoutError) or "timed out" in str(error).lower():
        return "Timed out", "No completed response within 60 seconds; model load time may contribute."
    if isinstance(error, (ConnectionError, OSError)):
        return "Unreachable", "Could not complete a connection to the local endpoint. Check its address, TLS and server state."
    if isinstance(error, _ModelRequired):
        return "Invalid response", MODEL_REQUIRED
    return "Invalid response", "The response did not match the expected capability format, or exceeded the response limit."


class _ModelRequired(ValueError):
    pass


def _empty_detail(finish: Any, data: dict) -> str:
    detail = {"stop": "The model stopped before returning any visible assistant text.",
              "length": "The model used its answer budget without returning visible assistant text.",
              "content_filter": "The server filtered the answer and returned no visible assistant text."}.get(finish, "The model returned no visible assistant text.")
    usage = data.get("usage") if isinstance(data, dict) else None
    tokens = usage.get("completion_tokens") if isinstance(usage, dict) else None
    if isinstance(tokens, int) and not isinstance(tokens, bool) and tokens >= 0:
        detail += f" The server reported {tokens:,} generated {'token' if tokens == 1 else 'tokens'}."
    return detail


def check(connection: Connection, capability: int, key: str = "") -> dict:
    """LocalAiClient.Check for Models or Chat; returns the check record that replaces the older one."""
    record: dict[str, Any] = {"Capability": capability, "State": "Passed", "Detail": "", "At": str(now_text()), "Models": None}
    deadline = time.monotonic() + 60
    try:
        if capability == MODELS:
            data = request(connection.endpoint, "GET", "v1/models", key, timeout=60, limit=1 << 20)
            ids = [x.get("id") for x in (data or {}).get("data", [])]
            if any(not isinstance(i, str) or not i.strip() for i in ids):
                raise ValueError("The server listed a model without an id.")
            ids = list(dict.fromkeys(ids))
            record["Models"] = ids
            names = ", ".join(ids)
            record["Detail"] = "Model IDs: " + names[:2000] if ids else "Server returned no model IDs; inference remains untested."
        elif capability == CHAT:
            if not connection.model.strip():
                raise _ModelRequired(MODEL_REQUIRED)
            for budget in (32, 128):
                body = {"model": connection.model, "messages": [{"role": "user", "content": "Reply with OK."}], "max_tokens": budget,
                        "stream": False, "temperature": 0, "chat_template_kwargs": {"enable_thinking": False}, "reasoning_effort": "none"}
                data = request(connection.endpoint, "POST", "v1/chat/completions", key, body, timeout=max(1, deadline - time.monotonic()))
                choice = (data.get("choices") or [{}])[0]
                answer = (choice.get("message") or {}).get("content") or ""
                finish = choice.get("finish_reason")
                if answer.strip():
                    record["State"], record["Detail"] = "Passed", "Completed a bounded synthetic chat request. No user content was included."
                    break
                record["State"], record["Detail"] = "Empty response", _empty_detail(finish, data)
                if finish != "length":
                    break
        else:
            raise ValueError("Only Models and Chat checks are available.")
    except Exception as error:  # noqa: BLE001 - every failure becomes a recorded check state
        record["State"], record["Detail"] = _failure(error)
    return record


def record_check(connection: Connection, result: dict) -> Connection:
    connection.checks = [c for c in connection.checks if c.get("Capability") != result["Capability"]] + [result]
    if result["Capability"] == CHAT and result["State"] == "Passed":
        connection.observed_context = observe_context(connection, keys.get(connection.id))
    return connection


# ---- The connection editor's rules (MainWindow.AiConnections.cs) ----
PURPOSES = {MODELS: "Discover model IDs; this does not test inference", CHAT: "Model comparisons and Agent lab experiments"}


def when(text: str | None) -> float | None:
    """Seconds since the epoch for a saved .NET round-trip timestamp."""
    if not text:
        return None
    try:
        value = datetime.fromisoformat(re.sub(r"\.(\d{6})\d+", r".\1", str(text)).replace("Z", "+00:00"))
        return (value if value.tzinfo else value.replace(tzinfo=timezone.utc)).timestamp()
    except ValueError:
        return None


def stamp(text: str | None) -> str:
    """A saved time as the editor shows it (Windows: the short date and time, "g")."""
    seconds = when(text)
    return time.strftime("%d %b %Y %H:%M", time.localtime(seconds)) if seconds is not None else "—"


def reported_models(connection: Connection | None) -> list[str]:
    """The picker "Models reported by this endpoint": the last passing Models check's IDs."""
    last = connection.last_check(MODELS) if connection else None
    return list(last.get("Models") or []) if last and last.get("State") == "Passed" else []


def budget_choices(connection: Connection | None) -> list[int]:
    """The Request budget choices: 0 is "Auto · server limits"; token budgets need a context the server counts exactly."""
    from . import memory
    observed = (connection.observed_context or {}) if connection else {}
    limit = observed.get("Tokens") if observed.get("ExactCounting") else None
    existing = connection.request_budget if connection else None
    values = memory.context_choices(limit if isinstance(limit, int) else None, existing)
    if isinstance(existing, int) and existing not in values:
        values.append(existing)
    return values


def budget_label(tokens: int) -> str:
    return "Auto · server limits" if tokens == 0 else f"{tokens:,} tokens"


def reported_context(connection: Connection | None) -> str:
    observed = connection.observed_context if connection else None
    if observed and observed.get("Tokens"):
        return f"Reported server context · {observed['Tokens']:,} tokens · {stamp(observed.get('At'))}"
    return "Reported server context · Unknown"


def check_report(connection: Connection | None, readable: bool = True) -> str:
    """The Check details text: what the connection is ready for, then each capability's dated observation."""
    if not readable:
        return "AI settings could not be read. Existing file preserved. Repair ai-connections.json before saving."
    ready = [CAPABILITY_NAMES[c["Capability"]] for c in (connection.checks if connection else [])
             if c.get("State") == "Passed" and c.get("Capability") not in (MODELS, None) and c.get("Capability") in CAPABILITY_NAMES]
    parts = []
    for capability in (MODELS, CHAT):
        last = connection.last_check(capability) if connection else None
        state = last.get("State") if last else None
        shown = {"Passed": "Available", "Unavailable": "Not available on this endpoint", None: "Not checked"}.get(state, f"Needs attention: {state}")
        parts.append(f"{CAPABILITY_NAMES[capability]}: {shown}\n{PURPOSES[capability]}"
                     + (f"\nChecked {stamp(last.get('At'))}\n{last.get('Detail') or ''}" if last else ""))
    return (("Ready for: " + ", ".join(ready)) if ready else "No inference capability verified yet. Save, then check the capability you need.") \
        + "\nEach check is a separate dated observation of the saved settings.\n\n" + "\n\n".join(parts)


def edited(old: Connection | None, name: str, endpoint: str, model: str, key: str, old_key: str, budget: int | None) -> Connection:
    """Save: a new or changed connection. Checks survive only for the same endpoint and key (Chat also needs the same model);
    the request budget and the reported context only when endpoint, model and key are all unchanged."""
    address = validate_endpoint(endpoint)
    if not name.strip():
        raise ValueError("Enter a connection name.")
    model = model.strip()
    c = Connection(old.id if old else new_id(), name.strip(), address, model)
    if old is not None:
        same_target = old.endpoint == address and key == old_key
        same = same_target and old.model == model
        c.managed_capability = old.managed_capability if old.endpoint == address and old.model == model else None
        c.request_budget = budget if same else None
        c.observed_context = old.observed_context if same else None
        c.checks = [x for x in old.checks if x.get("Capability") == MODELS or old.model == model] if same_target else []
        c.extra = dict(old.extra)
    return c


def library_entries(saved: list[Connection]) -> list[Connection]:
    """The saved connections the Library lists beside local weights: language-model ones (unmanaged or managed chat)."""
    return [c for c in saved if c.managed_capability in (None, CHAT)]


# ---- Server detection and output fitting (ChatServer / MeasureChat / FitOutput) ----
@dataclass
class ServerInfo:
    context: int | None
    exact: bool
    llama: bool
    managed: bool
    decoder: int | None = None


def chat_server(connection: Connection, key: str) -> ServerInfo | None:
    try:
        models = request(connection.endpoint, "GET", "v1/models", key, timeout=15)
    except HttpError as error:
        if error.status in (404, 405, 501):
            return None
        raise
    entry = next((m for m in (models or {}).get("data", []) if m.get("id") == connection.model), None)
    if entry is None:
        raise ValueError("The server no longer lists the saved model ID.")
    meta = entry.get("meta") or {}
    try:
        props = request(connection.endpoint, "GET", "props", key, timeout=15)
    except HttpError as error:
        if error.status not in (404, 405, 501):
            raise
        managed = entry.get("owned_by") == "ai-gym-transformers" and meta.get("chat_token_count") == "v1"
        return ServerInfo(meta.get("n_ctx"), managed, False, managed, meta.get("n_ctx_output"))
    llama = "build_info" in props and "chat_template" in props
    context = ((props.get("default_generation_settings") or {}).get("n_ctx")) or meta.get("n_ctx")
    return ServerInfo(context, llama, llama, False)


def measure(connection: Connection, key: str, info: ServerInfo, messages: list[dict]) -> int:
    if info.managed:
        result = request(connection.endpoint, "POST", "v1/chat/token-count", key, {"model": connection.model, "messages": messages}, timeout=30)
        return int(result["prompt_tokens"])
    body = {"model": connection.model, "messages": messages, "stream": True, "max_tokens": 1,
            "stream_options": {"include_usage": True}, "reasoning_format": "auto"}
    prompt = request(connection.endpoint, "POST", "apply-template", key, body, timeout=30)["prompt"]
    tokens = request(connection.endpoint, "POST", "tokenize", key, {"content": prompt, "add_special": False, "parse_special": True}, timeout=30)
    return len(tokens["tokens"])


def fit_output(connection: Connection, key: str, messages: list[dict], wanted: int) -> int:
    budget = connection.request_budget if (connection.request_budget or 0) >= 64 else None
    try:
        info = chat_server(connection, key)
        if info is None or not info.exact or not info.context:
            if budget:
                raise ValueError("This server cannot count tokens, so the request budget cannot be applied.")
            return wanted
        prompt = measure(connection, key, info, messages)
    except (HttpError, OSError, ValueError, KeyError, TypeError) as error:
        if budget:
            raise ValueError(f"The request budget could not be applied: {error}") from error
        return wanted
    if budget:
        wanted = min(wanted, budget - prompt)
        if wanted <= 0:
            raise ValueError("The prompt alone fills this connection's request budget.")
    available = info.decoder if info.decoder is not None else max(0, info.context - prompt)
    if available == 0 or prompt > info.context:
        raise ValueError(f"The prompt ({prompt:,} tokens) leaves no room in the {info.context:,}-token context.")
    return min(wanted, available)


def observe_context(connection: Connection, key: str) -> dict | None:
    try:
        info = chat_server(connection, key)
    except Exception:  # noqa: BLE001
        return None
    if info is None or not info.context:
        return None
    return {"Tokens": info.context, "ExactCounting": info.exact, "At": str(now_text())}


# ---- Streaming chat (StreamChat / ReadChatStream) ----
class ChatError(Exception):
    pass


@dataclass
class ChatResult:
    finish_reason: str
    observed_model: str | None


def stream_chat(connection: Connection, key: str, messages: list[dict], max_tokens: int | None,
                on_text: Callable[[str], None], cancelled: threading.Event | None = None, timeout: float = 900) -> ChatResult:
    if not 1 <= len(messages) <= 400:
        raise ChatError("Send between 1 and 400 messages.")
    if any(m.get("role") not in ("system", "user", "assistant") or not str(m.get("content", "")).strip() for m in messages):
        raise ChatError("Every message needs a role and some text.")
    if sum(len(m["content"]) for m in messages) > 4 * 1024 * 1024:
        raise ChatError("The conversation is too long to send.")
    body: dict[str, Any] = {"model": connection.model, "messages": [{"role": m["role"], "content": m["content"]} for m in messages], "stream": True}
    if max_tokens is not None:
        body["max_tokens"] = max_tokens
    conn, host = _connection(connection.endpoint, min(timeout, 120))
    headers = {"Host": host, "Content-Type": "application/json", "Accept": "text/event-stream"}
    if key:
        headers["Authorization"] = "Bearer " + key
    deadline = time.monotonic() + timeout
    try:
        conn.request("POST", "/v1/chat/completions", body=json.dumps(body).encode(), headers=headers)
        response = conn.getresponse()
        if not 200 <= response.status < 300:
            detail = response.read(2000).decode("utf-8", "replace")
            if response.status in (400, 422):
                raise ChatError(f"The server refused the request ({response.status}). Reduce the output limit or the prompt. {detail[:300]}")
            raise ChatError(f"The server returned {response.status}. {detail[:300]}")
        media = (response.getheader("Content-Type") or "").split(";")[0].strip().lower()
        if media != "text/event-stream":
            raise ChatError("The server did not stream its answer.")
        finish: str | None = None
        observed: str | None = None
        output = reasoning = 0
        data_lines: list[str] = []
        buffer = b""
        while True:
            if cancelled is not None and cancelled.is_set():
                raise ChatError("Cancelled.")
            if time.monotonic() > deadline:
                raise ChatError("The answer did not finish within 15 minutes.")
            chunk = response.read1(65536) if hasattr(response, "read1") else response.read(4096)
            if not chunk:
                raise ChatError("The server closed the stream before it finished.")
            buffer += chunk
            while b"\n" in buffer:
                raw, buffer = buffer.split(b"\n", 1)
                line = raw.decode("utf-8").rstrip("\r")
                if line.startswith("data:"):
                    data_lines.append(line[6:] if line.startswith("data: ") else line[5:])
                    if sum(map(len, data_lines)) > 256 * 1024:
                        raise ChatError("A streamed event was too large.")
                    continue
                if line or not data_lines:
                    continue
                payload, data_lines = "\n".join(data_lines), []
                if payload == "[DONE]":
                    if finish is None:
                        raise ChatError("The stream ended without a finish reason.")
                    if finish == "stop" and output == 0:
                        raise ChatError("The model stopped after thinking without an answer." if reasoning else "The model returned an empty response.")
                    return ChatResult(finish, observed)
                event = json.loads(payload)
                if "error" in event:
                    raise ChatError(f"The server reported an error: {str(event['error'])[:500]}")
                model = event.get("model")
                if isinstance(model, str):
                    if observed is None:
                        observed = model
                    elif model != observed:
                        raise ChatError("The responding model changed during the answer.")
                choices = event.get("choices") or []
                if not choices:
                    continue
                if finish is not None:
                    raise ChatError("The server kept streaming after it finished.")
                if len(choices) != 1 or choices[0].get("index", 0) != 0:
                    raise ChatError("Expected exactly one answer.")
                delta = choices[0].get("delta") or {}
                for name in ("reasoning_content", "reasoning"):
                    if isinstance(delta.get(name), str):
                        reasoning += len(delta[name])
                if delta.get("tool_calls"):
                    raise ChatError("The model asked to call a tool, which AI Gym does not offer here.")
                text = delta.get("content")
                if text:
                    output += len(text)
                    if output + reasoning > 4 * 1024 * 1024:
                        raise ChatError("The answer was too long.")
                    on_text(text)
                reason = choices[0].get("finish_reason")
                if reason is not None:
                    if reason not in ("stop", "length"):
                        raise ChatError(f"The answer ended with '{reason}'.")
                    finish = reason
    finally:
        conn.close()
