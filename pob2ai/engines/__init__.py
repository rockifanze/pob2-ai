"""Calculation engines behind the MCP tools.

The MCP server and the skill only talk to `Engine`. Today the one
implementation is PobEngine (Path of Building's own Lua engine in LuaJIT
workers). Another engine, e.g. a licensed or open-source native one, plugs in
by implementing the same interface and registering in ENGINES.
"""
from __future__ import annotations

import os

from .base import Engine, EngineError

ENGINES = {"pob": "pob2ai.engines.pob:PobEngine"}


def create_engine(name: str | None = None, **options) -> Engine:
    name = name or os.environ.get("POB2AI_ENGINE", "pob")
    if name not in ENGINES:
        raise EngineError(f"unknown engine {name!r}; available: {', '.join(ENGINES)}")
    module, cls = ENGINES[name].split(":")
    return getattr(__import__(module, fromlist=[cls]), cls)(**options)


__all__ = ["Engine", "EngineError", "create_engine", "ENGINES"]
