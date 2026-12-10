"""MCP server exposing PoB's engine to an AI client.

Run:  uv run pob2ai-mcp        (stdio transport)

Environment:
  POB2AI_WORKERS  number of LuaJIT workers (default 1). With more than one,
                  every build-changing call goes to all workers so they hold
                  the same build, and suggest_nodes splits its work across them.
"""
from __future__ import annotations

import os
import threading
from pathlib import Path
from typing import Any

from mcp.server.mcpserver import MCPServer

from .engine import Worker, WorkerPool

mcp = MCPServer("pob2-ai")
_lock = threading.Lock()
_pool: WorkerPool | None = None


def pool() -> WorkerPool:
    global _pool
    with _lock:
        if _pool is None:
            _pool = WorkerPool(max(1, int(os.environ.get("POB2AI_WORKERS", "1"))))
        return _pool


def _mutate(method: str, **params: Any) -> Any:
    return pool().broadcast(method, **params)[0]


def _read(method: str, **params: Any) -> Any:
    return pool().primary().call(method, **params)


@mcp.tool()
def load_build(xml: str | None = None, code: str | None = None, path: str | None = None) -> dict:
    """Load a Path of Building build from XML text, a PoB share code, or a local .xml file path.
    Returns class, level, points used, skills, items and key stats."""
    return _mutate("load_build", xml=xml, code=code, path=path)


PLANNER_DIR = Path(os.environ.get(
    "POB2AI_PLANNER_DIR", Path.home() / "Documents" / "My Games" / "Path of Exile 2" / "BuildPlanner"))


@mcp.tool()
def list_planner_builds() -> list:
    """List .build files saved by the in-game Build Planner (newest first)."""
    if not PLANNER_DIR.exists():
        return []
    files = sorted(PLANNER_DIR.glob("*.build"), key=lambda f: f.stat().st_mtime, reverse=True)
    return [{"name": f.stem, "path": str(f), "modified": f.stat().st_mtime} for f in files]


@mcp.tool()
def load_planner_build(path: str, main_skill: str | None = None, level: int | None = None,
                       keep_duplicate_skills: bool = False) -> dict:
    """Load an in-game Build Planner .build file (passive tree, skills, items) into PoB.
    main_skill: name of the skill to treat as main; omitted, the skill with the highest
    PoB-calculated DPS is chosen. The `import` field reports anything that could not be mapped."""
    return _mutate("load_buildplanner", path=path, main_skill=main_skill, level=level,
                   keep_duplicate_skills=keep_duplicate_skills)


@mcp.tool()
def new_build(character_class: str, ascendancy: str | None = None, level: int = 90) -> dict:
    """Start an empty build. character_class: Warrior, Monk, Huntress, Witch, Druid,
    Mercenary, Sorceress or Ranger."""
    return _mutate("new_build", **{"class": character_class, "ascendancy": ascendancy, "level": level})


@mcp.tool()
def build_summary() -> dict:
    """Current build: class, ascendancy, level, points used, skill groups, items, key stats."""
    return _read("summary")


@mcp.tool()
def get_stats(keys: list[str] | None = None) -> dict:
    """PoB calculated output for the given keys (e.g. FullDPS, CombinedDPS, Life, TotalEHP,
    FireResist). Omit keys for a default set."""
    return _read("stats", keys=keys)


@mcp.tool()
def add_skill(text: str, main: bool = True) -> dict:
    """Add a skill group in PoB paste format, e.g. 'Fireball 20/0  1'. main=True makes it the
    main skill used for DPS numbers."""
    return _mutate("paste_skill", text=text, main=main)


@mcp.tool()
def equip_item(item_text: str) -> dict:
    """Equip an item given as in-game copied item text (Ctrl+C on an item)."""
    return _mutate("equip_item", raw=item_text)


@mcp.tool()
def compare_item(item_text: str, slot: str | None = None, keys: list[str] | None = None) -> dict:
    """Compare a candidate item (in-game copied text) against the equipped one, using PoB's
    engine. Returns, per slot it fits, every stat that changes with before/after/delta/pct.
    Pass slot (e.g. 'Ring 1', 'Body Armour') to test one slot only."""
    return _read("compare_item", raw=item_text, slot=slot, keys=keys)


@mcp.tool()
def suggest_nodes(stat: str = "CombinedDPS", max_depth: int = 6, top: int = 20,
                  sort: str = "perPoint", include_ascendancy: bool = False) -> dict:
    """Rank unallocated passive nodes by gain in `stat` computed by PoB (e.g. CombinedDPS,
    FullDPS, Life, TotalEHP, EnergyShield). Considers nodes within max_depth points of the
    current tree; gain includes the whole path. sort: perPoint, pathGain or gain."""
    params = dict(stat=stat, max_depth=max_depth, top=top, sort=sort,
                  include_ascendancy=include_ascendancy)
    p = pool()
    if len(p.workers) > 1:
        return p.node_power(**params)
    return p.primary().call("node_power", **params)


@mcp.tool()
def search_nodes(query: str, node_type: str | None = None, limit: int = 30) -> list:
    """Find passive nodes whose name or stat text contains `query`.
    node_type: Normal, Notable, Keystone, Socket (optional)."""
    return _read("search_nodes", query=query, type=node_type, limit=limit)


@mcp.tool()
def allocate_nodes(node_ids: list[int], deallocate: bool = False) -> dict:
    """Allocate (with automatic shortest path) or deallocate passive nodes by id."""
    return _mutate("alloc_nodes", ids=node_ids, dealloc=deallocate)


@mcp.tool()
def export_build(format: str = "code") -> dict:
    """Export the current build as a PoB share code (format='code') or XML (format='xml')."""
    return _read("get_build", format=format)


def main() -> None:
    mcp.run()


if __name__ == "__main__":
    main()
