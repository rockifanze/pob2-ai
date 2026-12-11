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

-- HeadlessWrapper's Deflate/Inflate are stubs that return "" (the GUI gets
-- them from SimpleGraphic). PoB codes are zlib streams; use PoB's zlib1.dll.
do
	local ffi = require("ffi")
	ffi.cdef[[
		unsigned long compressBound(unsigned long sourceLen);
		int compress2(uint8_t *dest, unsigned long *destLen, const uint8_t *source, unsigned long sourceLen, int level);
		int uncompress(uint8_t *dest, unsigned long *destLen, const uint8_t *source, unsigned long sourceLen);
	]]
	local z = ffi.load("zlib1")
	function Deflate(data)
		local len = ffi.new("unsigned long[1]", z.compressBound(#data))
		local buf = ffi.new("uint8_t[?]", len[0])
		local rc = z.compress2(buf, len, data, #data, 9)
		if rc ~= 0 then return nil, "zlib compress2 error " .. rc end
		return ffi.string(buf, len[0])
	end
	function Inflate(data)
		local size = math.max(#data * 8, 65536)
		for _ = 1, 12 do
			local len = ffi.new("unsigned long[1]", size)
			local buf = ffi.new("uint8_t[?]", size)
			local rc = z.uncompress(buf, len, data, #data)
			if rc == 0 then return ffi.string(buf, len[0]) end
			if rc ~= -5 then return nil, "zlib uncompress error " .. rc end -- -5 = Z_BUF_ERROR
			size = size * 4
		end
		return nil, "inflated data too large"
	end
end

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
	if p.recalc == false then
		-- Tree only: paths are rebuilt by AllocNode, but the GUI-level rebuild
		-- (global cache wipe + all outputs, ~1 s on big builds) is skipped.
		-- Misc calculators still compute from the new allocation. Call
		-- `recalculate` before reading summary/stats/snapshots.
		return { allocated = true }
	end
	rebuild()
	return M.summary()
end

function M.recalculate()
	rebuild()
	return M.summary()
end

function M.node_info(p)
	local out = { }
	for _, id in ipairs(p.ids or { }) do
		local node = build.spec.nodes[id]
		if not node then return nil, "unknown node " .. tostring(id) end
		out[#out + 1] = nodeInfo(node)
	end
	return out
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

-- Multi-stat evaluation of passive changes, the building block for planning
-- (pob2ai/planner.py). kind = "add": every reachable unallocated node with
-- its whole path; kind = "remove": every allocated node together with the
-- nodes that would be cut off with it (node.depends), as PoB's respec does.
-- Returns, per set, the value of each key after the change. Shardable.
local EHP_KEYS = { TotalEHP = true, SecondMinimalMaximumHitTaken = true }

function M.eval_sets(p)
	local keys = p.keys or { "CombinedDPS" }
	local useFull, needEHP = false, false
	for _, k in ipairs(keys) do
		if k == "FullDPS" then useFull = true end
		if EHP_KEYS[k] then needEHP = true end
	end
	local kind = p.kind or "add"
	local maxDepth = p.max_depth or 6
	local maxPoints = p.max_points or 1e9
	local fastFor = function() return nil end
	if (p.mode or "fast") == "fast" then
		fastFor = nodeFastOptions(needEHP and "TotalEHP" or "CombinedDPS")
	end
	-- A fresh calculator: the one CalcsTab caches dates from the last full
	-- rebuild, so after alloc_nodes(recalc=false) its base would be stale.
	local calcFunc, base = build.calcsTab.calcs.getMiscCalculator(build)
	local granted = build.calcsTab.mainEnv.grantedPassives
	local spec = build.spec

	local sets = { }
	if kind == "add" then
		for id, node in pairs(spec.nodes) do
			if not node.alloc and node.path and node.modKey ~= "" and not granted[id]
				and (node.pathDist or 1000) <= math.min(maxDepth, maxPoints)
				and (p.include_ascendancy or not node.ascendancyName) then
				local set = { }
				for _, n in pairs(node.path) do set[n] = true end
				sets[#sets + 1] = { node = node, set = set, points = node.pathDist }
			end
		end
	elseif kind == "remove" then
		for id, node in pairs(spec.allocNodes) do
			if node.type ~= "ClassStart" and node.type ~= "AscendClassStart" and not granted[id]
				and (p.include_ascendancy or not node.ascendancyName) then
				local set, points = { [node] = true }, 1
				for _, dep in ipairs(node.depends or { }) do
					if dep ~= node and not set[dep] then set[dep] = true; points = points + 1 end
				end
				sets[#sets + 1] = { node = node, set = set, points = points }
			end
		end
	else
		return nil, "kind must be add or remove"
	end
	table.sort(sets, function(a, b) return a.node.id < b.node.id end)
	if p.shards and p.shards > 1 then
		local mine = { }
		for i, s in ipairs(sets) do
			if (i - 1) % p.shards == p.shard then mine[#mine + 1] = s end
		end
		sets = mine
	end

	local start, fastCalls = os.clock(), 0
	local rows = { }
	for _, s in ipairs(sets) do
		local opts = fastFor(s.set)
		if opts then fastCalls = fastCalls + 1 end
		local out = calcFunc(kind == "add" and { addNodes = s.set } or { removeNodes = s.set }, useFull, opts)
		local values = setmetatable({ }, { __jsontype = "object" })
		for _, k in ipairs(keys) do values[k] = tonumber(out[k]) or 0 end
		local names = { }
		for n in pairs(s.set) do if n ~= s.node then names[#names + 1] = n.dn end end
		table.sort(names)
		rows[#rows + 1] = { node = nodeInfo(s.node), points = s.points, values = values, alsoChanges = names }
	end
	local baseValues = setmetatable({ }, { __jsontype = "object" })
	for _, k in ipairs(keys) do baseValues[k] = tonumber(base[k]) or 0 end
	return { kind = kind, base = baseValues, rows = rows, calcCalls = #sets, fastCalls = fastCalls,
		seconds = os.clock() - start }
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

-------------------------------------------------------------------------------
-- Sandbox: named snapshots of the whole build, and structured diffs between
-- them. "current" always means the live build.

local snapshots = { }

local function numericOutput(output)
	local out = { }
	for k, v in pairs(output) do
		if type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge then out[k] = v end
	end
	return out
end

local function profile()
	local nodes = { }
	for id, node in pairs(build.spec.allocNodes) do
		if node.type ~= "ClassStart" and node.type ~= "AscendClassStart" then nodes[id] = node.dn or tostring(id) end
	end
	local items = { }
	for name, slot in pairs(build.itemsTab.slots) do
		local item = build.itemsTab.items[slot.selItemId]
		if item and not slot.inactive then items[name] = { name = item.name, raw = item:BuildRaw() } end
	end
	local skills = { }
	for _, group in ipairs(build.skillsTab.socketGroupList) do
		local gems = { }
		for _, gem in ipairs(group.gemList or { }) do
			gems[#gems + 1] = (gem.nameSpec or "?") .. " " .. tostring(gem.level) .. "/" .. tostring(gem.quality)
				.. (gem.enabled == false and " (disabled)" or "")
		end
		skills[#skills + 1] = (group.enabled == false and "[disabled] " or "") .. table.concat(gems, " + ")
	end
	local config = { }
	for k, v in pairs(build.configTab.configSets[build.configTab.activeConfigSetId].input) do config[k] = v end
	local main = build.skillsTab.socketGroupList[build.mainSocketGroup]
	return {
		level = build.characterLevel,
		ascendancy = build.spec.curAscendClassName,
		mainSkill = main and main.displayLabel,
		stats = numericOutput(build.calcsTab.mainOutput),
		nodes = nodes, items = items, skills = skills, config = config,
	}
end

local function getProfile(name)
	if name == nil or name == "current" then return profile() end
	local snap = snapshots[name]
	return snap and snap.profile, (not snap) and ("no snapshot named " .. tostring(name)) or nil
end

function M.snapshot(p)
	local name = p.name or "snapshot"
	if name == "current" then return nil, "'current' is reserved for the live build" end
	snapshots[name] = { xml = build:SaveDB("code"), profile = profile(), at = os.time() }
	return M.list_snapshots()
end

function M.restore(p)
	local snap = snapshots[p.name or ""]
	if not snap then return nil, "no snapshot named " .. tostring(p.name) end
	loadBuildFromXML(snap.xml, "pob2-ai")
	rebuild()
	return M.summary()
end

function M.list_snapshots()
	local out = { }
	for name, snap in pairs(snapshots) do
		out[#out + 1] = { name = name, at = snap.at, mainSkill = snap.profile.mainSkill,
			points = (function() local n = 0 for _ in pairs(snap.profile.nodes) do n = n + 1 end return n end)() }
	end
	table.sort(out, function(a, b) return a.at < b.at or (a.at == b.at and a.name < b.name) end)
	return out
end

local function setDiff(a, b)
	local added, removed = { }, { }
	for k, v in pairs(b) do if a[k] == nil then added[#added + 1] = v end end
	for k, v in pairs(a) do if b[k] == nil then removed[#removed + 1] = v end end
	table.sort(added); table.sort(removed)
	return added, removed
end

-- keys: list of output keys, or "all" for every numeric output that changed.
function M.diff_builds(p)
	local a, ea = getProfile(p.a)
	if not a then return nil, ea end
	local b, eb = getProfile(p.b or "current")
	if not b then return nil, eb end
	local stats = setmetatable({ }, { __jsontype = "object" })
	local keys = p.keys
	if keys == "all" then
		keys = { }
		for k in pairs(a.stats) do keys[#keys + 1] = k end
		for k in pairs(b.stats) do if a.stats[k] == nil then keys[#keys + 1] = k end end
		table.sort(keys)
	end
	for _, k in ipairs(keys or DEFAULT_STATS) do
		local x, y = a.stats[k], b.stats[k]
		if x ~= y and (x or y) then
			stats[k] = { before = x, after = y, delta = (x and y) and y - x or nil,
				pct = (x and y and x ~= 0) and (y - x) / math.abs(x) * 100 or nil }
		end
	end
	local nodesAdded, nodesRemoved = setDiff(a.nodes, b.nodes)
	local items = { }
	local slots = { }
	for s in pairs(a.items) do slots[s] = true end
	for s in pairs(b.items) do slots[s] = true end
	for s in pairs(slots) do
		local x, y = a.items[s], b.items[s]
		if not x or not y or x.raw ~= y.raw then
			items[#items + 1] = { slot = s, before = x and x.name, after = y and y.name,
				note = (x and y and x.name == y.name) and "same item name, mods differ" or nil }
		end
	end
	table.sort(items, function(u, v) return u.slot < v.slot end)
	local skA, skB = { }, { }
	for _, s in ipairs(a.skills) do skA[s] = s end
	for _, s in ipairs(b.skills) do skB[s] = s end
	local skillsAdded, skillsRemoved = setDiff(skA, skB)
	local config = { }
	local cfgKeys = { }
	for k in pairs(a.config) do cfgKeys[k] = true end
	for k in pairs(b.config) do cfgKeys[k] = true end
	for k in pairs(cfgKeys) do
		if a.config[k] ~= b.config[k] then
			config[#config + 1] = { var = k, before = a.config[k], after = b.config[k] }
		end
	end
	table.sort(config, function(u, v) return u.var < v.var end)
	return {
		a = p.a, b = p.b or "current",
		mainSkill = a.mainSkill ~= b.mainSkill and { before = a.mainSkill, after = b.mainSkill } or nil,
		level = a.level ~= b.level and { before = a.level, after = b.level } or nil,
		stats = stats,
		nodes = { added = nodesAdded, removed = nodesRemoved },
		items = items,
		skills = { added = skillsAdded, removed = skillsRemoved },
		config = config,
	}
end

-------------------------------------------------------------------------------
-- explain_stat: the Calcs tab breakdown for one output stat, produced by
-- PoB's own CalcBreakdownControl (the hover panel in the GUI).

local calcSections
local function stripColors(s)
	return (tostring(s or ""):gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", ""))
end

-- CombinedDPS / FullDPS are sums of components with no breakdown of their own.
local DPS_PARTS = { "TotalDPS", "TotalDot", "BleedDPS", "IgniteDPS", "PoisonDPS", "ImpaleDPS",
	"DecayDPS", "BurningGroundDPS", "CausticGroundDPS", "CullMultiplier", "ReservationDPSMultiplier" }

local function readBreakdown(colData, maxRows)
	local ctl = build.calcsTab.controls.breakdown
	ctl:SetBreakdownData(colData, false)
	local parts = { }
	for _, s in ipairs(ctl.sectionList or { }) do
		if s.type == "TEXT" then
			local lines = { }
			for _, l in ipairs(s.lines) do lines[#lines + 1] = stripColors(l) end
			parts[#parts + 1] = { kind = "formula", lines = lines }
		elseif s.type == "TABLE" then
			local rows = { }
			for i, r in ipairs(s.rowList) do
				if i > maxRows then break end
				local row = { }
				for _, col in ipairs(s.colList) do
					local v = r[col.key]
					if v ~= nil and v ~= "" then row[col.label] = stripColors(v) end
				end
				rows[#rows + 1] = setmetatable(row, { __jsontype = "object" })
			end
			parts[#parts + 1] = { kind = "table", label = s.label and stripColors(s.label), rows = rows,
				totalRows = #s.rowList, footer = s.footer and stripColors(s.footer) }
		end
	end
	ctl:SetBreakdownData()
	return parts
end

-- The Calcs tab keeps its own skill selection (default: group 1). Point it at
-- the main skill (or `index`) so the breakdown matches the numbers reported.
local function syncCalcsSkill(index)
	local idx = index or build.mainSocketGroup
	local group = build.skillsTab.socketGroupList[idx]
	if not group then return nil, "no skill group " .. tostring(idx) end
	local input = build.calcsTab.input
	if input.skill_number ~= idx or group.mainActiveSkillCalcs ~= group.mainActiveSkill
		or group.skillPartCalcs ~= group.skillPart then
		input.skill_number = idx
		group.mainActiveSkillCalcs = group.mainActiveSkill
		group.skillPartCalcs = group.skillPart
		rebuild()
	end
	return group
end

function M.explain_stat(p)
	local stat = p.stat or "TotalDPS"
	local maxRows = p.max_rows or 12
	local group, gerr = syncCalcsSkill(p.skill_index)
	if not group then return nil, gerr end
	local output = build.calcsTab.calcsEnv.player.output
	if stat == "CombinedDPS" or stat == "FullDPS" then
		local parts = setmetatable({ }, { __jsontype = "object" })
		for _, k in ipairs(DPS_PARTS) do
			if type(output[k]) == "number" and output[k] ~= 0 then parts[k] = output[k] end
		end
		return { stat = stat, skill = group.displayLabel, value = build.calcsTab.mainOutput[stat], components = parts,
			note = "Sum of components; call explain_stat on a component (usually TotalDPS) for its breakdown."
				.. (stat == "FullDPS" and " FullDPS adds every skill marked 'include in Full DPS'." or "") }
	end
	calcSections = calcSections or LoadModule("Modules/CalcSections")
	local needle = "output:" .. stat .. "}"
	local groups = { }
	for _, sec in ipairs(calcSections) do
		for _, sub in ipairs(sec[5] or { }) do
			local hit = false
			for _, row in ipairs(sub.data or { }) do
				local col = row[1]
				if type(col) == "table" and col.format and col.format:find(needle, 1, true) then hit = true end
			end
			if hit and build.calcsTab:CheckFlag(sub) then
				local rows = { }
				for _, row in ipairs(sub.data or { }) do
					local col = row[1]
					if type(col) == "table" and col.format and build.calcsTab:CheckFlag(row) then
						local values = setmetatable({ }, { __jsontype = "object" })
						for key in col.format:gmatch("output:(%a+)") do
							if output[key] ~= nil and type(output[key]) ~= "table" then values[key] = output[key] end
						end
						local parts = readBreakdown(col, maxRows)
						if next(values) or #parts > 0 then
							rows[#rows + 1] = { label = row.label, values = values, breakdown = parts }
						end
					end
				end
				groups[#groups + 1] = { section = sec[2], group = sub.label, rows = rows }
			end
		end
	end
	if #groups == 0 then
		return nil, "no Calcs-tab entry shows output " .. stat .. " for this build (check the key with get_stats)"
	end
	return { stat = stat, skill = group.displayLabel, value = output[stat], groups = groups }
end

-------------------------------------------------------------------------------
-- audit_config: every configuration option that currently changes the
-- calculation, whether the user set it or it is on by default, and what the
-- chosen stats lose or gain when it is reset to neutral.

local configOptions
local function isNeutral(varData, v)
	if varData.type == "check" then return not v end
	if varData.type == "count" or varData.type == "integer" or varData.type == "countAllowZero" or varData.type == "float" then
		return v == nil or v == 0
	end
	if varData.type == "list" then return v == nil or v == varData.list[1].val end
	if varData.type == "text" then return v == nil or v == "" end
	return true
end

local function neutralValue(varData)
	if varData.type == "check" then return false end
	if varData.type == "list" then return varData.list[1].val end
	if varData.type == "text" then return "" end
	return 0
end

function M.audit_config(p)
	configOptions = configOptions or LoadModule("Modules/ConfigOptions")
	local configTab = build.configTab
	local input = configTab.configSets[configTab.activeConfigSetId].input
	local keys = p.keys or { "CombinedDPS", "FullDPS", "TotalEHP", "Life", "EnergyShield" }
	local useFull = false
	for _, k in ipairs(keys) do if k == "FullDPS" then useFull = true end end
	-- Config only enters the calc through configTab.modList, which initEnv reads
	-- on every call, so a misc calculator measures each toggle without a full
	-- GUI rebuild. The build itself is never changed.
	local calcFunc = build.calcsTab.calcs.getMiscCalculator(build)
	local base = pick(calcFunc({ }, useFull), keys)
	local out = { }
	local section
	for _, varData in ipairs(configOptions) do
		if varData.section then section = varData.section end
		local var = varData.var
		local control = var and configTab.varControls[var]
		if var and varData.apply and control and control:IsShown() and not isNeutral(varData, input[var]) then
			local old = input[var]
			local def = configTab.defaultState[var]
			local entry = { var = var, label = varData.label and stripColors(varData.label), section = section,
				value = old, default = def, source = (old == def) and "default" or "user" }
			if p.impact ~= false then
				input[var] = neutralValue(varData)
				local ok, err = pcall(function()
					configTab:BuildModList()
					entry.ifReset = diff(base, calcFunc({ }, useFull), keys)
				end)
				input[var] = old
				configTab:BuildModList()
				if not ok then entry.error = tostring(err) end
			end
			out[#out + 1] = entry
		end
	end
	local function weight(e)
		local w = 0
		for _, d in pairs(e.ifReset or { }) do w = math.max(w, math.abs(d.pct or 0)) end
		return w
	end
	table.sort(out, function(x, y) return weight(x) > weight(y) end)
	return { stats = base, options = out }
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
