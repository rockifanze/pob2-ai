"""Profile PoB's passive-tree calculations and compare optimisations.

    python scripts/bench_tree.py                       # synthetic build
    python scripts/bench_tree.py --build my.xml        # a saved PoB build
    python scripts/bench_tree.py --code <pob code> --workers 8

Reports:
  * the cost of the pieces PoB runs when the tree changes,
  * PoB's own PowerBuilder (heat map) run flat out,
  * pob2-ai node_power: exact vs fast calc path, single worker vs pool,
  * how far the fast path drifts from the exact one.
"""
from __future__ import annotations

import argparse
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from pob2ai.engine import Worker, WorkerPool  # noqa: E402

SYNTH_ALLOC = r"""
local spec, target = build.spec, ...
while select(1, spec:CountAllocNodes()) < target do
  local best
  for id, node in pairs(spec.nodes) do
    if not node.alloc and node.path and node.pathDist and not node.ascendancyName
       and (node.type == "Notable" or node.type == "Keystone") then
      if not best or node.pathDist < best.pathDist
         or (node.pathDist == best.pathDist and id < best.id) then best = node end
    end
  end
  if not best then break end
  spec:AllocNode(best)
end
build.buildFlag = true
runCallback("OnFrame")
return select(1, spec:CountAllocNodes())
"""

TIMINGS = r"""
local function t(f, n)
  n = n or 3
  local s = os.clock()
  for _ = 1, n do f() end
  return (os.clock() - s) / n
end
return {
  BuildAllDependsAndPaths = t(function() build.spec:BuildAllDependsAndPaths() end),
  CalcsTab_BuildOutput    = t(function() build.calcsTab:BuildOutput() end),
  GetMiscCalculator_one   = t(function()
      local f = build.calcsTab:GetMiscCalculator()
      for _, n in pairs(build.spec.nodes) do
        if not n.alloc and n.path and n.pathDist == 1 then f({ addNodes = { [n] = true } }); break end
      end
    end, 10),
}
"""


def setup(worker: Worker, args: argparse.Namespace) -> dict:
    if args.build and args.build.lower().endswith(".build"):
        r = worker.call("load_buildplanner", path=str(Path(args.build).resolve()))
        imp = r["import"]
        print(f"planner import: {imp['passivesImported']}/{imp['passivesInFile']} passives, "
              f"{len(imp['items'])} items, {len(imp['unresolvedItems'])} unresolved, "
              f"{len(imp['missingGems'])} missing gems, {imp['duplicateSkillsSkipped']} duplicate skills skipped, "
              f"main skill {imp['mainSkill']['label']} ({imp['mainSkillSeconds']:.1f}s to choose)")
        return r
    if args.build:
        return worker.call("load_build", path=str(Path(args.build).resolve()))
    if args.code:
        return worker.call("load_build", code=args.code)
    worker.call("new_build", **{"class": "Sorceress", "level": 90})
    worker.call("paste_skill", text="Fireball 20/0  1", main=True)
    worker.call("eval", code=SYNTH_ALLOC.replace("...", str(args.points)))
    return worker.call("summary")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--build", help="PoB build .xml, or an in-game Build Planner .build file")
    ap.add_argument("--code", help="PoB build code")
    ap.add_argument("--points", type=int, default=80, help="points for the synthetic build")
    ap.add_argument("--stat", default="CombinedDPS")
    ap.add_argument("--depth", type=int, default=6)
    ap.add_argument("--workers", type=int, default=min(8, os.cpu_count() or 4))
    args = ap.parse_args()

    w = Worker()
    s = setup(w, args)
    print(f"build: {s['class']} lvl {s['level']}, {s['pointsUsed']} points, tree {s['treeVersion']}, "
          f"{args.stat}={s['stats'].get(args.stat)}")

    print("\n-- per-change costs (s) --")
    for k, v in w.call("eval", code=TIMINGS).items():
        print(f"  {k:26s} {v:8.4f}")

    print("\n-- PoB PowerBuilder, run flat out (the GUI spreads it over 100 ms frames) --")
    for stat, depth in ((None, None), (args.stat, None), (args.stat, args.depth)):
        r = w.call("bench_power_builder", **({"stat": stat} if stat else {}), **({"max_depth": depth} if depth else {}))
        print(f"  stat={r['stat']:15s} depth={str(depth):4s} {r['seconds']:8.2f}s")

    print(f"\n-- pob2-ai node_power (stat={args.stat}, depth<={args.depth}) --")
    exact = w.call("node_power", stat=args.stat, max_depth=args.depth, mode="exact", all=True, top=10)
    fast = w.call("node_power", stat=args.stat, max_depth=args.depth, mode="fast", all=True, top=10)
    for r in (exact, fast):
        print(f"  {r['mode']:5s} 1 worker   {r['seconds']:8.2f}s  "
              f"({r['candidates']} nodes, {r['calcCalls']} calcs, {r.get('fastCalls', 0)} accelerated)")

    # The fast path must agree with the exact one.
    ex = {row["node"]["id"]: row["pathGain"] for row in exact["all"]}
    worst, worst_id = 0.0, None
    for row in fast["all"]:
        a, b = ex[row["node"]["id"]], row["pathGain"]
        err = abs(a - b) / max(abs(a), 1e-9) if a or b else 0.0
        if err > worst:
            worst, worst_id = err, row["node"]["id"]
    same_top = [r["node"]["id"] for r in exact["top"]] == [r["node"]["id"] for r in fast["top"]]
    print(f"  fast vs exact: worst relative error {worst:.2e} (node {worst_id}), "
          f"same top-10 order: {same_top}")
    w.close()

    if args.workers > 1:
        xml = None
        with Worker() as w2:
            setup(w2, args)
            xml = w2.call("get_build")["xml"]
        t = time.time()
        pool = WorkerPool(args.workers)
        pool.broadcast("load_build", xml=xml)
        boot = time.time() - t
        for mode in ("exact", "fast"):
            t = time.time()
            r = pool.node_power(stat=args.stat, max_depth=args.depth, mode=mode, top=10)
            print(f"  {mode:5s} {args.workers} workers  {time.time() - t:8.2f}s wall "
                  f"(pool boot + load {boot:.1f}s, paid once)")
        pool.close()

    print("\ntop suggestions (exact):")
    for row in exact["top"]:
        n = row["node"]
        print(f"  {row['perPoint']:10.2f}/pt  +{row['pathGain']:10.2f} over {n['pathDist']} pts  "
              f"{n['name']} [{n['type']}]")


if __name__ == "__main__":
    main()
