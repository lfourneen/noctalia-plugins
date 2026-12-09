--!nonstrict
local poll = require("./poll.luau")
local script = noctalia.readFile("network_status.py")
local nextRead = 0
local lastNow = 0
local refresh = poll.new(12000, function()
  return { "python3", "-c", script }
end, function(value)
  -- Keep the physical interface set when the status collector is temporarily down.
  if value == nil then
    local previous = noctalia.state.get("network.state") or {}
    value = { interfaces = previous.interfaces, error = true }
  end
  noctalia.state.set("network.state", value)
end)

function update()
  local now = noctalia.nowMs()
  if now < lastNow then nextRead = 0 end
  lastNow = now
  local due = now >= nextRead
  if due then
    local seconds = math.clamp(tonumber(noctalia.getConfig("refresh_seconds")) or 15, 5, 60)
    nextRead = now + seconds * 1000
  end
  refresh(now, due)
end

noctalia.state.watch("network.request", function()
  nextRead = 0
  update()
end)

function onConfigChanged()
  nextRead = 0
end

noctalia.setUpdateInterval(1000)
update()
