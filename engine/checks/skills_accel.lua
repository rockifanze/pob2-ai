local calcFunc = build.calcsTab:GetMiscCalculator()
local sets = {}
for id, n in pairs(build.spec.nodes) do
  if not n.alloc and n.path and n.pathDist and n.pathDist <= DEPTH and n.modKey ~= "" and not n.ascendancyName then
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
local exact, t = {}, os.clock()
for i, s in ipairs(sets) do exact[i] = calcFunc({ addNodes = s.nodes }, false).CombinedDPS end
local te = os.clock() - t
t = os.clock()
local bad, worst, worstLabel = 0, 0, nil
for i, s in ipairs(sets) do
  if INTERLEAVE and i % 7 == 0 then calcFunc({ addNodes = s.nodes }, false) end
  local f = calcFunc({ addNodes = s.nodes }, false, opts).CombinedDPS
  local err = math.abs(exact[i] - f) / math.max(1, math.abs(exact[i]))
  if err > 1e-9 then bad = bad + 1 end
  if err > worst then worst, worstLabel = err, tostring(s.label) end
end
local tf = os.clock() - t
return { calcs = #sets, exactMs = te / #sets * 1000, fastMs = tf / #sets * 1000, wrong = bad, worstRelErr = worst, worst = worstLabel }
