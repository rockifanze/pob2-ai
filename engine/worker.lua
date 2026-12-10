-- pob2-ai engine worker
--
-- Boots Path of Building (PoE2) headless and serves its calculation engine
-- over a line-delimited JSON protocol on stdin/stdout:
--   request : {"id": 1, "method": "stats", "params": {...}}\n
--   response: {"id": 1, "result": {...}}\n   or   {"id": 1, "error": "..."}\n
--
-- Must be started with the PoB `src` directory as the working directory
-- (PoB loads its modules by relative path). See pob2ai/engine.py.
--
-- stdout carries only protocol lines. Everything PoB prints goes to stderr.

local protoOut = io.stdout
local function log(...)
	local parts = { }
	for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
	io.stderr:write(table.concat(parts, "\t"), "\n")
end
print = log

local t0 = os.clock()
dofile("HeadlessWrapper.lua")
-- HeadlessWrapper defines ConPrintf via print on load; route it to stderr too.
function ConPrintf(fmt, ...) log(string.format(fmt, ...)) end
log(string.format("[worker] PoB booted in %.2fs", os.clock() - t0))

local json = require("dkjson")
local unpack = unpack or table.unpack

local function frame()
	runCallback("OnFrame")
end

local function rebuild()
	build.buildFlag = true
	frame()
end

local DEFAULT_STATS = {
	"FullDPS", "CombinedDPS", "TotalDPS", "TotalDot", "AverageDamage", "Speed",
	"CritChance", "CritMultiplier", "Life", "LifeUnreserved", "EnergyShield",
	"Mana", "Spirit", "Armour", "Evasion", "TotalEHP", "FireResist", "ColdResist",
	"LightningResist", "ChaosResist", "Str", "Dex", "Int",
}

local function pick(output, keys)
	local out = { }
	for _, k in ipairs(keys or DEFAULT_STATS) do
		local v = output[k]
		if type(v) == "number" or type(v) == "string" or type(v) == "boolean" then
			out[k] = v
		end
	end
	return out
end

local function diff(base, new, keys)
	local out = setmetatable({ }, { __jsontype = "object" })
	for _, k in ipairs(keys or DEFAULT_STATS) do
		local a, b = base[k], new[k]
		if type(a) == "number" and type(b) == "number" and a ~= b then
			out[k] = { before = a, after = b, delta = b - a,
				pct = a ~= 0 and (b - a) / math.abs(a) * 100 or nil }
		end
	end
	return out
end

local function powerStatEntry(name)
	for _, e in ipairs(data.powerStatList) do
		if e.stat == name then return e end
	end
	return nil
end

local function nodeInfo(node)
	return {
		id = node.id,
		name = node.dn,
		type = node.type,
		stats = node.sd,
		ascendancy = node.ascendancyName,
		pathDist = node.pathDist,
		allocated = node.alloc and true or false,
	}
end

local function hasRadiusJewels()
	for _, slot in pairs(build.itemsTab.sockets or { }) do
		local item = build.itemsTab.items[slot.selItemId]
		if item and item.jewelRadiusIndex then return true end
	end
	return false
end

-- Mods that initEnv reads while it builds skills and weapon state, i.e. the
-- work `accelerate.skills` skips (from CalcSetup.lua's skill section and
-- CalcActiveSkill.lua). A node carrying any of them takes the exact path.
local SKILL_BUILD_MODS = { }
for name in ([[ExtraSkill ExtraSupport ExtraSkillMod ExtraSkillStat ExtraMinionSkill
	ExtraEmpowerMod EnableSkill DisableSkill GemProperty GroupProperty SocketProperty SkillData
	UseFacebreakerItemDamage UseHollowPalmDamage CanAttackAsOneHandMaceUnarmed GiantsBlood
	InstrumentsOfPower LordOfTheWilds CanNotUseHelm AdditionalRingSlot SocketRunesOnCharacter
	GrantedPassive GrantedAscendancyNode PassiveSkillHasNoEffect PassiveSkillHasOtherEffect
	AllocatedPassiveSkillHasNoEffect NodeModifier]]):gmatch("%a+") do
	SKILL_BUILD_MODS[name] = true
end

local skillSafeCache = setmetatable({ }, { __mode = "k" })
local function skillSafe(node)
	local v = skillSafeCache[node]
	if v == nil then
		v = node.type ~= "Keystone" and node.type ~= "Socket" and not node.ascendancyName
		for _, mod in ipairs(v and node.modList or { }) do
			if SKILL_BUILD_MODS[mod.name] then v = false; break end
		end
		skillSafeCache[node] = v
	end
	return v
end

-- Calc options for the node loop. `nodeAlloc` can never be accelerated:
-- allocating nodes is what is being measured. `skills` (rebuilding every
-- active skill: about half of each calc on real builds) is reused only when
-- every added node is skill-safe; otherwise this returns nil = exact path.
-- Requires the CalcOffence Inspiring Ally fix (fork branch pob2ai): without
-- it a reused skill stays tagged CreatesCompanion (up to 2.6% wrong).
-- Verify on a build with scripts/check_skill_accel.py or bench_tree.py.
local function nodeFastOptions(stat)
	local opts = {
		requirementsGems = true,
		-- Item caches include radius-jewel node lists that depend on allocation.
		requirementsItems = not hasRadiusJewels(),
		skills = true,
		skipEHP = stat ~= "TotalEHP" and stat ~= "SecondMinimalMaximumHitTaken",
	}
	return function(nodeSet)
		for n in pairs(nodeSet) do
			if not skillSafe(n) then return nil end
		end
		return opts
	end
end

-------------------------------------------------------------------------------
local M = { }

function M.ping()
	return { ok = true, treeVersion = build.spec.treeVersion, pob = launch.versionNumber }
end

function M.new_build(p)
	newBuild()
	if p.class then
		local class = build.spec.tree.classNameMap[p.class]
		if not class then return nil, "unknown class: " .. tostring(p.class) end
		build.spec:SelectClass(class)
		if p.ascendancy then
			local asc = build.spec.tree.ascendNameMap[p.ascendancy]
			if not asc then return nil, "unknown ascendancy: " .. tostring(p.ascendancy) end
			build.spec:SelectAscendClass(asc.ascendClassId)
		end
	end
	if p.level then
		build.characterLevel = p.level
		build.characterLevelAutoMode = false
		if build.configTab and build.configTab.input then
			build.configTab.input.characterLevel = p.level
		end
	end
	build.spec:BuildAllDependsAndPaths()
	rebuild()
	return M.summary()
end

local function decodeCode(code)
	local raw = common.base64.decode((code:gsub("-", "+"):gsub("_", "/")))
	return raw and Inflate(raw)
end

function M.load_build(p)
	local xml = p.xml
	if not xml and p.code then xml = decodeCode(p.code) end
	if not xml and p.path then
		local f = io.open(p.path, "rb")
		if not f then return nil, "cannot open " .. p.path end
		xml = f:read("*a"); f:close()
	end
	if not xml then return nil, "need xml, code or path" end
	loadBuildFromXML(xml, p.name or "pob2-ai")
	rebuild()
	return M.summary()
end

-------------------------------------------------------------------------------
-- In-game Build Planner (.build) import: the reverse of PoB's own
-- Modules/BuildExportPoE2.lua. Format notes:
--   ascendancy          internal id, e.g. "Monk2"
--   passives[]          { id = PassiveSkills.Id (tree node stringId), weapon_set }
--   skills[]            { id = gem gameId, additional_text = "Level 20, 20% Quality",
--                         support_skills = { gameId | { id, additional_text } } }
--   inventory_slots[]   { inventory_id, slot_x, additional_text = Custom Text markup }

local MARKUP_RARITY = {
	["255,255,119"] = "RARE", ["136,136,255"] = "MAGIC",
	["175,96,37"] = "UNIQUE", ["200,200,200"] = "NORMAL", ["96,192,96"] = "RELIC",
}
-- Mod colours BuildExportPoE2 writes (via itemLib.formatModLine):
--   CRAFTED/ENCHANTED B8DAF1 -> rune/enchant, FRACTURED A29160, MAGIC 8888FF -> other
local MARKUP_MOD = { ["184,218,241"] = "enchant", ["162,145,96"] = "fractured" }

local function gemByGameId(id)
	local variants = data.gemsByGameId[id] or data.gemsByGameId[(id:gsub("/Gem/", "/Gems/"))]
	if not variants then return nil end
	local best
	for variantId, gem in pairs(variants) do
		if not best or variantId < best[1] then best = { variantId, gem } end
	end
	return best and best[2]
end

local function parseGemText(text)
	text = text or ""
	return tonumber(text:match("Level (%d+)")), tonumber(text:match("(%d+)%% Quality"))
end

-- Custom Text markup -> PoB item text. Returns raw text, or nil and a reason.
local function markupItem(markup)
	local rgb, names, body = markup:match("^<rgb%(([%d, ]+)%)>{<b>{(.-)}}(.*)$")
	if not rgb then return nil, "no item header" end
	rgb = rgb:gsub("%s", "")
	local rarity = MARKUP_RARITY[rgb]
	if not rarity then return nil, "unknown rarity colour " .. rgb end
	local lines = { "Rarity: " .. rarity }
	for line in names:gmatch("[^\n]+") do lines[#lines + 1] = line end
	local implicit, explicit = { }, { }
	for col, text in body:gmatch("<rgb%(([%d, ]+)%)>{(.-)}%s*\n?") do
		local kind = MARKUP_MOD[col:gsub("%s", "")]
		if kind == "enchant" then
			implicit[#implicit + 1] = "{enchant}" .. text
		elseif kind == "fractured" then
			explicit[#explicit + 1] = "{fractured}" .. text
		else
			explicit[#explicit + 1] = text
		end
	end
	lines[#lines + 1] = "Implicits: " .. #implicit
	for _, l in ipairs(implicit) do lines[#lines + 1] = l end
	for _, l in ipairs(explicit) do lines[#lines + 1] = l end
	return table.concat(lines, "\n")
end

local function chooseMainSkill(prefer)
	local groups = build.skillsTab.socketGroupList
	if prefer then
		local want = prefer:lower()
		for i, g in ipairs(groups) do
			if (g.displayLabel or ""):lower():find(want, 1, true) then return i, "requested" end
		end
	end
	-- Evaluate each group as the main skill with PoB and keep the highest.
	local bestIndex, bestDps = 1, -1
	for i in ipairs(groups) do
		build.mainSocketGroup = i
		rebuild()
		local out = build.calcsTab.mainOutput
		local dps = math.max(out.FullDPS or 0, out.CombinedDPS or 0)
		if dps > bestDps then bestIndex, bestDps = i, dps end
	end
	return bestIndex, "highest CombinedDPS"
end

function M.load_buildplanner(p)
	local text = p.text
	if not text then
		local f = io.open(p.path, "rb")
		if not f then return nil, "cannot open " .. tostring(p.path) end
		text = f:read("*a"); f:close()
	end
	local bp, _, perr = json.decode(text)
	if type(bp) ~= "table" then return nil, "not a .build JSON file: " .. tostring(perr) end
	local report = { missingPassives = { }, missingGems = { }, unresolvedItems = { },
		items = setmetatable({ }, { __jsontype = "object" }) }

	newBuild()
	local spec = build.spec
	local byStringId = { }
	for id, node in pairs(spec.nodes) do
		if node.stringId then byStringId[node.stringId] = id end
	end
	local hashes, weaponSets = { }, { }
	for _, entry in ipairs(bp.passives or { }) do
		local id = byStringId[entry.id]
		if id then
			hashes[#hashes + 1] = id
			weaponSets[id] = entry.weapon_set or 0
		else
			report.missingPassives[#report.missingPassives + 1] = entry.id
		end
	end
	if not bp.ascendancy or not spec.tree.internalAscendNameMap[bp.ascendancy] then
		return nil, "unknown ascendancy " .. tostring(bp.ascendancy)
	end
	spec:ImportFromNodeList(bp.ascendancy, nil, nil, 0, hashes, weaponSets, { }, { })

	local slotByKey = { }
	for slotName, m in pairs(data.buildFileInventorySlotMap) do
		slotByKey[m.id .. "#" .. m.slot_x] = slotName
	end
	for _, inv in ipairs(bp.inventory_slots or { }) do
		local slotName = slotByKey[inv.inventory_id .. "#" .. (inv.slot_x or 0)]
		local raw, why = markupItem(inv.additional_text or "")
		local item = raw and new("Item"):Item(raw)
		if not slotName then
			why = "unknown inventory slot " .. inv.inventory_id .. "/" .. tostring(inv.slot_x)
		elseif item and not item.base then
			why = "base type not recognised"
		end
		if slotName and item and item.base then
			item:NormaliseQuality()
			build.itemsTab:AddItem(item, true)
			build.itemsTab.slots[slotName]:SetSelItemId(item.id)
			report.items[slotName] = item.name
		else
			report.unresolvedItems[#report.unresolvedItems + 1] = {
				slot = slotName or inv.inventory_id, reason = why, text = raw }
		end
	end
	build.itemsTab:PopulateSlots()

	-- The planner can repeat identical skill entries; in PoB a repeated group
	-- would apply its buffs/auras again, so keep the first of each.
	local seenSkill, duplicates = { }, 0
	for _, s in ipairs(bp.skills or { }) do
		local key = { s.id, s.additional_text or "" }
		for _, sup in ipairs(s.support_skills or { }) do
			key[#key + 1] = type(sup) == "table" and (sup.id .. "|" .. (sup.additional_text or "")) or sup
		end
		key = table.concat(key, "|")
		local active = gemByGameId(s.id)
		if seenSkill[key] and not p.keep_duplicate_skills then
			duplicates = duplicates + 1
		elseif not active then
			report.missingGems[#report.missingGems + 1] = s.id
		else
			local level, quality = parseGemText(s.additional_text)
			local group = { label = "", enabled = true, gemList = { } }
			local function add(gem, lvl, q)
				group.gemList[#group.gemList + 1] = {
					nameSpec = gem.name, gemId = gem.id, level = lvl, quality = q or 0,
					enabled = true, count = 1, enableGlobal1 = true, enableGlobal2 = true }
			end
			add(active, level or active.naturalMaxLevel or 20, quality)
			for _, sup in ipairs(s.support_skills or { }) do
				local sid = type(sup) == "table" and sup.id or sup
				local gem = gemByGameId(sid)
				if gem then
					local l, q = parseGemText(type(sup) == "table" and sup.additional_text or nil)
					add(gem, l or 1, q)
				else
					report.missingGems[#report.missingGems + 1] = sid
				end
			end
			build.skillsTab.socketGroupList[#build.skillsTab.socketGroupList + 1] = group
			build.skillsTab:ProcessSocketGroup(group)
			seenSkill[key] = true
		end
	end
	report.duplicateSkillsSkipped = duplicates

	if p.level then
		build.characterLevel = p.level
		build.characterLevelAutoMode = false
	end
	rebuild()
	local t = os.clock()
	local mainIndex, why = chooseMainSkill(p.main_skill)
	report.mainSkillSeconds = os.clock() - t
	build.mainSocketGroup = mainIndex
	rebuild()

	local summary = M.summary()
	report.mainSkill = { index = mainIndex, label = build.skillsTab.socketGroupList[mainIndex].displayLabel, chosenBy = why }
	report.passivesImported = #hashes
	report.passivesInFile = #(bp.passives or { })
	summary.import = report
	return summary
end

function M.get_build(p)
	local xml = build:SaveDB("code")
	if p.format == "code" then
		return { code = (common.base64.encode(Deflate(xml)):gsub("+", "-"):gsub("/", "_")) }
	end
	return { xml = xml }
end

function M.summary()
	local spec = build.spec
	local used, asc = spec:CountAllocNodes()
	local skills = { }
	for i, group in ipairs(build.skillsTab.socketGroupList) do
		skills[#skills + 1] = { index = i, label = group.displayLabel, main = i == build.mainSocketGroup }
	end
	local items = { }
	for name, slot in pairs(build.itemsTab.slots) do
		local item = build.itemsTab.items[slot.selItemId]
		if item then items[name] = item.name end
	end
	setmetatable(items, { __jsontype = "object" })
	return {
		class = spec.curClassName, ascendancy = spec.curAscendClassName,
		level = build.characterLevel, treeVersion = spec.treeVersion,
		pointsUsed = used, ascendancyPointsUsed = asc,
		skills = skills, items = items,
		stats = pick(build.calcsTab.mainOutput),
	}
end

function M.stats(p)
	return pick(build.calcsTab.mainOutput, p.keys)
end

function M.paste_skill(p)
	build.skillsTab:PasteSocketGroup(p.text)
	if p.main then build.mainSocketGroup = #build.skillsTab.socketGroupList end
	rebuild()
	return M.summary()
end

local function makeItem(raw)
	local item = new("Item"):Item(raw)
	if not item.base then return nil, "item text not recognised (unknown base type?)" end
	item:NormaliseQuality()
	item:BuildModList()
	return item
end

function M.equip_item(p)
	build.itemsTab:CreateDisplayItemFromRaw(p.raw, true)
	if not build.itemsTab.displayItem then return nil, "item text not recognised" end
	build.itemsTab:AddDisplayItem()
	rebuild()
	return M.summary()
end

-- Compare a candidate item against what is equipped, using PoB's own
-- replace-slot override (the same path as the item tooltip comparison).
function M.compare_item(p)
	local item, err = makeItem(p.raw)
	if not item then return nil, err end
	local calcFunc, base = build.calcsTab:GetMiscCalculator()
	local slots = { }
	if p.slot then
		slots[1] = p.slot
	else
		for name, slot in pairs(build.itemsTab.slots) do
			if not slot.inactive and build.itemsTab:IsItemValidForSlot(item, name) then
				slots[#slots + 1] = name
			end
		end
		table.sort(slots)
	end
	local results = { }
	for _, slotName in ipairs(slots) do
		local slot = build.itemsTab.slots[slotName]
		local current = slot and build.itemsTab.items[slot.selItemId]
		local output = calcFunc({ repSlotName = slotName, repItem = item }, true)
		results[#results + 1] = {
			slot = slotName,
			replaces = current and current.name or nil,
			changes = diff(base, output, p.keys),
		}
	end
	return { item = item.name, results = results }
end

function M.alloc_nodes(p)
	for _, id in ipairs(p.ids or { }) do
		local node = build.spec.nodes[id]
		if not node then return nil, "unknown node " .. tostring(id) end
		if p.dealloc then
			if node.alloc then build.spec:DeallocNode(node) end
		elseif not node.alloc then
			build.spec:AllocNode(node)
		end
	end
	build.spec:AddUndoState()
	rebuild()
	return M.summary()
end

function M.search_nodes(p)
	local q = (p.query or ""):lower()
	local out = { }
	for _, node in pairs(build.spec.nodes) do
		if (not p.type or node.type == p.type) and node.dn then
			local hay = node.dn:lower() .. "\n" .. table.concat(node.sd or { }, "\n"):lower()
			if hay:find(q, 1, true) then
				out[#out + 1] = nodeInfo(node)
				if #out >= (p.limit or 50) then break end
			end
		end
	end
	return out
end

-- Rank unallocated nodes by the gain they give. A trimmed, stand-alone
-- version of CalcsTab:PowerBuilder that:
--   * looks only at nodes within `max_depth` points of the current tree,
--   * dedups identical nodes by modKey, like PowerBuilder does,
--   * uses the exact calc path by default; "fast" opts into PoB's accelerated one,
--   * ranks by gain per point spent on the whole path.
function M.node_power(p)
	local stat = p.stat or "CombinedDPS"
	local entry = powerStatEntry(stat)
	if not entry then return nil, "unknown stat " .. stat end
	local useFull = stat == "FullDPS"
	local maxDepth = p.max_depth or 6
	local mode = p.mode or "exact"
	local fastFor = mode == "fast" and nodeFastOptions(stat) or function() return nil end
	local calcFunc, base = build.calcsTab:GetMiscCalculator()
	local fastCalls = 0
	local function calc(nodeSet)
		local opts = fastFor(nodeSet)
		if opts then fastCalls = fastCalls + 1 end
		return calcFunc({ addNodes = nodeSet }, useFull, opts)
	end
	local baseValue = data.powerStatList.GetFromOutput(base, entry)
	local granted = build.calcsTab.mainEnv.grantedPassives

	local candidates = { }
	for id, node in pairs(build.spec.nodes) do
		if not node.alloc and node.path and node.modKey ~= "" and not granted[id]
			and (node.pathDist or 1000) <= maxDepth
			and (p.include_ascendancy or not node.ascendancyName)
			and (not p.types or p.types[node.type]) then
			candidates[#candidates + 1] = node
		end
	end
	-- Deterministic order, then keep this worker's shard (see WorkerPool).
	table.sort(candidates, function(a, b) return a.id < b.id end)
	if p.shards and p.shards > 1 then
		local mine = { }
		for i, node in ipairs(candidates) do
			if (i - 1) % p.shards == p.shard then mine[#mine + 1] = node end
		end
		candidates = mine
	end

	local start = os.clock()
	-- Identical modKeys share one calculation, except that radius jewels change
	-- nodes by position: the key also names every radius jewel reaching the node
	-- (same fix as upstream PathOfBuilding#10575). `p.no_cache` disables sharing.
	local radiusNodeSets = { }
	for i, rad in ipairs(build.calcsTab.mainEnv.radiusJewelList or { }) do
		radiusNodeSets[i] = rad.nodes
	end
	local function cacheKey(node)
		local key = node.modKey
		for i = 1, #radiusNodeSets do
			if radiusNodeSets[i][node.id] then key = key .. "|radius" .. i end
		end
		return key
	end
	local cache, calls = { }, 0
	local results = { }
	for _, node in ipairs(candidates) do
		local ck = not p.no_cache and cacheKey(node) or nil
		local single = ck and cache[ck]
		if not single then
			local out = calc({ [node] = true })
			single = data.powerStatList.GetFromOutput(out, entry) - baseValue
			if ck then cache[ck] = single end
			calls = calls + 1
		end
		local pathGain = single
		if node.pathDist > 1 then
			local pathNodes = { }
			for _, n in pairs(node.path) do pathNodes[n] = true end
			local out = calc(pathNodes)
			pathGain = data.powerStatList.GetFromOutput(out, entry) - baseValue
			calls = calls + 1
		end
		results[#results + 1] = {
			node = nodeInfo(node), gain = single, pathGain = pathGain,
			perPoint = pathGain / node.pathDist,
		}
	end
	local key = p.sort or "perPoint"
	table.sort(results, function(a, b) return a[key] > b[key] end)
	local top = { }
	for i = 1, math.min(p.top or 20, #results) do top[i] = results[i] end
	return {
		stat = stat, base = baseValue, mode = mode, candidates = #candidates,
		calcCalls = calls, fastCalls = fastCalls, seconds = os.clock() - start,
		top = top, all = p.all and results or nil,
	}
end

-- Time PoB's own PowerBuilder (the heat-map pass the GUI runs), headless and
-- without the GUI's 100 ms-per-frame time slicing.
function M.bench_power_builder(p)
	local calcsTab = build.calcsTab
	calcsTab.powerStat = p.stat and powerStatEntry(p.stat) or nil
	calcsTab.nodePowerMaxDepth = p.max_depth
	local start = os.clock()
	calcsTab:PowerBuilder()
	return { seconds = os.clock() - start, stat = p.stat or "Offence/Defence" }
end

function M.eval(p)
	-- Development escape hatch: run Lua inside the worker. Only reachable over
	-- the local stdio pipe of a process we started.
	local fn, err = loadstring(p.code)
	if not fn then return nil, err end
	local result = fn()  -- first value only; a second would read as an error
	return result
end

-------------------------------------------------------------------------------
local function respond(msg)
	local ok, text = pcall(json.encode, msg)
	if not ok then text = json.encode({ id = msg.id, error = "encode failed: " .. tostring(text) }) end
	protoOut:write(text, "\n")
	protoOut:flush()
end

respond({ id = 0, result = { ready = true, treeVersion = build.spec.treeVersion } })

for line in io.stdin:lines() do
	if line:match("%S") then
		local req, _, perr = json.decode(line)
		if not req then
			respond({ id = json.null, error = "bad json: " .. tostring(perr) })
		else
			local handler = M[req.method]
			if not handler then
				respond({ id = req.id, error = "unknown method " .. tostring(req.method) })
			else
				local ok, result, err = xpcall(function() return handler(req.params or { }) end, debug.traceback)
				if not ok then
					respond({ id = req.id, error = tostring(result) })
				elseif err then
					respond({ id = req.id, error = tostring(err) })
				else
					respond({ id = req.id, result = result == nil and json.null or result })
				end
			end
		end
	end
end
