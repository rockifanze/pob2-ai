# AI 協作設計

目標：AI 用對話幫玩家診斷、規劃、優化 build。所有數字都來自 PoB 引擎，AI 本身不自己算數值。

## 參考對象

### Solved Exile（app.solvedexile.com）
- **原始碼不公開**。網站沒有程式庫連結，`/licenses` 只列出第三方元件：PoB（列為「遊戲資料」，MIT）、PobTools-zh、字型。作者沒有具名。GitHub 上唯一相關的開源專案是 badhex/OverExile（遊戲內 overlay，MIT），不是網站本身。
- 計算引擎是自寫的 Rust（網站說「一個 build 約 1ms」），不是 PoB 的 Lua。
- 我們不能、也不應該複製它的程式碼或介面，只參考它有哪些功能。
- 從前端 bundle 的介面字串看到的功能如下。

| 功能 | Solved Exile | pob2-ai 現況 |
|---|---|---|
| 天賦樹、技能、裝備、設定、計算 | 有 | 有（PoB 引擎） |
| Node Power 熱力圖 | 有（不支援 timeless jewel） | 有，`suggest_nodes`，8 worker + 加速 |
| 計算拆解（damage ladder / calculation trace） | 有 | **沒有** |
| 兩個 build、loadout、武器組並排比較，可分享比較連結 | 有 | 只有單件裝備比較 |
| Loadouts（升級、刷圖、打王放在同一個 build） | 有 | **沒有** |
| 製作：工作台、從底材做裝、星團珠寶 | 有 | **沒有** |
| Timeless jewel 搜尋 | 有 | **沒有** |
| 攻略：分等級階段、每階段筆記，可匯出遊戲內攻略 | 有 | 只能匯入遊戲內 `.build` |
| 從帳號同步角色（OAuth） | 有 | **沒有** |
| PoB 代碼與分享連結匯入匯出、PTR 版本 | 有 | PoB 代碼有；PTR 靠 treegen 從客戶端產生 |
| AI 協作 | **沒有** | 這是我們的重點 |

### pob4agents（github.com/Path-of-Agents/pob4agents，GPL-3.0）
- 方向和我們最接近：讓 agent 跑真的 PoB 計算，並查 PoEDB、Wiki、市集。
- 使用方式是 CLI 加 Skill，支援 poe.ninja、官網角色、pobb.in 匯入，以及市集搜尋。
- 授權是 GPL-3.0，所以**不能**把它的程式碼搬進我們的專案，只參考做法。
- 我們的差異：
  - 天賦計算快（平行 worker 加技能重用）
  - 從遊戲客戶端產生天賦樹資料
  - 遊戲內 `.build` 雙向轉換
  - 用 MCP 讓任何 agent 直接呼叫

## 設計原則

1. **AI 給的每個數字都要來自引擎呼叫**：建議一律附上「改動前、改動後、差值」。
2. **先在沙盒試，不直接改 build**：AI 先在分支上試改，比較結果，使用者同意才套用。
3. **能解釋原因**：AI 要能說出「這 +12% 是哪些來源造成的」。這需要計算拆解。
4. **假設要攤開來看**：設定頁有預設為真的條件（例如 `companionInPresence`）。AI 要列出 build 依賴哪些假設，並說明拿掉某個假設會掉多少。
5. **用目標描述，不用單一數字**：例如「DPS 最大化，但 EHP 不能低於 X、抗性要滿」，而不是只看 CombinedDPS。
6. **誠實標示做不到的部分**：PoB 不支援的詞條、timeless jewel、`.build` 缺少的資料都要明說，不能默默忽略。

## 工具設計（MCP）

### 第一階段：沙盒與解釋（讓 AI 能推理）——已完成
- `snapshot(name)`、`restore(name)`、`list_snapshots()`
  - 在 worker 內存 build XML（每個 worker 都要廣播），試改後可以回復。
- `diff_builds(a, b, keys?)`
  - 比較兩個 snapshot（或 loadout）的數值、天賦、裝備、技能差異。
  - 對應 Solved Exile 的 Compare。
- `explain_stat(stat, skill?)`
  - 用 PoB 的 breakdown（`calcsTab` 的 mod 來源），列出主要加成來源和各自的貢獻。
  - 對應 damage ladder。
- `audit_config()`
  - 列出啟用中的條件與假設，並逐一計算「關掉它」的影響。

### 第二階段：規劃（讓 AI 能優化）——`plan_tree`、`respec_candidates` 已完成
- `plan_tree(points, objective, constraints)`
  - 用 node power 貪婪演算法一次加一步。
  - objective 是 stat 的加權組合，constraints 是 stat 下限（EHP、抗性、屬性需求）。
  - 回傳逐步路徑和每一步的增益。
- `respec_candidates(stat)`
  - 對已點節點計算「拿掉的損失」，找出最便宜可以拿掉的點。
  - 和 `plan_tree` 搭配，就是「重點 N 點」的建議。
- `upgrade_slots(objective)`
  - 對每個裝備欄位估算「各類詞條 +1 單位」的價值，得出 stat weights。
  - 這組權重可以拿來產生市集搜尋條件（之後做）。
- `craft_item(base, mods)`
  - 用 PoB 的 base 和 mod 資料組出合法的物品，再交給 `compare_item`。

### 第三階段：loadout 與攻略
- `loadouts`：建立和切換 loadout（PoB 已有 tree spec、item set、skill set）。
- `level_stages(levels)`：依等級把天賦樹裁成可用點數，產出升級階段。
- `export_planner_build(path)`：把 build 寫回遊戲內 `.build`，讓 AI 規劃的天賦直接出現在遊戲裡。

### 暫不做
- 帳號 OAuth 同步需要向 GGG 申請 API 應用程式，等核心功能穩定再評估。
- 市集即時搜尋：先只產生搜尋條件，不自動查價。

## AI 工作流程範例

1. **診斷**：`load_*` → `build_summary` → `audit_config` → `explain_stat`。輸出「這個 build 的傷害來自哪裡、哪些假設最脆弱」。
2. **優化**：`snapshot("before")` → `plan_tree` / `respec_candidates` / `upgrade_slots` → 套用 → `diff_builds("before", current)`。以表格列出每項建議的實際增益，使用者確認後保留，否則 `restore`。
3. **輸出**：`export_build`（PoB 代碼），或 `export_planner_build`（遊戲內規劃器）。
