"""Passive-tree planning on top of an Engine.

Every value here comes from Engine.eval_sets (a real calculation per
candidate); this module only decides which candidate to take.

Objective: weighted sum of relative changes, e.g. {"CombinedDPS": 1,
"TotalEHP": 0.5} means "1% more DPS is worth twice as much as 1% more EHP".
Constraints: minimum values, e.g. {"TotalEHP": 20000, "ColdResist": 75}.
Attribute requirements (Str/Dex/Int of gear and gems) are always kept.
"""
from __future__ import annotations

import time
from typing import Any

from .engines import Engine

ATTRS = ("Str", "Dex", "Int")
REQS = ("ReqStr", "ReqDex", "ReqInt")
_PLAN_START = "__plan_start"


def _keys(objective: dict[str, float], constraints: dict[str, float]) -> list[str]:
    keys: list[str] = []
    for k in [*objective, *constraints, *ATTRS, *REQS]:
        if k not in keys:
            keys.append(k)
    return keys


def _score(objective: dict[str, float], base: dict[str, float], values: dict[str, float]) -> float:
    return sum(w * (values[k] - base[k]) / max(abs(base[k]), 1.0) for k, w in objective.items())


def _deficit(constraints: dict[str, float], values: dict[str, float]) -> float:
    return sum(max(0.0, lo - values[k]) / max(abs(lo), 1.0) for k, lo in constraints.items())


def _attr_short(values: dict[str, float]) -> list[str]:
    return [a for a, r in zip(ATTRS, REQS) if values.get(a, 0) < values.get(r, 0)]


def _row_summary(row: dict[str, Any], base: dict[str, float], keys: list[str]) -> dict[str, Any]:
    changes = {}
    for k in keys:
        if k in REQS:
            continue
        b, v = base[k], row["values"][k]
        if v != b:
            changes[k] = {"before": b, "after": v, "delta": v - b,
                          "pct": (v - b) / abs(b) * 100 if b else None}
    return {"node": row["node"]["name"], "id": row["node"]["id"], "type": row["node"]["type"],
            "points": row["points"], "pathOrDependents": row["alsoChanges"], "changes": changes}


def _take_required(engine: Engine, required: list[int], budget: int) -> tuple[list[dict[str, Any]], int]:
    """Allocate the required nodes, nearest first (the path to each is re-measured
    after every allocation, so shared paths are paid once). Ascendancy nodes use
    the separate ascendancy points and do not count against `budget`."""
    steps: list[dict[str, Any]] = []
    spent = 0
    todo = list(dict.fromkeys(required))
    while todo:
        infos = [i for i in engine.node_info(node_ids=todo) if not i["allocated"]]
        if not infos:
            break
        unreachable = [i["name"] for i in infos if i.get("pathDist") is None or i["pathDist"] >= 1000]
        if unreachable:
            raise ValueError(f"required nodes not reachable from this tree: {unreachable}")
        nxt = min(infos, key=lambda i: i["pathDist"])
        cost = 0 if nxt.get("ascendancy") else nxt["pathDist"]
        if spent + cost > budget:
            raise ValueError(f"required nodes need more than {budget} points "
                             f"(stuck at {nxt['name']}, {spent} spent, {cost} more needed)")
        engine.allocate_nodes(node_ids=[nxt["id"]], deallocate=False, recalc=False)
        spent += cost
        steps.append({"phase": "required", "node": nxt["name"], "id": nxt["id"], "type": nxt["type"],
                      "points": cost, "ascendancy": nxt.get("ascendancy")})
        todo = [i["id"] for i in infos if i["id"] != nxt["id"]]
    return steps, spent


def plan_tree(engine: Engine, points: int, objective: dict[str, float] | None = None,
              constraints: dict[str, float] | None = None, max_depth: int = 6,
              apply: bool = False, mode: str = "fast",
              required: list[int] | None = None) -> dict[str, Any]:
    """Greedy plan for `points` passive points.

    Each step evaluates every reachable node (with its path) and takes:
      - while a constraint is unmet: the one that closes most of the gap per point;
      - otherwise: the best objective gain per point that keeps every constraint met.
    `required` node ids are taken first (nearest first, paths included), then the
    rest of the budget goes to the greedy steps.
    The build is restored afterwards unless apply=True.
    """
    objective = objective or {"CombinedDPS": 1.0}
    constraints = constraints or {}
    keys = _keys(objective, constraints)
    t0 = time.time()
    engine.snapshot(name=_PLAN_START)
    steps: list[dict[str, Any]] = []
    predicted: dict[str, float] | None = None
    stopped = "all points spent"
    remaining = points
    calc_calls = 0
    try:
        if required:
            req_steps, spent = _take_required(engine, required, points)
            steps.extend(req_steps)
            remaining -= spent
        while remaining > 0:
            r = engine.eval_sets(kind="add", keys=keys, max_depth=max_depth,
                                 max_points=remaining, mode=mode)
            calc_calls += r["calcCalls"]
            base = r["base"]
            d0 = _deficit(constraints, base)
            short0 = set(_attr_short(base))
            best, best_key = None, None
            for row in r["rows"]:
                v = row["values"]
                if set(_attr_short(v)) - short0:
                    continue  # would leave gear or gems unusable
                pp = row["points"]
                gain = _score(objective, base, v)
                d1 = _deficit(constraints, v)
                if d0 > 0:
                    if d1 >= d0:
                        continue
                    key = ((d0 - d1) / pp, gain / pp)
                else:
                    if d1 > 0 or gain <= 1e-9:
                        continue
                    key = (gain / pp, 0.0)
                if best_key is None or key > best_key:
                    best, best_key = row, key
            if best is None:
                stopped = ("no reachable node moves the unmet constraints" if d0 > 0
                           else "no reachable node improves the objective without breaking a constraint")
                break
            engine.allocate_nodes(node_ids=[best["node"]["id"]], deallocate=False, recalc=False)
            predicted = best["values"]
            step = _row_summary(best, base, keys)
            step["phase"] = "meet constraints" if d0 > 0 else "objective"
            steps.append(step)
            remaining -= best["points"]
        engine.recalculate()
        # The steps were evaluated without full rebuilds; the real rebuild must agree.
        check = None
        if predicted is not None:
            real = engine.stats(keys=keys)
            bad = {k: {"predicted": predicted[k], "real": real.get(k)} for k in keys
                   if abs(predicted[k] - (real.get(k) or 0)) > 1e-6 * max(1.0, abs(predicted[k]))}
            check = {"predictedMatchesReal": not bad, "mismatches": bad}
        total = engine.diff_builds(a=_PLAN_START, b="current", keys=[k for k in keys if k not in REQS])
        unmet = {k: total_v for k, lo in constraints.items()
                 if (total_v := engine.stats(keys=[k]).get(k, 0)) < lo}
        node_ids = [s["id"] for s in steps]
        # Required steps have no per-step values; verify only greedy predictions.
    finally:
        if not apply:
            engine.restore(name=_PLAN_START)
    return {
        "objective": objective, "constraints": constraints, "pointsBudget": points,
        "pointsUsed": points - remaining, "stopped": stopped, "applied": apply,
        "steps": steps, "allocateInOrder": node_ids,
        "total": {"stats": total["stats"], "nodesAdded": total["nodes"]["added"]},
        "unmetConstraints": unmet, "verification": check, "calcCalls": calc_calls, "seconds": round(time.time() - t0, 2),
    }


def respec_candidates(engine: Engine, objective: dict[str, float] | None = None,
                      constraints: dict[str, float] | None = None, top: int = 15,
                      mode: str = "fast") -> dict[str, Any]:
    """Allocated nodes ranked by how little removing them costs, per point refunded.
    Removing a node also removes the nodes only reachable through it. The default
    objective weighs damage and defence equally, so defensive nodes are not "free"."""
    objective = objective or {"CombinedDPS": 1.0, "TotalEHP": 1.0}
    constraints = constraints or {}
    keys = _keys(objective, constraints)
    r = engine.eval_sets(kind="remove", keys=keys, mode=mode)
    base = r["base"]
    d0 = _deficit(constraints, base)
    short0 = set(_attr_short(base))
    rows = []
    for row in r["rows"]:
        v = row["values"]
        item = _row_summary(row, base, keys)
        item["lossPerPoint"] = -_score(objective, base, v) / row["points"]
        warnings = []
        if _deficit(constraints, v) > d0:
            warnings.append("breaks a constraint")
        if new_short := set(_attr_short(v)) - short0:
            warnings.append("attribute requirement unmet: " + ", ".join(sorted(new_short)))
        item["warnings"] = warnings
        rows.append(item)
    rows.sort(key=lambda x: (bool(x["warnings"]), x["lossPerPoint"]))
    return {"objective": objective, "constraints": constraints, "base": {k: base[k] for k in keys if k not in REQS},
            "candidates": rows[:top], "evaluated": len(rows), "seconds": round(r["seconds"], 2)}
