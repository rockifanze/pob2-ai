"""Engine backed by Path of Building's Lua code (see engine/worker.lua).

Every call that changes the build (or the snapshots) is broadcast to all
workers so they stay identical; reads go to the first worker; node power is
split across all of them.
"""
from __future__ import annotations

import os
from typing import Any

from ..engine import WorkerPool
from .base import Engine


class PobEngine(Engine):
    name = "pob"

    def __init__(self, workers: int | None = None) -> None:
        size = workers or max(1, int(os.environ.get("POB2AI_WORKERS", "1")))
        self.pool = WorkerPool(size)

    def _mutate(self, method: str, **params: Any) -> Any:
        return self.pool.broadcast(method, **params)[0]

    def _read(self, method: str, **params: Any) -> Any:
        return self.pool.primary().call(method, **params)

    # build state
    def load_build(self, *, xml=None, code=None, path=None):
        return self._mutate("load_build", xml=xml, code=code, path=path)

    def load_planner_build(self, *, path, main_skill=None, level=None, keep_duplicate_skills=False):
        return self._mutate("load_buildplanner", path=path, main_skill=main_skill, level=level,
                            keep_duplicate_skills=keep_duplicate_skills)

    def new_build(self, *, character_class, ascendancy, level):
        return self._mutate("new_build", **{"class": character_class, "ascendancy": ascendancy, "level": level})

    def add_skill(self, *, text, main):
        return self._mutate("paste_skill", text=text, main=main)

    def equip_item(self, *, item_text):
        return self._mutate("equip_item", raw=item_text)

    def allocate_nodes(self, *, node_ids, deallocate, recalc=True):
        return self._mutate("alloc_nodes", ids=node_ids, dealloc=deallocate, recalc=recalc)

    def recalculate(self):
        return self._mutate("recalculate")

    # sandbox
    def snapshot(self, *, name):
        return self._mutate("snapshot", name=name)

    def restore(self, *, name):
        return self._mutate("restore", name=name)

    def list_snapshots(self):
        return self._read("list_snapshots")

    def diff_builds(self, *, a, b="current", keys=None):
        return self._read("diff_builds", a=a, b=b, keys=keys)

    # reads
    def summary(self):
        return self._read("summary")

    def stats(self, *, keys=None):
        return self._read("stats", keys=keys)

    def explain_stat(self, *, stat, skill_index=None, max_rows=12):
        return self._read("explain_stat", stat=stat, skill_index=skill_index, max_rows=max_rows)

    def audit_config(self, *, keys=None):
        return self._read("audit_config", keys=keys)

    def compare_item(self, *, item_text, slot=None, keys=None):
        return self._read("compare_item", raw=item_text, slot=slot, keys=keys)

    def node_power(self, **params):
        if len(self.pool.workers) > 1:
            return self.pool.node_power(**params)
        return self._read("node_power", **params)

    def eval_sets(self, *, kind, keys, max_depth=6, max_points=None, mode="fast",
                  include_ascendancy=False):
        return self.pool.eval_sets(kind=kind, keys=keys, max_depth=max_depth, max_points=max_points,
                                   mode=mode, include_ascendancy=include_ascendancy)

    def node_info(self, *, node_ids):
        return self._read("node_info", ids=node_ids)

    def search_nodes(self, *, query, node_type=None, limit=30):
        return self._read("search_nodes", query=query, type=node_type, limit=limit)

    def export_build(self, *, format="code"):
        return self._read("get_build", format=format)

    def close(self):
        self.pool.close()
