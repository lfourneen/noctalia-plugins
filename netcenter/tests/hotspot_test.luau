--!nonstrict
return function(report, loadHotspot)
  local state, watchers, commands = {}, {}, {}
  local requestPath, payload
  local now = 0
  local env = loadHotspot({
    commandExists = function(name) return name == "hotspotctl" end,
    pluginDataDir = function() return "/tmp/plugin" end,
    listDir = function() return {} end,
    readFile = function() return "12345678-abcd-1234-abcd-123456789012\n" end,
    writeFile = function(path, value)
      requestPath, payload = path, value
      return true
    end,
    removeFile = function(path)
      if requestPath == path then requestPath, payload = nil, nil end
    end,
    json = { encode = function(value) return value end, decode = function(value) return value end },
    nowMs = function() return now end,
    setUpdateInterval = function() end,
    state = {
      get = function(key) return state[key] end,
      set = function(key, value) state[key] = value end,
      watch = function(key, handler) watchers[key] = handler end,
    },
    runAsync = function(argv, callback)
      table.insert(commands, { argv = argv, complete = callback })
      return true
    end,
  })
  local function complete(reply)
    commands[#commands].complete({ exitCode = 0, stdout = reply })
  end
  assert(#commands == 0, "A closed Hotspot tab must not poll NetworkManager")
  watchers["panel.view"]("hotspot")
  local status = { configured = true, profiles = {} }
  complete({ state = status })
  assert(state["hotspot.state"].status.configured)
  now = 5000
  env.update()
  watchers["hotspot.request"]({ action = "create", ssid = "Guest Wi-Fi", password = "test-passphrase" })
  assert(#commands == 2, "An action should wait for the status probe to finish")
  assert(state["hotspot.request"] == false and state["hotspot.state"].operation == "create")
  assert(payload.password == "test-passphrase")
  complete({ state = status })
  env.update()
  local argv = commands[#commands].argv
  assert(#commands == 3 and argv[1] == "hotspotctl" and argv[2] == "--json")
  assert(argv[3] == "apply" and argv[4] == requestPath)
  assert(not table.concat(argv, " "):find(payload.password, 1, true))
  complete({ notice = "saved" })
  assert(requestPath == nil and state["hotspot.state"].operation == "create")
  env.update()
  assert(#commands == 4 and commands[#commands].argv[3] == "status")
  complete({ state = status })
  assert(state["hotspot.state"].notice == "saved" and state["hotspot.state"].operation == nil)
  report("ok - hotspot operations serialize with status polling and clear private request files")
end
