"""MCP server exposing a build-calculation engine to an AI client.

Run:  uv run pob2ai-mcp        (stdio transport)

Environment:
  POB2AI_ENGINE   calculation engine (default "pob": Path of Building's own code)
  POB2AI_WORKERS  number of LuaJIT workers for the pob engine (default 1). With
                  more than one, build-changing calls go to every worker and
                  suggest_nodes splits its work across them.

Every number these tools return comes from the engine. Tools marked
"what-if" never change the build; use snapshot/restore around changes.
"""
from __future__ import annotations

import os
import threading
from pathlib import Path

from mcp.server.mcpserver import MCPServer

from . import planner
from .engines import Engine, create_engine

mcp = MCPServer("pob2-ai")
_lock = threading.Lock()
_engine: Engine | None = None


def engine() -> Engine:
    global _engine
    with _lock:
        if _engine is None:
            _engine = create_engine()
        return _engine


# --- loading ------------------------------------------------------------------

@mcp.tool()
def load_build(xml: str | None = None, code: str | None = None, path: str | None = None) -> dict:
    """Load a Path of Building build from XML text, a PoB share code, or a local .xml file path.
    Returns class, level, points used, skills, items and key stats."""
    return engine().load_build(xml=xml, code=code, path=path)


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
    """Load an in-game Build Planner .build file (passive tree, skills, items).
    main_skill: name of the skill to treat as main; omitted, the skill with the highest
    calculated DPS is chosen. The `import` field reports anything that could not be mapped;
    .build files carry no jewels' radius data, config or attribute choices."""
    return engine().load_planner_build(path=path, main_skill=main_skill, level=level,
                                       keep_duplicate_skills=keep_duplicate_skills)


@mcp.tool()
def new_build(character_class: str, ascendancy: str | None = None, level: int = 90) -> dict:
    """Start an empty build. character_class: Warrior, Monk, Huntress, Witch, Druid,
    Mercenary, Sorceress or Ranger."""
    return engine().new_build(character_class=character_class, ascendancy=ascendancy, level=level)


# --- reading ------------------------------------------------------------------

@mcp.tool()
def build_summary() -> dict:
    """Current build: class, ascendancy, level, points used, skill groups, items, key stats."""
    return engine().summary()


@mcp.tool()
def get_stats(keys: list[str] | None = None) -> dict:
    """Calculated output for the given keys (e.g. FullDPS, CombinedDPS, Life, TotalEHP,
    FireResist). Omit keys for a default set."""
    return engine().stats(keys=keys)


@mcp.tool()
def explain_stat(stat: str = "TotalDPS", skill_index: int | None = None, max_rows: int = 12) -> dict:
    """Why a stat has its value: the Calcs-tab breakdown for it, i.e. the formula steps and
    the modifiers behind each step with their source (passive node, item, skill, config).
    CombinedDPS/FullDPS return their components; explain TotalDPS for the hit itself.
    Other useful stats: AverageHit, Speed, CritChance, Life, EnergyShield, Armour, Evasion,
    FireResist, TotalEHP. skill_index: socket group (default: main skill). What-if: read-only."""
    return engine().explain_stat(stat=stat, skill_index=skill_index, max_rows=max_rows)


@mcp.tool()
def audit_config(keys: list[str] | None = None) -> dict:
    """Every configuration option that currently changes the calculation (conditions like
    'enemy is a boss', charges, rage, buffs, quest rewards), whether the user set it or it is
    on by default, with what each stat would change by if the option were reset. Use this to
    find which assumptions a build's numbers rest on. Read-only."""
    return engine().audit_config(keys=keys)


# --- sandbox ------------------------------------------------------------------

@mcp.tool()
def snapshot(name: str) -> list:
    """Save the whole current build under `name` (overwrites). Take one before trying changes
    so they can be compared with diff_builds and undone with restore."""
    return engine().snapshot(name=name)


@mcp.tool()
def restore(name: str) -> dict:
    """Replace the current build with snapshot `name`."""
    return engine().restore(name=name)


@mcp.tool()
def list_snapshots() -> list:
    """Snapshots saved in this session."""
    return engine().list_snapshots()


@mcp.tool()
def diff_builds(a: str, b: str = "current", keys: list[str] | str | None = None) -> dict:
    """Compare two snapshots ('current' = the live build): changed stats with before/after/
    delta/pct, passive nodes added/removed, items changed per slot, skill groups added/removed,
    config changes, main skill and level. keys: stat keys to compare, or "all"."""
    return engine().diff_builds(a=a, b=b, keys=keys)


# --- changing the build ---------------------------------------------------------

@mcp.tool()
def add_skill(text: str, main: bool = True) -> dict:
    """Add a skill group in PoB paste format, e.g. 'Fireball 20/0  1'. main=True makes it the
    main skill used for DPS numbers."""
    return engine().add_skill(text=text, main=main)


@mcp.tool()
def equip_item(item_text: str) -> dict:
    """Equip an item given as in-game copied item text (Ctrl+C on an item)."""
    return engine().equip_item(item_text=item_text)


@mcp.tool()
def allocate_nodes(node_ids: list[int], deallocate: bool = False) -> dict:
    """Allocate (with automatic shortest path) or deallocate passive nodes by id."""
    return engine().allocate_nodes(node_ids=node_ids, deallocate=deallocate)


# --- what-if --------------------------------------------------------------------

@mcp.tool()
def compare_item(item_text: str, slot: str | None = None, keys: list[str] | None = None) -> dict:
    """Compare a candidate item (in-game copied text) against the equipped one. Returns, per
    slot it fits, every stat that changes with before/after/delta/pct. Pass slot (e.g.
    'Ring 1', 'Body Armour') to test one slot only. Read-only."""
    return engine().compare_item(item_text=item_text, slot=slot, keys=keys)


@mcp.tool()
def suggest_nodes(stat: str = "CombinedDPS", max_depth: int = 6, top: int = 20,
                  sort: str = "perPoint", include_ascendancy: bool = False,
                  mode: str = "fast") -> dict:
    """Rank unallocated passive nodes by gain in `stat` (e.g. CombinedDPS, FullDPS, Life,
    TotalEHP, EnergyShield). Considers nodes within max_depth points of the current tree;
    pathGain covers the whole path. sort: perPoint, pathGain or gain. mode "fast" reuses
    skills for nodes that cannot change them (verified identical to "exact"). Read-only."""
    return engine().node_power(stat=stat, max_depth=max_depth, top=top, sort=sort,
                               include_ascendancy=include_ascendancy, mode=mode)


@mcp.tool()
def plan_tree(points: int, objective: dict[str, float] | None = None,
              constraints: dict[str, float] | None = None, max_depth: int = 6,
              apply: bool = False, required: list[int] | None = None) -> dict:
    """Plan where to spend `points` passive points, step by step (greedy, every candidate
    computed by the engine). objective: weights on relative change, e.g.
    {"CombinedDPS": 1, "TotalEHP": 0.5} (default DPS only). constraints: minimum values,
    e.g. {"TotalEHP": 20000, "ColdResist": 75}; unmet ones are fixed first. Attribute
    requirements of gear and gems are always kept. required: node ids that must be taken
    (find them with search_nodes); they are allocated first, nearest first, with their
    paths, and the remaining points are planned around them. Returns each step (node, points, stat
    changes), the total change and `allocateInOrder`. apply=False (default) leaves the
    build unchanged; apply=True keeps the plan (snapshot first). Takes ~1-2 s per step."""
    return planner.plan_tree(engine(), points=points, objective=objective,
                             constraints=constraints, max_depth=max_depth, apply=apply,
                             required=required)


@mcp.tool()
def respec_candidates(objective: dict[str, float] | None = None,
                      constraints: dict[str, float] | None = None, top: int = 15) -> dict:
    """Allocated passive nodes ranked by how little removing them costs per point refunded
    (removing a node also removes nodes only reachable through it). Default objective
    {"CombinedDPS": 1, "TotalEHP": 1}. Rows that would break a constraint or an attribute
    requirement are flagged and sorted last. Utility the engine does not score (mana
    sustain, movement, ailment immunity...) shows as zero loss: check before removing.
    Read-only."""
    return planner.respec_candidates(engine(), objective=objective, constraints=constraints, top=top)


@mcp.tool()
def search_nodes(query: str, node_type: str | None = None, limit: int = 30) -> list:
    """Find passive nodes whose name or stat text contains `query`.
    node_type: Normal, Notable, Keystone, Socket (optional)."""
    return engine().search_nodes(query=query, node_type=node_type, limit=limit)


@mcp.tool()
def export_build(format: str = "code") -> dict:
    """Export the current build as a PoB share code (format='code') or XML (format='xml')."""
    return engine().export_build(format=format)


def main() -> None:
    mcp.run()


if __name__ == "__main__":
    main()
