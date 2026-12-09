--!nonstrict
-- Bound subprocess work and recover if the plugin host drops a callback.
local M = {}

function M.new(timeout, request, receive)
  local startedAt = nil
  local generation = 0

  return function(now, enabled)
    if startedAt ~= nil then
      if now >= startedAt and now - startedAt < timeout + 2000 then return end
      generation += 1
      startedAt = nil
      receive(nil)
    end
    if not enabled then return end

    generation += 1
    local current = generation
    startedAt = now
    local started = noctalia.runAsync(request(), function(result)
      if current ~= generation then return end
      startedAt = nil
      local value = nil
      if result.exitCode == 0 and not result.timedOut then
        local ok, decoded = pcall(noctalia.json.decode, result.stdout)
        if ok and type(decoded) == "table" then value = decoded end
      end
      receive(value)
    end, timeout)
    if not started then
      startedAt = nil
      receive(nil)
    end
  end
end

return M
