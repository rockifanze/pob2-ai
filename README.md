# pob2-ai

讓 AI 直接呼叫 Path of Building (PoE2) 內部的計算引擎：裝備比較、天賦建議，以及從遊戲客戶端重新產生天賦樹資料。PoB 以 git submodule 引用，指向 fork [rockifanze/PathOfBuilding-PoE2](https://github.com/rockifanze/PathOfBuilding-PoE2) 的 `pob2ai` 分支：upstream dev 加上我們的修正（目前只有一個：Inspiring Ally 的 skillTypes 淺拷貝，見 `patches/0001-*`）。

```
AI (MCP client) ──stdio──► pob2ai/server.py (MCP tools)
                               │ JSON lines
                               ▼
                 N × LuaJIT ─ engine/worker.lua ─ PoB HeadlessWrapper (src/)
```

## 安裝（Windows）

```powershell
git submodule update --init --depth 1
winget install DEVCOM.LuaJIT
python scripts/setup_luajit.py          # 產生 tools/luajit-pob（見下方說明）
gh release download v0.2.4 -R zao/ooz -p "bun-0.2.4-x64-Release.zip" -D tools/ooz
Expand-Archive tools/ooz/bun-0.2.4-x64-Release.zip tools/ooz   # 只有 treegen 需要
uv sync
```

**為什麼需要 `setup_luajit.py`**：PoB 的 Lua 程式碼用了 `x += 1` 這種語法，只有 PoB 自帶、打過 patch 的 `runtime/lua51.dll` 能解析，但 PoB 沒有附 console 版的執行檔。這個腳本會複製標準的 `luajit.exe`，把它唯一用到的版本檢查符號 `luaJIT_version_2_1_<N>` 改成 PoB DLL 匯出的名稱（兩者長度相同，可以原地替換），並複製 PoB 的 runtime DLL 到同一個目錄。

## MCP server

```json
{ "mcpServers": { "pob2-ai": {
    "command": "uv", "args": ["--directory", "<pob2-ai 的路徑>", "run", "pob2ai-mcp"],
    "env": { "POB2AI_WORKERS": "4" } } } }
```

| Tool | 功能 |
|---|---|
| `load_build` / `new_build` / `export_build` | 讀入 XML、PoB code 或本機檔案；建立新 build；匯出 |
| `build_summary` / `get_stats` | PoB 計算出的數值 |
| `add_skill` / `equip_item` | 加入技能組（PoB 貼上格式）；裝備遊戲內複製的物品文字 |
| `compare_item` | 用 PoB 引擎（與 tooltip 比較相同的 `repSlotName/repItem` 路徑）比較候選裝備，列出每個可裝欄位的數值變化 |
| `suggest_nodes` | 依 PoB 計算結果排序未點的天賦節點（含整條路徑、每點收益） |
| `search_nodes` / `allocate_nodes` | 搜尋節點、自動找路徑點選或取消 |
| `list_planner_builds` / `load_planner_build` | 列出並匯入遊戲內 Build Planner 的 `.build` 檔（天賦、技能、裝備） |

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
- 這需要 fork 上的修正：upstream 的 Inspiring Ally 會把技能本身標成「會召喚同伴」，重用技能後「同伴在場時」的加成會被錯誤套用（之前看到的錯誤結果就是它）。可用 `scripts/check_skill_accel.py --build <檔案>` 在任何 build 上驗證。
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
