-- Run PoB's own passive-tree exporter (src/Export/Scripts/passivetree.lua)
-- headless, against the installed game client, without editing PoB's files.
--
-- Started by scripts/treegen.py with cwd = PoB src/Export and arguments:
--   arg[1] work dir: PoB's src/Export itself, since its scripts assume
--          cwd == work dir (bun_extract_file.exe is copied to <work>\ggpk\)
--   arg[2] Content.ggpk path, or a Steam "Path of Exile 2" directory
--   arg[3] output dir for tree.lua / tree.json
--   arg[4] tree version label to write into the data (e.g. 0_5)
--   arg[5] "assets" to also rebuild sprite sheets (needs nvtt_export + GIMP)

local WORK, GGPK, OUT, VERSION, MODE = arg[1], arg[2], arg[3], arg[4], arg[5]
assert(WORK and GGPK and OUT and VERSION, "usage: export_tree.lua <work> <ggpk> <out> <version> [assets]")
local generateAssets = MODE == "assets"

local function log(...)
	local parts = { }
	for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
	io.stderr:write(table.concat(parts, "\t"), "\n")
end

dofile("../_SimpleGraphic.def.lua")
function GetWorkDir() return WORK end
function ConPrintf(fmt, ...) log(string.format(fmt, ...)) end

-- Without asset generation, skip the NVIDIA Texture Tools DDS->PNG step.
local l_LoadModule = LoadModule
function LoadModule(name, ...)
	if name == "Tree/nvtt" and not generateAssets then
		return { ExportDDSToPng = function() log("[treegen] skipping DDS->PNG (no assets)") end }
	end
	return l_LoadModule(name, ...)
end

-- SimpleGraphic's native `Texture` (DDS load/stack/save) is not available
-- headless. For data-only runs the tree only needs each texture's size and
-- format, which name the sprite sheets in tree.lua (e.g. skills_64_64_BC1);
-- read them from the DDS header. Sheet images themselves are not rebuilt.
local DXGI = { [28] = "RGBA", [29] = "RGBA", [71] = "BC1", [72] = "BC1", [74] = "BC2", [75] = "BC2",
	[77] = "BC3", [78] = "BC3", [80] = "BC4", [81] = "BC4", [83] = "BC5", [84] = "BC5",
	[98] = "BC7", [99] = "BC7" }
local FOURCC = { DXT1 = "BC1", DXT3 = "BC2", DXT5 = "BC3", ATI1 = "BC4", BC4U = "BC4", ATI2 = "BC5", BC5U = "BC5" }
local function u32(s, at) local a, b, c, d = s:byte(at + 1, at + 4); return a + b * 256 + c * 65536 + d * 16777216 end
if not generateAssets then  -- _SimpleGraphic.def.lua defines an empty Texture stub
	Texture = { }
	Texture.__index = Texture
	function Texture.new() return setmetatable({ }, Texture) end
	function Texture:Load(path)
		local f = io.open(path, "rb")
		if not f then return false end
		local h = f:read(148); f:close()
		if not h or #h < 128 or h:sub(1, 4) ~= "DDS " then error("not a DDS file: " .. path) end
		local fmt
		local fourcc = h:sub(85, 88)
		if fourcc == "DX10" then
			fmt = DXGI[u32(h, 128)]
		elseif bit.band(u32(h, 80), 0x4) ~= 0 then
			fmt = FOURCC[fourcc]
		elseif u32(h, 88) == 32 then
			fmt = "RGBA"
		end
		if not fmt then error(("unsupported DDS format in %s (fourcc %q)"):format(path, fourcc)) end
		self.info = { width = u32(h, 16), height = u32(h, 12), formatStr = fmt }
		return true
	end
	function Texture:Info()
		if not self.info then error("texture not loaded") end
		return self.info
	end
	function Texture:StackTextures() end
	function Texture:Save() end
end

-- Like HeadlessWrapper: PoB's Common.lua wants libcurl, which export does not use.
local l_require = require
function require(name)
	if name == "lcurl.safe" then return nil end
	return l_require(name)
end

dofile("Launch.lua")          -- the Export tool's launcher; registers `launch`
launch:OnInit()               -- builds `main` (Export/Main.lua), no data source yet
if launch.promptMsg then error(launch.promptMsg) end

-- main:Init redirects print into its GUI console; send it to stderr instead.
print = log
function printf(...) log(string.format(...)) end

local t0 = os.clock()
main.datSource = { label = "client", ggpkPath = GGPK, datFilePath = WORK .. "\\ggpk\\" }
main.reExportGGPKData = true  -- extract fresh from the client every run
main:InitGGPK()
main:LoadDat64Files()
log(string.format("[treegen] %d dat files loaded from client in %.1fs", #main.datFileList, os.clock() - t0))
if #main.datFileList == 0 then error("no .datc64 files extracted; check the client path") end

local function runScript(name, transform)
	local f = assert(io.open("Scripts/" .. name .. ".lua", "rb"))
	local src = f:read("*a"); f:close()
	if transform then src = transform(src) end
	local fn = assert(loadstring(src, "@Scripts/" .. name .. ".lua"))
	local ok, err = xpcall(fn, debug.traceback)
	if not ok then error(err, 0) end
end

-- Replace exactly one occurrence, or fail loudly so an upstream change to the
-- script is noticed instead of silently writing into the wrong place.
local function replaceOnce(src, pattern, repl, what)
	local out, n = src:gsub(pattern, function() return repl end)
	if n ~= 1 then error(("passivetree.lua changed upstream: %s matched %d times"):format(what, n)) end
	return out
end

local function luaString(s)
	return string.format("%q", s)
end

-- Not Scripts/statdesc: that one re-exports every stat description into PoB's
-- src/Data. passivetree.lua loads Export/statdesc.lua (loadStatFile) itself.
runScript("passivetree", function(src)
	src = replaceOnce(src, 'local generateAssets = false',
		"local generateAssets = " .. tostring(generateAssets), "generateAssets")
	src = replaceOnce(src, 'local basePath = GetWorkDir%(%) %.%. "/%.%./TreeData/"',
		"local basePath = " .. luaString(OUT:gsub("\\", "/") .. "/"), "basePath")
	src = replaceOnce(src, 'local version = "[%w_]+"',
		"local version = " .. luaString(VERSION), "version")
	return src
end)
log(string.format("[treegen] done in %.1fs -> %s/%s", os.clock() - t0, OUT, VERSION))
