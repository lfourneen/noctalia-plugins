--!nonstrict
return function(report, loadWifi)
  local state, watchers, commands = {}, {}, {}
  local now = 0
  local activePasswordFile
  loadWifi({
    commandExists = function() return true end,
    pluginDataDir = function() return "/tmp/plugin" end,
    fileExists = function() return activePasswordFile ~= nil end,
    writeFile = function(_, contents) activePasswordFile = contents; return true end,
    removeFile = function() activePasswordFile = nil end,
    readFile = function() return "12345678-abcd-1234-abcd-123456789012\n" end,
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
  complete("enabled\n")
  complete("Saved:1111:wifi:wlo1:yes\nAP:2222:wifi::no\nWired:3333:ethernet:ens1:yes")
  complete("802-11-wireless.ssid:Office\\:East\n802-11-wireless.mode:infrastructure")
  complete("802-11-wireless.ssid:Hotspot\n802-11-wireless.mode:ap")
  complete("*:Office\\:East:94:WPA2\n :New Network:80:WPA3")
  local wifi = state["wifi.state"]
  assert(#wifi.networks == 2 and wifi.saved["Office:East"] == "1111")
  assert(#wifi.connections == 2 and not wifi.connections[2].client and not wifi.saved.Hotspot)
  local count = #commands
  request({ action = "down", uuid = "2222" })
  assert(#commands == count, "Wi-Fi action must refuse the hotspot profile")
  request({ action = "join", ssid = "New Network", password = "secret-value" })
  local add = table.concat(commands[#commands].argv, " ")
  assert(add:find("connection.uuid", 1, true) and add:find(" sae ", 1, true))
  complete()
  assert(commands[#commands].argv[1] == "install")
  complete()
  assert(activePasswordFile == "802-11-wireless-security.psk:secret-value\n")
  assert(not table.concat(commands[#commands].argv, " "):find("secret-value", 1, true))
  assert(state["wifi.request"] == false)
  complete("", 1)
  assert(activePasswordFile == nil)
  local remove = commands[#commands].argv
  assert(remove[5] == "delete" and remove[7] == "12345678-abcd-1234-abcd-123456789012")
  complete()
  assert(state["network.request"].action == "refresh")
  report("ok - Wi-Fi isolates client profiles, uses a private password file and cleans up failed joins")
end
