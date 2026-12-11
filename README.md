# pob2-ai

讓 AI 直接呼叫 Path of Building (PoE2) 內部的計算引擎：裝備比較、天賦建議，以及從遊戲客戶端重新產生天賦樹資料。PoB 以 git submodule 引用，指向 fork [rockifanze/PathOfBuilding-PoE2](https://github.com/rockifanze/PathOfBuilding-PoE2) 的 `pob2ai` 分支，用來放還沒進 upstream 的修正。目前與 upstream dev 相同：我們找到的 Inspiring Ally skillTypes 洩漏已由 [PoB #2694](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2/pull/2694) 修進上游。

```
AI (MCP client) ──stdio──► pob2ai/server.py (MCP tools)
                               │ JSON lines
                               ▼
                 N × LuaJIT ─ engine/worker.lua ─ PoB HeadlessWrapper (src/)
```

## 安裝（Windows）

需要：Git、Python 3.11 以上、[uv](https://docs.astral.sh/uv/)、LuaJIT（`winget install DEVCOM.LuaJIT`）。

```powershell
git clone --recursive https://github.com/rockifanze/pob2-ai.git
cd pob2-ai
python scripts/setup_luajit.py          # 產生 tools/luajit-pob（見下方說明）
uv sync
uv run python scripts/smoke_test.py     # 約 5 秒，全部 ok 代表可以用了
```

已經 clone 但沒有 `--recursive`：先執行 `git submodule update --init --depth 1`。

只有 treegen（從遊戲客戶端產生天賦樹）另外需要 ooz：

```powershell
gh release download v0.2.4 -R zao/ooz -p "bun-0.2.4-x64-Release.zip" -D tools/ooz
Expand-Archive tools/ooz/bun-0.2.4-x64-Release.zip tools/ooz
```

**為什麼需要 `setup_luajit.py`**：PoB 的 Lua 程式碼用了 `x += 1` 這種語法，只有 PoB 自帶、打過 patch 的 `runtime/lua51.dll` 能解析，但 PoB 沒有附 console 版的執行檔。這個腳本會複製標準的 `luajit.exe`，把它唯一用到的版本檢查符號 `luaJIT_version_2_1_<N>` 改成 PoB DLL 匯出的名稱（兩者長度相同，可以原地替換），並複製 PoB 的 runtime DLL 到同一個目錄。

## 架構：Skill + MCP + 引擎

```
AI（Claude Code 等）
 ├─ Skill  .claude/skills/pob2-ai/SKILL.md   工作流程與規則：數字只能來自引擎、先 snapshot 再改、標示假設
 └─ MCP    pob2ai/server.py         21 個工具
     └─ Engine 介面  pob2ai/engines/base.py
         └─ pob（預設）  PoB 自己的 Lua 計算，跑在 LuaJIT worker（engine/worker.lua）
```

引擎由 `POB2AI_ENGINE` 選擇。之後如果有更好的引擎（授權取得或開源），只要實作同一個介面即可，Skill 與 MCP 不用改。

### 在 Claude Code 使用
在 repo 目錄開 Claude Code 就能用，不需要另外安裝。Skill 和 MCP 都只在這個專案內生效：
- `.mcp.json` 提供 `pob2-ai` MCP server（4 個 worker）。第一次開啟時 Claude Code 會詢問是否啟用。
- `.claude/skills/pob2-ai/SKILL.md` 是給 AI 的工作流程與規則，Claude Code 會自動載入。

其他支援 MCP 的客戶端可以直接執行 server（stdio）：

```json
{ "mcpServers": { "pob2-ai": {
    "command": "uv", "args": ["--directory", "<pob2-ai 的路徑>", "run", "pob2ai-mcp"],
    "env": { "POB2AI_WORKERS": "4" } } } }
```

| Tool | 功能 | 會改 build |
|---|---|---|
| `load_build` / `load_planner_build` / `new_build` | 讀入 PoB XML、代碼、檔案，或遊戲內 `.build` | 是 |
| `build_summary` / `get_stats` | 計算出的數值 | 否 |
| `explain_stat` | 某個數值的計算拆解：公式步驟，以及每一步的 mod 來源（節點、裝備、技能、設定） | 否 |
| `audit_config` | 目前生效的設定假設（王、充能、Rage、增益、任務獎勵…），以及每個重設後數值會變多少 | 否 |
| `snapshot` / `restore` / `list_snapshots` | 沙盒：存檔與還原 | 只有 restore |
| `diff_builds` | 兩個 snapshot（或目前 build）的數值、天賦、裝備、技能、設定差異 | 否 |
| `allocate_nodes` / `equip_item` / `add_skill` | 修改 build | 是 |
| `compare_item` | 候選裝備與目前裝備比較（每個可裝欄位） | 否 |
| `suggest_nodes` | 依計算結果排序未點節點（含路徑與每點收益），預設 fast 模式 | 否 |
| `plan_tree` | 多步天賦規劃：目標權重（例如 DPS 1、EHP 0.5）加上下限（例如 EHP ≥ 20000、冷抗 75），逐步列出節點與增益，並驗證預測值與實際重算一致 | 只有 apply=True |
| `respec_candidates` | 已點節點中「拿掉損失最小」的排序（含會一起斷掉的節點），標出會破壞限制或屬性需求的項目 | 否 |
| `search_nodes` / `export_build` | 搜尋節點；匯出 PoB 代碼或 XML | 否 |

## 天賦樹效能

```
python scripts/bench_tree.py [--build x.xml | --code <code>] [--workers N]
```

實測一個真實 build（遊戲 Build Planner 的 Monk/Invoker、117 點、Ice Strike，CombinedDPS ≈ 165k）：

| 計算方式 | 時間 |
|---|---|
| PoB `PowerBuilder` 熱力圖，CombinedDPS，全樹（不含 GUI 每格 100ms 分段的額外延遲） | 24.0s |
| 同上，限制 depth ≤ 6 | 7.7s |
| pob2-ai `node_power` exact，depth ≤ 6，1 worker（929 個節點，1259 次計算） | 5.0s |
| 同上，**8 workers** | **1.66s** |

- 每次節點計算約 5ms，profiler 顯示其中 **48% 是 `initEnv`**（重建 mod list 與技能），52% 是 `perform`。
- `mode="fast"` 會在節點「不影響技能建構」時重用 PoB 的技能清單（`accelerate.skills`），其他節點（keystone、珠寶插槽、昇華、帶 ExtraSkill／GemProperty 等 mod 的節點）照樣走完整計算。真 XML build 上單 worker 從 18.2s 降到 **5.9s**，929 個節點與 exact **完全一致**。
- 這需要 PoB 0.25.0 以後的版本（含 #2694）：之前的 Inspiring Ally 會把技能本身標成「會召喚同伴」，重用技能後「同伴在場時」的加成會被錯誤套用（之前看到的錯誤結果就是它）。可用 `scripts/check_skill_accel.py --build <檔案>` 在任何 build 上驗證。
- 真正有效的是：只計算 `max_depth` 內可到達的節點、以 modKey 去除重複，並用多個 process 平行計算。

## 從遊戲客戶端產生天賦樹（treegen）

```
python scripts/treegen.py                 # 自動找客戶端（registry / Steam）
python scripts/treegen.py --install       # 同時寫入 vendor PoB 的 TreeData
```

headless 執行 PoB 自己的 exporter（`src/Export/Scripts/passivetree.lua`），直接讀 `Content.ggpk`：

- 用 `bun_extract_file` 解出 `.datc64`、`.psg`、`.csd` 與 DDS（約 25 秒）。
- 載入時以文字替換覆寫寫死的 `version` 與輸出路徑；替換次數不等於 1 就直接報錯，upstream 改動時會立刻發現。
- 沒有 SimpleGraphic 的 `Texture`，改從 DDS header 讀寬、高、格式；這是決定 sprite sheet 鍵名的唯一資訊。sprite 圖檔本身不重建（`--assets` 才需要 nvtt + GIMP）。

**驗證**：對目前的客戶端產出的 `tree.lua` 與 PoB 內建的 `TreeData/0_5/tree.lua` **byte-for-byte 相同**，全程約 39 秒。

已知限制：
- dat 欄位格式定義在 PoB 的 `src/Export/spec.lua`。GGG 若改了 dat 欄位，仍需有人更新 spec。
- 新的 tree 版本（例如 `0_6`）還需要在 `GameVersions.lua` 註冊，並準備 sprite 檔。目前 `--install` 只覆寫已存在版本的 `tree.lua` / `tree.json`。

## 匯入遊戲 Build Planner 的 `.build`

`load_planner_build` 是 PoB `Modules/BuildExportPoE2.lua` 的反向操作：

- **天賦**：`passives[].id` 對應 tree 節點的 `stringId`；`weapon_set` 對應 `allocMode`。
- **昇華**：用 `internalAscendNameMap` 對應（例如 `Monk2` → Invoker）。
- **寶石**：用 `data.gemsByGameId` 對應。等級與品質從 `"Level 20, 20% Quality"` 解析。GGG 資料中偶爾出現 `Metadata/Items/Gem/`（少了 s）的拼法，也一併處理。
- **裝備**：把 Custom Text markup 轉成 PoB 物品文字，依顏色判斷稀有度與 mod 類型（B8DAF1 → rune/enchant 隱含詞綴，A29160 → fractured）。
- **主技能**：預設實際計算每個技能組，取 DPS 最高者；也可以指定 `main_skill`。
- **重複技能**：完全相同的技能條目只保留第一筆，避免 buff 被重複計算；可用 `keep_duplicate_skills` 關閉。

用一個真實的 Invoker 檔案測試：127/127 天賦、14/14 件裝備、0 個找不到的寶石；57 個技能條目中有 46 個重複。

限制：`.build` 不含物品等級、品質、基底防禦數值，一般 mod 與 implicit 也無法區分（都視為 explicit）；屬性點節點（+5 任意屬性）的選擇也不在檔案裡。

## 授權

pob2-ai 以 [MIT](LICENSE) 授權。`vendor/PathOfBuilding-PoE2` 是 [Path of Building Community (PoE2)](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2) 的 fork，依其自身的 MIT 授權。本專案與 Grinding Gear Games 無關，也未獲其背書；Path of Exile 是 Grinding Gear Games 的商標。treegen 只讀取使用者自己安裝的遊戲客戶端檔案，不讀取記憶體也不擷取封包。
