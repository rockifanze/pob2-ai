---
name: pob2-ai
description: Analyse and improve Path of Exile 2 builds with Path of Building's calculation engine through the pob2-ai MCP tools - diagnose where damage and defence come from, find the best passive nodes, compare items, check config assumptions, and try changes safely. Use when the user shares a PoB code/XML, an in-game Build Planner (.build) file, or asks about their PoE2 build, passive tree, gear upgrades, DPS or EHP.
---

# pob2-ai: PoE2 build work with a real calculation engine

You have MCP tools (server `pob2-ai`) that run Path of Building's own calculations. Your
value is judgement and explanation; the engine's value is the numbers. Keep those apart.

## Rules

1. **Every number comes from a tool call in this session.** Never estimate a DPS, EHP,
   resistance or percentage from game knowledge. If you have not computed it, say so or
   compute it. Quote the tool's numbers, rounded sensibly.
2. **Try changes in a sandbox.** Before changing the build, `snapshot("before")`. After,
   `diff_builds("before")`. If the user does not want the change, `restore("before")`.
   Read-only tools (`compare_item`, `suggest_nodes`, `explain_stat`, `audit_config`)
   never change the build.
3. **Explain with sources.** When you say why something is strong or weak, back it with
   `explain_stat` rows (which node, item or skill supplies the modifier).
4. **Surface assumptions.** Big numbers often rest on config (boss type, charges, rage,
   buffs, "enemy is shocked"...). Run `audit_config` early and mention options with a large
   `ifReset` effect, especially those with `source: "default"` the user may not know about.
5. **Be honest about gaps.** Say when the engine cannot see something: `.build` files lack
   jewels' effect data, config and attribute choices (`load_planner_build` reports what was
   unmapped); PoB does not support every mod (unsupported mods simply add nothing).
6. **Show trade-offs.** A DPS gain that costs EHP or uncaps a resistance is not a free win:
   check `TotalEHP` and the resistances alongside the target stat.
7. Answer in the user's language. Game terms may stay in English when that is clearer.

## Getting the build in

- PoB code or pobb.in-exported XML: `load_build(code=...)` or `load_build(path=...)`.
  Long codes: ask the user for a file path rather than pasting.
- In-game Build Planner: `list_planner_builds()` then `load_planner_build(path, main_skill?)`.
  Report the `import` section (missing passives/gems, unresolved items).
- Then `build_summary()`: confirm class, ascendancy, main skill and level with the user if
  anything looks off (wrong main skill is the most common cause of odd numbers).

## Workflows

### Diagnose ("why is my damage low", "is this build good")
1. `build_summary()`; `audit_config()`.
2. `explain_stat("CombinedDPS")` for the components, then `explain_stat("TotalDPS")`
   (and `AverageHit`, `Speed`, `CritChance` as relevant). Defence: `TotalEHP`, `Life`,
   `EnergyShield`, resistances.
3. Report: where damage and defence come from, the 2-3 weakest points, the assumptions it
   rests on. Use a short table of the key numbers.

### Passive tree ("where should my next points go", "respec")
1. `suggest_nodes(stat, max_depth, sort="perPoint")`; for defence use `TotalEHP`, `Life`,
   `EnergyShield`. Run the trade-off stat too when the top picks look one-sided.
2. Pick candidates; `snapshot`, `allocate_nodes`, `diff_builds` to confirm the combined
   effect (gains are not additive), then keep or `restore`.
3. Present: node name, points spent, gain and gain per point, and what it costs elsewhere.

### Gear ("is this item an upgrade", "what should I upgrade")
1. `compare_item(item_text, slot?)` with the in-game copied text. It tests every slot the
   item fits.
2. For "what to upgrade": `explain_stat` on the main stats shows which slots contribute
   little; compare candidate items the user pastes.
3. Present per slot: what it replaces and the changed stats (DPS, EHP, resistances,
   attribute requirements).

### Trying a plan
`snapshot("before")` -> changes (`allocate_nodes`, `equip_item`, `add_skill`) ->
`diff_builds("before")` -> keep, or `restore("before")`. Name snapshots meaningfully when
comparing alternatives (`"plan-crit"`, `"plan-es"`), then `diff_builds("plan-crit", "plan-es")`.

### Hand-off
`export_build("code")` gives a PoB code the user can import to check everything in PoB.

## Speed

`suggest_nodes` costs about 1-10 s (depending on the build and the number of workers);
the other tools are well under a second. Prefer `max_depth` 4-6, and do not call
`suggest_nodes` for many stats in a row without a reason.

## Tool reference

| Tool | Changes build | Use |
|---|---|---|
| load_build, load_planner_build, new_build | yes | get a build in |
| build_summary, get_stats | no | current state |
| explain_stat | no | formula + modifier sources for one stat |
| audit_config | no | active config assumptions and their effect |
| snapshot, restore, list_snapshots, diff_builds | restore only | sandbox |
| allocate_nodes, equip_item, add_skill | yes | changes (snapshot first) |
| compare_item, suggest_nodes, search_nodes | no | what-if |
| export_build | no | PoB code / XML |
