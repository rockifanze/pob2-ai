"""The engine interface every calculation backend implements.

Results are plain JSON-able dicts. Stat names follow PoB's output keys
(CombinedDPS, FullDPS, TotalEHP, Life, FireResist, ...), so a different
engine must map its own names onto these.
"""
from __future__ import annotations

from abc import ABC, abstractmethod
from typing import Any

from ..engine import EngineError


class Engine(ABC):
    name: str = "?"

    # --- build state (changes the live build) ---------------------------------
    @abstractmethod
    def load_build(self, *, xml: str | None = None, code: str | None = None,
                   path: str | None = None) -> dict: ...

    @abstractmethod
    def load_planner_build(self, *, path: str, main_skill: str | None = None,
                           level: int | None = None, keep_duplicate_skills: bool = False) -> dict: ...

    @abstractmethod
    def new_build(self, *, character_class: str, ascendancy: str | None, level: int) -> dict: ...

    @abstractmethod
    def add_skill(self, *, text: str, main: bool) -> dict: ...

    @abstractmethod
    def equip_item(self, *, item_text: str) -> dict: ...

    @abstractmethod
    def allocate_nodes(self, *, node_ids: list[int], deallocate: bool) -> dict: ...

    # --- sandbox ----------------------------------------------------------------
    @abstractmethod
    def snapshot(self, *, name: str) -> list: ...

    @abstractmethod
    def restore(self, *, name: str) -> dict: ...

    @abstractmethod
    def list_snapshots(self) -> list: ...

    @abstractmethod
    def diff_builds(self, *, a: str, b: str, keys: list[str] | str | None) -> dict: ...

    # --- reading and what-if (never change the build) ---------------------------
    @abstractmethod
    def summary(self) -> dict: ...

    @abstractmethod
    def stats(self, *, keys: list[str] | None) -> dict: ...

    @abstractmethod
    def explain_stat(self, *, stat: str, skill_index: int | None, max_rows: int) -> dict: ...

    @abstractmethod
    def audit_config(self, *, keys: list[str] | None) -> dict: ...

    @abstractmethod
    def compare_item(self, *, item_text: str, slot: str | None, keys: list[str] | None) -> dict: ...

    @abstractmethod
    def node_power(self, **params: Any) -> dict: ...

    @abstractmethod
    def search_nodes(self, *, query: str, node_type: str | None, limit: int) -> list: ...

    @abstractmethod
    def export_build(self, *, format: str) -> dict: ...

    def close(self) -> None:
        pass


__all__ = ["Engine", "EngineError"]
