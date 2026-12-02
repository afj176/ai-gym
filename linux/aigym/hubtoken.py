"""The Hugging Face read token: kept in the desktop keyring (Secret Service) beside connection keys, under its own id.

Used only for Hugging Face (model and dataset downloads, gated repositories), never sent to inference connections.
Mirrors the Windows "Hugging Face access" dialog: public repositories need no token.
"""
from __future__ import annotations

import re

from aigym import connections

KEY_ID = "huggingface-read-token"
PATTERN = re.compile(r"^hf_[A-Za-z0-9]+$")


def load() -> str:
    """The saved token, or "" when there is none."""
    return connections.keys.get(KEY_ID)


def save(token: str) -> None:
    """Saves a token beginning with hf_; raises ValueError otherwise. Kept for this session when no keyring is available."""
    token = token.strip()
    if not PATTERN.match(token):
        raise ValueError("Enter a Hugging Face token beginning with hf_.")
    connections.keys.set(KEY_ID, token, True)


def clear() -> None:
    connections.keys.forget(KEY_ID)


def can_remember() -> bool:
    return connections.keys.can_remember
