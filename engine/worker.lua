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

-- Build calc options for the node loop. `nodeAlloc` can never be accelerated
-- here: allocating nodes is the thing we are measuring.
local function nodeFastOptions(stat)
	return {
		requirementsGems = true,
		-- Item caches include radius-jewel node lists that depend on allocation.
		requirementsItems = not hasRadiusJewels(),
		skipEHP = stat ~= "TotalEHP" and stat ~= "SecondMinimalMaximumHitTaken",
	}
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
	local mode = p.mode or "exact"  -- "fast" measured no faster on light builds; opt in
	local fastOpts = mode == "fast" and nodeFastOptions(stat) or nil
	local calcFunc, base = build.calcsTab:GetMiscCalculator()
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
	local cache, calls = { }, 0
	local results = { }
	for _, node in ipairs(candidates) do
		local single = cache[node.modKey]
		if not single then
			local out = calcFunc({ addNodes = { [node] = true } }, useFull, fastOpts)
			single = data.powerStatList.GetFromOutput(out, entry) - baseValue
			cache[node.modKey] = single
			calls = calls + 1
		end
		local pathGain = single
		if node.pathDist > 1 then
			local pathNodes = { }
			for _, n in pairs(node.path) do pathNodes[n] = true end
			local out = calcFunc({ addNodes = pathNodes }, useFull, fastOpts)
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
		calcCalls = calls, seconds = os.clock() - start,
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
