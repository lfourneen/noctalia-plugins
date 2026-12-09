--!nonstrict
local sampler = require("./traffic.luau")
local poll = require("./poll.luau")
local workloads = poll.new(5000, function()
  -- A path source can update the Python collector while this service stays live.
  return { "python3", "-c", noctalia.readFile("workloads.py") or "" }
end, function(value)
  noctalia.state.set("workloads", value or { status = "error" })
end)

local previous = nil
local lastSample = nil
local nextWorkloads = 0
local lastNow = 0
local rxHistory, txHistory = {}, {}

local function sampleTraffic(now)
  local period = noctalia.getSetting("system.monitor.network_poll_seconds")
  if type(period) ~= "number" or period <= 0 then
    if lastSample ~= nil or noctalia.state.get("traffic") == nil then
      noctalia.state.set("traffic", { status = "paused" })
    end
    previous, lastSample = nil, nil
    table.clear(rxHistory)
    table.clear(txHistory)
    return
  end
  if lastSample ~= nil and now - lastSample < period * 1000 then return end
  lastSample = now

  local network = noctalia.state.get("network.state") or {}
  local text = noctalia.readFile("/proc/net/dev")
  if type(text) ~= "string" or type(network.interfaces) ~= "table" then
    previous = nil
    return
  end
  local rx, tx, baseline = sampler.sample(text, now, previous, network.interfaces)
  previous = baseline
  table.insert(rxHistory, rx)
  table.insert(txHistory, tx)
  if #rxHistory > 60 then
    table.remove(rxHistory, 1)
    table.remove(txHistory, 1)
  end
  noctalia.state.set("traffic", { rx = rx, tx = tx, rxHistory = rxHistory, txHistory = txHistory })
end

function update()
  local now = noctalia.nowMs()
  if now < lastNow then
    previous, lastSample, nextWorkloads = nil, nil, 0
  end
  lastNow = now
  sampleTraffic(now)
  local due = noctalia.state.get("panel.view") == "traffic" and now >= nextWorkloads
  if due then nextWorkloads = now + 1000 end
  workloads(now, due)
end

noctalia.state.watch("panel.view", function(view)
  if view == "traffic" then
    nextWorkloads = 0
    update()
  end
end)

noctalia.setUpdateInterval(1000)
update()
