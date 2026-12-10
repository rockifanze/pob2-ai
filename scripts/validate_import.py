"""Validate the engine and the Build Planner importer against a real PoB build.

    python scripts/validate_import.py --xml "<PoB build>.xml" [--planner "<same build>.build"]

1. Engine parity: load the PoB XML headless and compare our stats with the
   <PlayerStat> values the PoB GUI saved in the file.
2. Importer fidelity: load the in-game .build of the same character and diff
   passives, skills, items and stats against the PoB XML.
"""
from __future__ import annotations

import argparse
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from pob2ai.engine import Worker  # noqa: E402

KEY_STATS = ["CombinedDPS", "TotalDPS", "AverageDamage", "Speed", "CritChance", "CritMultiplier",
             "Life", "EnergyShield", "Mana", "Spirit", "Armour", "Evasion", "TotalEHP",
             "FireResist", "ColdResist", "LightningResist", "ChaosResist", "Str", "Dex", "Int"]

SNAPSHOT = r"""
local spec, out = build.spec, { passives = { }, items = { }, skills = { } }
for id, node in pairs(spec.allocNodes) do
  if node.stringId then out.passives[#out.passives + 1] = node.stringId
  else out.passives[#out.passives + 1] = "#" .. tostring(id) end
end
table.sort(out.passives)
for name, slot in pairs(build.itemsTab.slots) do
  local item = build.itemsTab.items[slot.selItemId]
  if item and not slot.nodeId then
    local mods = { }
    for _, list in ipairs({ item.enchantModLines, item.runeModLines, item.implicitModLines, item.explicitModLines }) do
      for _, ml in ipairs(list or { }) do mods[#mods + 1] = ml.line end
    end
    table.sort(mods)
    out.items[name] = { name = item.name, quality = item.quality, itemLevel = item.itemLevel, mods = mods }
  end
end
for i, g in ipairs(build.skillsTab.socketGroupList) do
  local gems = { }
  for _, gem in ipairs(g.gemList) do
    gems[#gems + 1] = string.format("%s %s/%s%s", gem.nameSpec or "?", tostring(gem.level), tostring(gem.quality),
      gem.enabled == false and " (disabled)" or "")
  end
  out.skills[i] = { label = g.displayLabel or g.label, enabled = g.enabled ~= false, gems = gems,
    main = i == build.mainSocketGroup }
end
local cfg = { }
for k, v in pairs(build.configTab.input or { }) do
  if type(v) ~= "table" then cfg[k] = v end
end
out.config = cfg
return out
"""


def pct(a: float, b: float) -> str:
    if a == b:
        return "0"
    if not a:
        return "inf"
    return f"{(b - a) / abs(a) * 100:+.2f}%"


def stat_table(rows: list[tuple[str, float | None, float | None]], la: str, lb: str) -> int:
    print(f"  {'stat':18s} {la:>16s} {lb:>16s}  diff")
    bad = 0
    for k, a, b in rows:
        if a is None and b is None:
            continue
        mark = ""
        if isinstance(a, (int, float)) and isinstance(b, (int, float)):
            d = pct(a, b)
            if a != b and (not a or abs((b - a) / a) > 1e-6):
                mark, bad = " <", bad + 1
        else:
            d = "n/a"
        print(f"  {k:18s} {a!s:>16.16s} {b!s:>16.16s}  {d}{mark}")
    return bad


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--xml", required=True)
    ap.add_argument("--planner")
    args = ap.parse_args()

    saved = {ps.get("stat"): float(ps.get("value"))
             for ps in ET.parse(args.xml).getroot().iter("PlayerStat")}
    with Worker() as w:
        s_xml = w.call("load_build", path=str(Path(args.xml).resolve()))
        ours = w.call("stats", keys=KEY_STATS)
        snap_xml = w.call("eval", code=SNAPSHOT)
        print(f"== 1. engine parity: headless vs PoB GUI (saved PlayerStat)  "
              f"[{s_xml['class']}/{s_xml['ascendancy']} lvl {s_xml['level']}]")
        bad = stat_table([(k, saved.get(k), ours.get(k)) for k in KEY_STATS], "PoB GUI", "headless")
        print(f"  -> {bad} stats differ\n")

        if not args.planner:
            return
        s_bp = w.call("load_buildplanner", path=str(Path(args.planner).resolve()))
        snap_bp = w.call("eval", code=SNAPSHOT)
        bp_stats = w.call("stats", keys=KEY_STATS)

    print("== 2. importer fidelity: .build import vs PoB XML")
    imp = s_bp["import"]
    print(f"  level: xml {s_xml['level']} / planner {s_bp['level']}; main skill: planner chose "
          f"{imp['mainSkill']['label']}")
    a, b = set(snap_xml["passives"]), set(snap_bp["passives"])
    print(f"  passives: xml {len(a)}, planner {len(b)}, only-xml {sorted(a - b)[:10]}, only-planner {sorted(b - a)[:10]}")

    print("  items:")
    for slot in sorted(set(snap_xml["items"]) | set(snap_bp["items"])):
        x, p = snap_xml["items"].get(slot), snap_bp["items"].get(slot)
        if not x or not p:
            print(f"    {slot:14s} xml={x and x['name']} planner={p and p['name']}")
            continue
        mx, mp = set(x["mods"]), set(p["mods"])
        same = "same mods" if mx == mp else f"mods only-xml {sorted(mx - mp)} only-planner {sorted(mp - mx)}"
        print(f"    {slot:14s} {x['name'][:34]:34s} q{x.get('quality')}/{p.get('quality')} "
              f"ilvl {x.get('itemLevel')}/{p.get('itemLevel')}  {same}")

    def groups(snap):
        return {(g["gems"][0].split(" ")[0] if g["gems"] else "?"): g for g in snap["skills"]}
    gx = [" + ".join(g["gems"]) for g in snap_xml["skills"] if g["enabled"]]
    gp = [" + ".join(g["gems"]) for g in snap_bp["skills"]]
    print(f"  skill groups: xml {len(snap_xml['skills'])} ({len(gx)} enabled), planner {len(gp)}")
    for g in sorted(set(gx) ^ set(gp)):
        print(f"    {'xml-only    ' if g in gx else 'planner-only'} {g}")
    nondefault = {k: v for k, v in snap_xml["config"].items()}
    print(f"  xml config inputs (not in .build): {nondefault}")
    print()
    bad = stat_table([(k, ours.get(k), bp_stats.get(k)) for k in KEY_STATS], "PoB XML", ".build import")
    print(f"  -> {bad} stats differ")


if __name__ == "__main__":
    main()
