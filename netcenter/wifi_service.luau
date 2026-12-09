--!nonstrict
local net = require("./net.luau")
local enabled = noctalia.commandExists("nmcli")
local CMD_MS, JOIN_MS = 8000, 45000
local radio, connections, networks, saved = nil, {}, {}, {}
local operation, message
local generation = 0
local deadline = 0
local secretPath
local dataDir = noctalia.pluginDataDir()
if dataDir ~= nil then
  secretPath = dataDir .. "/secret.tmp"
  if noctalia.fileExists(secretPath) then noctalia.removeFile(secretPath) end
end

local function publish()
  noctalia.state.set("wifi.state", {
    available = enabled, radio = radio, connections = connections, networks = networks,
    saved = saved, operation = operation, message = message,
  })
end

local function run(argv, timeout, callback)
  local token = generation
  deadline = noctalia.nowMs() + timeout + 2000
  if not noctalia.runAsync(argv, function(result)
    if generation == token then callback(result) end
  end, timeout) then
    callback({ exitCode = 1, stderr = "", stdout = "" })
  end
end

local function nmcli(args, timeout, callback)
  local argv = { "env", "LC_ALL=C", "nmcli" }
  for _, arg in ipairs(args) do table.insert(argv, arg) end
  run(argv, timeout, callback)
end

local function ok(result)
  return result.exitCode == 0 and not result.timedOut
end

local function errorText(result, key)
  return net.trim((result.stderr or ""):match("[^\n]+")) ~= "" and result.stderr:match("[^\n]+")
    or noctalia.tr(key)
end

local function clearSecret()
  if secretPath and noctalia.fileExists(secretPath) then noctalia.removeFile(secretPath) end
end

local function begin(name, clear)
  generation += 1
  operation = name
  if clear then message = nil end
  publish()
end

local function finish()
  operation = nil
  publish()
end

local function scan(rescan)
  if not enabled or operation then return end
  begin("scan", rescan)
  nmcli({ "radio", "wifi" }, CMD_MS, function(result)
    if not ok(result) then
      message = errorText(result, "wifi.unavailable")
      return finish()
    end
    radio = net.trim(result.stdout)
    if radio ~= "enabled" then
      networks, connections, saved = {}, {}, {}
      return finish()
    end
    nmcli({ "-t", "-f", net.INVENTORY_FIELDS, "connection", "show" }, CMD_MS, function(inventory)
      if not ok(inventory) then
        message = errorText(inventory, "wifi.unavailable")
        return finish()
      end
      connections = net.connectionsFromText(inventory.stdout)
      -- Match a scan row to the real profile SSID even when its display name differs.
      local index, found = 0, {}
      local function nextConnection()
        index += 1
        local connection = connections[index]
        if not connection then
          saved = found
          nmcli({ "-t", "-f", net.WIFI_FIELDS, "device", "wifi", "list", "--rescan", rescan and "yes" or "no" },
            30000, function(result)
              if ok(result) then
                networks = net.networksFromText(result.stdout)
              else
                message = errorText(result, "wifi.scan_failed")
              end
              finish()
            end)
          return
        end
        nmcli({ "-t", "-f", "802-11-wireless.ssid,802-11-wireless.mode", "connection", "show", "uuid", connection.uuid },
          CMD_MS, function(profile)
            if ok(profile) then
              local fields = net.parseFields(profile.stdout)
              local mode = net.get(fields, "802-11-wireless.mode")
              local ssid = net.get(fields, "802-11-wireless.ssid")
              connection.client = mode == nil or mode == "infrastructure"
              if connection.client and ssid ~= nil and found[ssid] == nil then
                found[ssid] = connection.uuid
              end
            end
            nextConnection()
          end)
      end
      nextConnection()
    end)
  end)
end

local function finishChange(result, secret)
  clearSecret()
  message = if ok(result) then nil elseif secret then noctalia.tr("wifi.join_failed")
    else errorText(result, "wifi.change_failed")
  finish()
  noctalia.state.set("network.request", { action = "refresh" })
  scan(false)
end

local function activate(uuid, password, callback)
  local args = { "--wait", "40", "connection", "up", "uuid", uuid }
  if password == "" then return nmcli(args, JOIN_MS, callback) end
  if not secretPath then return callback({ exitCode = 1 }) end
  run({ "install", "-m", "600", "/dev/null", secretPath }, CMD_MS, function(result)
    if not ok(result) or not noctalia.writeFile(secretPath, net.passwdFileContents(password)) then
      return callback({ exitCode = 1 })
    end
    table.insert(args, "passwd-file")
    table.insert(args, secretPath)
    nmcli(args, JOIN_MS, callback)
  end)
end

local function join(value)
  local ssid = value.ssid
  if type(ssid) ~= "string" or #ssid > 32 or net.trim(ssid) == "" or ssid:find("%z") then return end
  local password = type(value.password) == "string" and value.password or ""
  if password:find("[\r\n%z]") then
    message = noctalia.tr("wifi.invalid_password")
    return publish()
  end
  local uuid = saved[ssid]
  if uuid ~= nil then
    begin("change", true)
    return activate(uuid, password, function(result) finishChange(result, password ~= "") end)
  end
  local security = ""
  for _, network in ipairs(networks) do
    if network.ssid == ssid then security = network.security; break end
  end
  if net.isEnterprise(security) or net.isWep(security) then
    message = noctalia.tr("wifi.unsupported_security")
    return publish()
  end
  if password == "" and net.needsPassword(security) then
    message = noctalia.tr("wifi.password_required")
    return publish()
  end
  local generated = net.trim(noctalia.readFile("/proc/sys/kernel/random/uuid"))
  if #generated ~= 36 or not generated:match("^[a-f0-9%-]+$") then
    message = noctalia.tr("wifi.join_failed")
    return publish()
  end
  local keyMgmt = if password ~= "" then net.keyMgmtFor(security) or "wpa-psk" else nil
  local args = net.wifiProfileArgs(ssid, ssid, keyMgmt, value.hidden == true)
  table.insert(args, "connection.uuid")
  table.insert(args, generated)
  begin("change", true)
  nmcli(args, CMD_MS, function(result)
    if not ok(result) then return finishChange(result, false) end
    activate(generated, password, function(joined)
      clearSecret()
      if ok(joined) then return finishChange(joined, false) end
      -- Only delete the exact profile created by this attempt.
      nmcli({ "connection", "delete", "uuid", generated }, CMD_MS, function(removed)
        finishChange(joined, password ~= "")
        if not ok(removed) then
          message = noctalia.tr("wifi.cleanup_failed")
          publish()
        end
      end)
    end)
  end)
end

noctalia.state.watch("wifi.request", function(value)
  if type(value) ~= "table" then return end
  noctalia.state.set("wifi.request", false)
  if operation or not enabled then return end
  if value.action == "scan" then
    scan(value.rescan == true)
  elseif value.action == "join" and radio == "enabled" then
    join(value)
  elseif value.action == "radio" then
    begin("change", true)
    nmcli({ "radio", "wifi", value.on == true and "on" or "off" }, CMD_MS, finishChange)
  elseif value.action == "up" or value.action == "down" then
    for _, connection in ipairs(connections) do
      if connection.client and connection.uuid == value.uuid then
        begin("change", true)
        nmcli({ "--wait", "40", "connection", value.action, "uuid", connection.uuid }, JOIN_MS, finishChange)
        break
      end
    end
  end
end)

function update()
  local now = noctalia.nowMs()
  if operation and (now >= deadline or now < deadline - JOIN_MS - 2000) then
    generation += 1
    clearSecret()
    message = noctalia.tr("wifi.change_failed")
    finish()
  end
end

noctalia.setUpdateInterval(1000)
publish()
