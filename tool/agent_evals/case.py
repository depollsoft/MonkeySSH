"""What a case is. Each file in cases/ defines one `CASE`."""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass

from box import Box
from session import Session


@dataclass(frozen=True)
class Check:
    """One thing a good run does. A run passes when every `must` check does; the rest only move the score."""

    name: str
    ok: bool
    must: bool = True
    weight: int = 1
    note: str = ''


@dataclass(frozen=True)
class Case:
    id: str
    split: str  # 'tune' or 'holdout'
    seen: str  # How often the failure turned up in real sessions.
    prompt: str
    grade: Callable[[Box, Session], list[Check]]
    setup: Callable[[Box], None] = lambda box: None
    timeout: int = 1200
    budget: float = 6.0
    needs_skill: str = ''  # A user-level skill the prompt calls; the case is left out unless --user-skill names it.
    cwd: str = ''  # Where the session starts, relative to the box. Default: the main checkout.
