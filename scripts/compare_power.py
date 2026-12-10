"""Time PoB's own PowerBuilder on several PoB checkouts and diff the results.

    python scripts/compare_power.py --build my.xml --pob master=vendor/PathOfBuilding-PoE2 \
        --pob pr2673=work/pob-pr2673 [--case CombinedDPS:6 --case Offence/Defence:all]

For each checkout and case, runs CalcsTab:PowerBuilder headless (flat out, no
GUI frame slicing), records wall time and every node's power values, then
compares each checkout against the first one node by node. Intended for
reviewing upstream node-power performance changes on real builds.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

DUMP = r"""
local stat, depth = STAT, DEPTH
local tab = build.calcsTab
tab.powerStat = nil
if stat then
  for _, e in ipairs(data.powerStatList) do if e.stat == stat then tab.powerStat = e end end
  assert(tab.powerStat, "unknown stat " .. stat)
end
tab.nodePowerMaxDepth = depth
local t = os.clock()
tab:PowerBuilder()
local secs = os.clock() - t
local nodes = { }
for id, node in pairs(build.spec.nodes) do
  local p = node.power
  if p and next(p) then
    nodes[tostring(id)] = { s = p.singleStat, pp = p.pathPower, o = p.offence, d = p.defence }
  end
end
return { seconds = secs, nodes = nodes }
"""


def run(pob_dir: Path, build: Path, cases: list[tuple[str | None, int | None]]) -> list[dict]:
    os.environ["POB2AI_POB_DIR"] = str(pob_dir)
    import importlib
    import pob2ai.engine as engine
    importlib.reload(engine)  # module-level paths read POB2AI_POB_DIR
    out = []
    with engine.Worker() as w:
        w.call("load_build", path=str(build))
        for stat, depth in cases:
            code = DUMP.replace("STAT", f'"{stat}"' if stat else "nil").replace("DEPTH", str(depth) if depth else "nil")
            out.append(w.call("eval", code=code))
    return out


def close(a, b) -> bool:
    if a is None or b is None:
        return a == b
    return abs(a - b) <= 1e-9 * max(1.0, abs(a), abs(b))


def main() -> None:
    sys.path.insert(0, str(ROOT))
    ap = argparse.ArgumentParser()
    ap.add_argument("--build", required=True)
    ap.add_argument("--pob", action="append", required=True, help="label=path to a PoB checkout")
    ap.add_argument("--save", help="write raw results (JSON) here")
    ap.add_argument("--load", help="compare saved raw results instead of running")
    ap.add_argument("--case", action="append", help="STAT:DEPTH, e.g. CombinedDPS:6 or Offence/Defence:all")
    args = ap.parse_args()
    cases = []
    for c in args.case or ["Offence/Defence:all", "CombinedDPS:6", "EnergyShield:6"]:
        stat, depth = c.rsplit(":", 1)
        cases.append((None if stat == "Offence/Defence" else stat, None if depth == "all" else int(depth)))
    builds = [(label, Path(path).resolve()) for label, path in (p.split("=", 1) for p in args.pob)]

    results = json.loads(Path(args.load).read_text(encoding="utf-8")) if args.load else {}
    for label, path in ([] if args.load else builds):
        t = time.time()
        results[label] = run(path, Path(args.build).resolve(), cases)
        print(f"[{label}] done in {time.time() - t:.0f}s", file=sys.stderr)

    if args.save:
        Path(args.save).write_text(json.dumps(results), encoding="utf-8")
    base_label = builds[0][0]
    print(f"{'case':22s} " + " ".join(f"{label:>12s}" for label, _ in builds) + "   correctness vs " + base_label)
    for i, (stat, depth) in enumerate(cases):
        name = f"{stat or 'Offence/Defence'}:{depth or 'all'}"
        times = " ".join(f"{results[label][i]['seconds']:11.1f}s" for label, _ in builds)
        notes = []
        base = results[base_label][i]["nodes"] or {}
        for label, _ in builds[1:]:
            other = results[label][i]["nodes"] or {}
            diffs = []
            for nid in set(base) | set(other):
                # dkjson encodes an empty Lua table as [], so normalise to {}
                a, b = base.get(nid) or {}, other.get(nid) or {}
                a, b = (a if isinstance(a, dict) else {}), (b if isinstance(b, dict) else {})
                for k in ("s", "pp", "o", "d"):
                    if not close(a.get(k), b.get(k)):
                        diffs.append((nid, k, a.get(k), b.get(k)))
            notes.append(f"{label}: {len(diffs)} node values differ" +
                         (f" e.g. {diffs[:3]}" if diffs else ""))
        print(f"{name:22s} {times}   {'; '.join(notes)}")


if __name__ == "__main__":
    main()
