--!nonstrict
return function(report, loadWifi)
  local state, watchers, commands = {}, {}, {}
  local now = 0
  local requestFile, requestData
  local env = loadWifi({
    commandExists = function() return true end,
    pluginDataDir = function() return "/tmp/plugin" end,
    listDir = function() return {} end,
    writeFile = function(path, contents) requestFile = path; requestData = contents; return true end,
    removeFile = function(path) if path == requestFile then requestFile = nil end end,
    readFile = function(path)
      if path == "wifi_activate.py" then return "activation helper" end
      return "12345678-abcd-1234-abcd-123456789012\n"
    end,
    json = {
      encode = function(value) return value end,
      decode = function(value) return value end,
    },
    tr = function(key) return key end,
    nowMs = function() return now end,
    setUpdateInterval = function() end,
    state = {
      set = function(key, value) state[key] = value end,
      watch = function(key, handler) watchers[key] = handler end,
    },
    runAsync = function(argv, callback)
      table.insert(commands, {argv = argv, complete = callback})
      return true
    end,
  })
  local request = watchers["wifi.request"]
  local function complete(text, code)
    commands[#commands].complete({ exitCode = code or 0, stdout = text or "", stderr = "" })
  end
  request({ action = "scan" })
  complete("disabled\n")
  complete("Saved:1111:wifi::no")
  complete("802-11-wireless.ssid:Office:EAST\n802-11-wireless.mode:infrastructure")
  assert(#state["wifi.state"].connections == 1 and #state["wifi.state"].networks == 0)
  request({ action = "radio", on = true })
  complete()
  assert(state["wifi.state"].radio == "enabled" and state["wifi.state"].operation == "scan")
  complete("enabled\n")
  complete("")
  assert(commands[#commands].argv[#commands[#commands].argv] == "yes")
  complete("")
  now += 1000
  env.update()
  complete("enabled\n")
  complete("Saved:1111:wifi:wlo1:yes\nAP:2222:wifi:ap0:yes\nWired:3333:ethernet:ens1:yes")
  complete("802-11-wireless.ssid:Hotspot\n802-11-wireless.mode:ap")
  complete("802-11-wireless.ssid:Office:EAST\n802-11-wireless.mode:infrastructure")
  assert(commands[#commands].argv[#commands[#commands].argv] == "yes")
  complete("*:Office\\:EAST:94:WPA2:wlo1:/org/freedesktop/NetworkManager/AccessPoint/1\n"
    .. " :New Network:80:WPA3:wlo1:/org/freedesktop/NetworkManager/AccessPoint/2")
  local wifi = state["wifi.state"]
  assert(#wifi.networks == 2 and wifi.saved["Office:EAST"] == "1111")
  assert(#wifi.connections == 2 and not wifi.connections[1].client and not wifi.saved.Hotspot)
  local count = #commands
  request({ action = "down", uuid = "2222" })
  request({ action = "forget", uuid = "2222" })
  assert(#commands == count, "Wi-Fi action must refuse the hotspot profile")
  request({ action = "join", ssid = "New Network", password = "test-passphrase" })
  local argv = commands[#commands].argv
  assert(#commands == count + 1 and argv[1] == "python3" and argv[3] == "activation helper")
  assert(argv[4] == requestFile and requestData.password == "test-passphrase")
  assert(requestData.device == "wlo1" and requestData.ap == "/org/freedesktop/NetworkManager/AccessPoint/2")
  assert(requestData.key_mgmt == "sae" and requestData.excluded[1] == "ap0")
  assert(not table.concat(argv, " "):find("test-passphrase", 1, true))
  assert(state["wifi.request"] == false)
  complete({ ok = false, message = "Could not activate" })
  assert(requestFile == nil and state["wifi.state"].message == "Could not activate")
  assert(state["network.request"].action == "refresh")
  complete("disabled\n")
  complete("Saved:1111:wifi::no")
  complete("802-11-wireless.ssid:Office:EAST\n802-11-wireless.mode:infrastructure")
  request({ action = "forget", uuid = "1111" })
  complete("connection.type:802-11-wireless\n802-11-wireless.mode:infrastructure")
  local deleted = commands[#commands].argv
  assert(deleted[5] == "delete" and deleted[6] == "uuid" and deleted[7] == "1111")
  complete()
  report("ok - Wi-Fi scans when enabled, retries while the adapter settles and submits one private join request")
  report("ok - saved client profiles can be forgotten with the radio off while AP profiles are excluded")
end
