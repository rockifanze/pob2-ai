# pob2-ai

讓 AI 直接呼叫 Path of Building (PoE2) 內部的計算引擎：裝備比較、天賦建議，以及從遊戲客戶端重新產生天賦樹資料。PoB 以 git submodule 引用，**不修改 upstream 任何檔案**。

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

## 天賦樹效能

```
python scripts/bench_tree.py [--build x.xml | --code <code>] [--workers N]
```

合成 build（Sorceress，80 點，Fireball）的實測結果：

| 計算方式 | 時間 |
|---|---|
| PoB `PowerBuilder` 熱力圖，CombinedDPS，全樹（不含 GUI 每格 100ms 分段的額外延遲） | 8.77s |
| 同上，限制 depth ≤ 6 | 1.38s |
| pob2-ai `node_power` exact，depth ≤ 6 | **0.54s** |

- 主要原因：PoB 會對整棵樹每個節點都做完整計算，還會額外計算已點節點的移除收益。`node_power` 只計算 `max_depth` 內可到達的節點，並以 modKey 去除重複。
- PoB 的加速路徑（`fastCalcOptions`）在節點迴圈中**沒有變快**，所以預設不用（`mode="fast"` 可手動開啟；benchmark 會驗證兩者結果一致）。
- 多 worker 平行：在這個輕量 build 上效益不大（單次計算 4ms）；終局 build 單次計算重得多，需要用真實 build 實測。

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
