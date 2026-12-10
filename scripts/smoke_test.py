"""End-to-end check that a fresh checkout works: boots the engine, builds a
small character from scratch (no personal build files needed) and calls every
kind of tool once.

    uv run python scripts/smoke_test.py
"""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from pob2ai import planner  # noqa: E402
from pob2ai.engines import create_engine  # noqa: E402


def check(label: str, ok: bool, detail: object = "") -> None:
    print(f"  {'ok ' if ok else 'FAIL'} {label} {detail}")
    if not ok:
        raise SystemExit(1)


def main() -> None:
    t0 = time.time()
    eng = create_engine(workers=2)
    print(f"engine '{eng.name}' with 2 workers booted in {time.time() - t0:.1f}s")
    try:
        s = eng.new_build(character_class="Sorceress", ascendancy=None, level=90)
        check("new_build", s["class"] == "Sorceress", s["class"])
        s = eng.add_skill(text="Spark 20/0  1", main=True)
        dps = s["stats"].get("CombinedDPS", 0)
        check("add_skill gives DPS", dps > 0, round(dps))
        eng.snapshot(name="base")
        top = eng.node_power(stat="CombinedDPS", max_depth=4, top=3, sort="perPoint", mode="fast")
        check("suggest_nodes", len(top["top"]) > 0, [r["node"]["name"] for r in top["top"]])
        exact = eng.node_power(stat="CombinedDPS", max_depth=4, top=3, sort="perPoint", mode="exact")
        same = [r["node"]["id"] for r in top["top"]] == [r["node"]["id"] for r in exact["top"]]
        check("fast == exact ranking", same)
        best = top["top"][0]["node"]["id"]
        eng.allocate_nodes(node_ids=[best], deallocate=False)
        d = eng.diff_builds(a="base", b="current", keys=None)
        check("diff_builds sees the node", len(d["nodes"]["added"]) > 0, d["nodes"]["added"])
        eng.restore(name="base")
        d = eng.diff_builds(a="base", b="current", keys=None)
        check("restore", not d["nodes"]["added"] and not d["stats"])
        plan = planner.plan_tree(eng, points=4, objective={"CombinedDPS": 1.0})
        check("plan_tree", plan["pointsUsed"] > 0 and plan["verification"]["predictedMatchesReal"],
              [s["node"] for s in plan["steps"]])
        d = eng.diff_builds(a="base", b="current", keys=None)
        check("plan_tree leaves build unchanged", not d["nodes"]["added"] and not d["stats"])
        eng.allocate_nodes(node_ids=plan["allocateInOrder"], deallocate=False)
        resp = planner.respec_candidates(eng, top=3)
        check("respec_candidates", resp["evaluated"] > 0, [c["node"] for c in resp["candidates"]])
        eng.restore(name="base")
        ex = eng.explain_stat(stat="TotalDPS", skill_index=None, max_rows=3)
        check("explain_stat", len(ex["groups"]) > 0, ex["skill"])
        audit = eng.audit_config(keys=None)
        check("audit_config", "options" in audit, f"{len(audit['options'])} active options")
        code = eng.export_build(format="code")["code"]
        check("export_build", len(code) > 100, f"{len(code)} chars")
        back = eng.load_build(xml=None, code=code, path=None)
        check("load_build(code) round-trip", round(back["stats"]["CombinedDPS"]) == round(dps), round(back["stats"]["CombinedDPS"]))
    finally:
        eng.close()
    print(f"all good in {time.time() - t0:.1f}s")


if __name__ == "__main__":
    main()
