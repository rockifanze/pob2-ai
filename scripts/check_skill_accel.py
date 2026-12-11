"""Check PoB's accelerate.skills path against the exact path for node calcs.

    python scripts/check_skill_accel.py --build my.xml [--pob <checkout>] [--depth 6]

Computes every candidate node (and its path) exactly, then again through
getMiscCalculator's accelerated path with skills reused, and reports
mismatches. engine/checks/find_polluter.lua then finds the calc that leaves
state behind (it found the Inspiring Ally leak fixed upstream in PoB #2694).
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--build", required=True, help="PoB .xml or in-game .build")
    ap.add_argument("--pob", help="PoB checkout (default: vendored)")
    ap.add_argument("--depth", type=int, default=6)
    args = ap.parse_args()
    if args.pob:
        os.environ["POB2AI_POB_DIR"] = str(Path(args.pob).resolve())
    sys.path.insert(0, str(ROOT))
    from pob2ai.engine import Worker
    code = (ROOT / "engine" / "checks" / "skills_accel.lua").read_text(encoding="utf-8")
    code = code.replace("DEPTH", str(args.depth)).replace("INTERLEAVE", "false")
    build = str(Path(args.build).resolve())
    with Worker() as w:
        if build.lower().endswith(".build"):
            w.call("load_buildplanner", path=build)
        else:
            w.call("load_build", path=build)
        print(json.dumps(w.call("eval", code=code), indent=1))


if __name__ == "__main__":
    main()
