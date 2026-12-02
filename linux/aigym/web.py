"""HTTPS GETs for the dataset sources (Hugging Face, Kaggle): no automatic redirects, every hop checked by the caller.

A transport is a function (url, headers, timeout) -> Reply. The default one uses http.client over TLS; checks pass a
fake one with canned answers, so nothing here needs the network to be tested.
"""
from __future__ import annotations

import http.client
import socket
import ssl
import threading
from dataclasses import dataclass, field
from typing import Callable
from urllib.parse import urljoin, urlsplit

from . import capacity

USER_AGENT = "AiGym/1.2"
MAX_REDIRECTS = 6
MAX_JSON_BYTES = 32 * 1024 * 1024


class Cancelled(Exception):
    """The person stopped the work."""


class HttpStatus(OSError):
    """A non-success answer, with its status code. The message is shown to the user as is."""

    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status


@dataclass
class Reply:
    status: int
    location: str | None
    length: int | None
    read: Callable[[int], bytes]
    close: Callable[[], None]
    headers: dict = field(default_factory=dict)   # lower-case names, such as content-range and link
    # Sets how long a read may wait for data once the headers are in (a download's stall limit); None when the
    # transport has no socket, as in checks.
    stall: Callable[[float], None] | None = None

    def stall_after(self, seconds: float) -> None:
        if self.stall is not None:
            self.stall(seconds)


Transport = Callable[[str, dict, float], Reply]
Cancel = Callable[[], bool] | threading.Event | None


def cancelled(cancel: Cancel) -> bool:
    if cancel is None:
        return False
    if isinstance(cancel, threading.Event):
        return cancel.is_set()
    return bool(cancel())


def stop_if(cancel: Cancel) -> None:
    if cancelled(cancel):
        raise Cancelled()


def https(url: str, headers: dict, timeout: float) -> Reply:
    """One GET over TLS with certificate checks. Redirects are returned, not followed."""
    parts = urlsplit(url)
    connection = http.client.HTTPSConnection(parts.hostname, parts.port or 443, timeout=timeout,
                                             context=ssl.create_default_context())
    target = (parts.path or "/") + ("?" + parts.query if parts.query else "")
    try:
        connection.request("GET", target, headers={"User-Agent": USER_AGENT, "Accept-Encoding": "identity", **headers})
        response = connection.getresponse()
    except BaseException:
        connection.close()
        raise
    length = response.getheader("Content-Length")

    def stall(seconds: float) -> None:
        if connection.sock is not None:
            connection.sock.settimeout(seconds)
    return Reply(response.status, response.getheader("Location"), int(length) if length and length.isdigit() else None,
                 response.read, connection.close, {name.lower(): value for name, value in response.getheaders()}, stall)


def normal(url: str, allowed: Callable[[str], bool], refusal: str) -> str:
    """The URL with a default port dropped, or OSError when it is not HTTPS to an allowed host."""
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError as error:
        raise OSError(refusal) from error
    host = (parts.hostname or "").lower()
    if parts.scheme != "https" or port not in (None, 443) or "@" in parts.netloc or not host or not allowed(host):
        raise OSError(refusal)
    return f"https://{host}{parts.path or '/'}" + (f"?{parts.query}" if parts.query else "")


def send(transport: Transport, url: str, allowed: Callable[[str], bool], headers_for: Callable[[str], dict],
         failure: Callable[[int, str], str], refusal: str, timeout: float = 45) -> tuple[Reply, str]:
    """Follows at most MAX_REDIRECTS - 1 redirects, checking every host. Returns the answer and where it came from."""
    for _ in range(MAX_REDIRECTS):
        url = normal(url, allowed, refusal)
        reply = transport(url, headers_for(urlsplit(url).hostname or ""), timeout)
        if 300 <= reply.status < 400 and reply.location:
            reply.close()
            url = urljoin(url, reply.location)
            continue
        if not 200 <= reply.status < 300:
            reply.close()
            raise HttpStatus(reply.status, failure(reply.status, urlsplit(url).hostname or ""))
        return reply, url
    raise OSError("Too many download redirects.")


def body(reply: Reply, limit: int, too_large: str) -> bytes:
    chunks, size = [], 0
    try:
        while True:
            chunk = reply.read(65536)
            if not chunk:
                break
            size += len(chunk)
            if size > limit:
                raise OSError(too_large)
            chunks.append(chunk)
    finally:
        reply.close()
    return b"".join(chunks)


def size_text(size: int) -> str:
    """HubDatasetClient.Size: 1.2 GB, 3.4 MB, 56 KB or 789 bytes."""
    if size >= 1 << 30:
        return f"{size / (1 << 30):.1f} GB"
    if size >= 1 << 20:
        return f"{size / 1048576:.1f} MB"
    if size >= 1024:
        return f"{size / 1024:.0f} KB"
    return f"{size:,} bytes"


def problem(error: BaseException, site: str) -> str:
    """What to tell the person about a failed request: the client's own messages as they are, network trouble in words."""
    if isinstance(error, Cancelled):
        return "Stopped."
    if isinstance(error, (socket.gaierror, ssl.SSLError, TimeoutError, ConnectionError, http.client.HTTPException)):
        return f"Could not reach {site}. Check the internet connection and try again."
    if isinstance(error, MemoryError):
        return capacity.explain(error)
    return str(error) or f"{site} could not be read."
