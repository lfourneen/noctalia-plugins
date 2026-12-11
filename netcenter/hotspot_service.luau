--!nonstrict
local net = require("./net.luau")
local poll = require("./poll.luau")
local dataDir = noctalia.pluginDataDir()
local visible = false
local status, notice, operation = {}, nil, nil
local nextRead = 0
local readingAction, pending, requestPath

if dataDir then
  for _, name in ipairs(noctalia.listDir(dataDir) or {}) do
    local id = name:match("^hotspot%-([a-f0-9%-]+)%.json$")
    if id and #id == 36 then noctalia.removeFile(dataDir .. "/" .. name) end
  end
end

local function publish()
  noctalia.state.set("hotspot.state", { status = status, notice = notice, operation = operation })
end

local function clearRequest()
  if requestPath then
    noctalia.removeFile(requestPath)
    requestPath = nil
  end
end

local read = poll.new(55000, function()
  readingAction = pending
  pending = nil
  nextRead = noctalia.nowMs() + 5000
  return if readingAction then { "hotspotctl", "--json", "apply", requestPath }
    else { "hotspotctl", "--json", "status" }
end, function(result)
  if readingAction then
    clearRequest()
    notice = result and (result.notice or result.error or (result.state or {}).reason) or "operation_failed"
    readingAction = nil
    -- Keep controls locked until NetworkManager's post-action state is read.
    nextRead = 0
    noctalia.state.set("network.request", { action = "refresh" })
  else
    status = result and result.state or { reason = result and result.error or "status_unavailable" }
    if not pending then operation = nil end
  end
  publish()
end)

function update()
  if visible and not operation and not noctalia.commandExists("hotspotctl") then
    if status.reason ~= "backend_missing" then
      status = { reason = "backend_missing" }
      publish()
    end
    return
  end
  local now = noctalia.nowMs()
  read(now, pending ~= nil or ((visible or operation ~= nil) and now >= nextRead))
end

noctalia.state.watch("panel.view", function(view)
  visible = view == "hotspot"
  if visible then
    nextRead = 0
    update()
  end
end)

local actions = { create = true, edit = true, start = true, stop = true, client_policy = true, disconnect = true }
noctalia.state.watch("hotspot.request", function(value)
  if type(value) ~= "table" then return end
  noctalia.state.set("hotspot.request", false)
  local action = value.action
  if action == "refresh" then
    nextRead = 0
    return update()
  end
  if operation or not status.configured or not actions[action] then return end
  local id = net.trim(noctalia.readFile("/proc/sys/kernel/random/uuid"))
  if not dataDir or #id ~= 36 or not id:match("^[a-f0-9%-]+$") then
    notice = "operation_failed"
    return publish()
  end
  requestPath = dataDir .. "/hotspot-" .. id .. ".json"
  if not noctalia.writeFile(requestPath, noctalia.json.encode(value)) then
    clearRequest()
    notice = "operation_failed"
    return publish()
  end
  pending, operation, notice = action, action, nil
  publish()
  update()
end)

function onExit()
  clearRequest()
end

visible = noctalia.state.get("panel.view") == "hotspot"
noctalia.setUpdateInterval(1000)
publish()
update()
