local calcs = build.calcsTab.calcs
local target = { [build.spec.nodes[34702]] = true }
local sets = {}
for id, n in pairs(build.spec.nodes) do
  if not n.alloc and n.path and n.pathDist and n.pathDist <= 6 and n.modKey ~= "" and not n.ascendancyName then
    sets[#sets+1] = { label = n.id, nodes = { [n] = true } }
    if n.pathDist > 1 then
      local p = {}
      for _, x in pairs(n.path) do p[x] = true end
      sets[#sets+1] = { label = n.id .. "path", nodes = p }
    end
  end
end
table.sort(sets, function(a, b) return tostring(a.label) < tostring(b.label) end)
local opts = { requirementsGems = true, requirementsItems = true, skills = true, skipEHP = true }
local good = calcs.getMiscCalculator(build)({ addNodes = target }, false).CombinedDPS
-- One calculator; after each set, probe the target. The first set after which
-- the probe goes wrong is the polluter.
local cf = calcs.getMiscCalculator(build)
cf({ addNodes = target }, false, opts) -- build the reusable env
for i, s in ipairs(sets) do
  cf({ addNodes = s.nodes }, false, opts)
  local v = cf({ addNodes = target }, false, opts).CombinedDPS
  if math.abs(v - good) > 1e-6 then
    local names = {}
    for x in pairs(s.nodes) do names[#names+1] = x.id .. " " .. (x.dn or "?") .. " {" .. table.concat(x.sd or {}, "; ") .. "}" end
    -- confirm as a two-step repro on a fresh calculator
    local cf2 = calcs.getMiscCalculator(build)
    cf2({ addNodes = target }, false, opts)
    cf2({ addNodes = s.nodes }, false, opts)
    local v2 = cf2({ addNodes = target }, false, opts).CombinedDPS
    return { index = i, polluter = tostring(s.label), nodes = names, good = good, bad = v, twoStepRepro = v2 }
  end
end
return { none = true }
