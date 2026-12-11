--!nonstrict
return function(report, loadPanel)
  local tree, paints = nil, 0
  local function find(node, text, prop)
    if type(node) ~= "table" then return nil end
    if node.props and node.props[prop or "text"] == text then return node end
    for _, child in ipairs(node.children or {}) do
      local found = find(child, text, prop)
      if found then return found end
    end
    return nil
  end
  local ipv6 = "2001:0db8:1111:2222:3333:4444:5555:6666"
  local second = "2001:0db8:1111:2222:3333:4444:5555:7777"
  local service = {
    key = "system.slice/example-with-a-long-instance-name.service",
    label = "example-with-a-very-long-instance-name-that-does-not-fit-in-one-column.service",
    rx = 32, tx = 16, identity = "123", actions = { "pause", "restart", "stop", "kill" },
  }
  local app = { key = "app", label = "Firefox", rx = 1024, tx = 256 }
  local state = {
    ["network.state"] = {
      links_available = true,
      uplinks = { { device = "eth0", live = { kind = "ethernet", ipv6_addresses = { ipv6, second } } } },
      proxy = { mode = "proxy", target = "proxy", ready = true },
      hotspot = { interface = "ap0", enabled = true, present = true, up = true, neighbors = {}, addresses = { ipv6, second } },
    },
    ["wifi.state"] = {
      radio = "enabled",
      networks = { { ssid = "Office", signal = 75, security = "--", aps = 1 } },
      connections = { { name = "Saved Wi-Fi", uuid = "test", client = true, active = true } },
    },
    traffic = { rx = 32, tx = 16, rxHistory = { 32 }, txHistory = { 16 } },
    workloads = { status = "ready", rows = { app, service } },
    listeners = { { key = "tcp:80:0", proto = "tcp", port = 80, pid = 0, process = "", addresses = { ipv6, second } } },
  }
  local watchers = {}
  local now, command, finish = 1000, nil, nil
  local controlScript = "initial control script"
  local api = {
    tr = function(key) return key end,
    getConfig = function() return nil end,
    readFile = function() return controlScript end,
    nowMs = function() return now end,
    json = { decode = function() return { status = "done" } end },
    runAsync = function(argv, callback)
      command, finish = argv, callback
      return true
    end,
    state = {
      get = function(key) return state[key] end,
      set = function(key, value) state[key] = value end,
      watch = function(key, handler) watchers[key] = handler end,
    },
  }
  local ui = setmetatable({}, { __index = function(_, kind)
    return function(props, children) return { kind = kind, props = props, children = children } end
  end })
  local env = loadPanel(api, ui, {
    render = function(value) tree = value; paints += 1 end,
    setWantsSecondTicks = function() end,
  })
  assert(find(tree, "overview.ready"), "hot reload must seed live state")
  assert(find(tree, ipv6).props.maxWidth and find(tree, second))
  local before = paints
  find(tree, "tab.traffic").props.onClick()
  assert(paints == before + 1 and find(tree, "tab.traffic").props.selected)
  assert(find(tree, "Firefox") and not find(tree, "panel.listening_ports"))
  local function graphCard(node)
    if node.children and node.children[2] and node.children[2].kind == "graph" then return node end
    for _, child in ipairs(node.children or {}) do
      local found = graphCard(child)
      if found then return found end
    end
  end
  local graph = graphCard(tree)
  assert(graph.children[2].props.values[1] == 16 / 10000 and graph.children[2].props.values2[1] == 32 / 10000)
  assert(find(graph.children[3].children[1], "panel.upload  16 B/s"))
  assert(find(graph.children[3].children[2], "panel.download  32 B/s"))
  watchers.listeners()
  assert(paints == before + 1, "socket updates must not repaint the Traffic tab")

  local function workloadRows(node, rows)
    if node.props and node.props.onHover then table.insert(rows, node) end
    for _, child in ipairs(node.children or {}) do workloadRows(child, rows) end
    return rows
  end
  local function fullName(node)
    if node.props and node.props.text == service.label and node.props.maxLines ~= 1 then return true end
    for _, child in ipairs(node.children or {}) do
      if fullName(child) then return true end
    end
    return false
  end
  local rows = workloadRows(tree, {})
  assert(rows[2].children[2].props.text == "16 B/s" and rows[2].children[3].props.text == "32 B/s")
  local function rateHeader(node)
    if node.children and node.children[1] and node.children[1].props.text == "traffic.workload" then return node end
    for _, child in ipairs(node.children or {}) do
      local found = rateHeader(child)
      if found then return found end
    end
  end
  local rateColumns = rateHeader(tree).children
  assert(rateColumns[2].props.text == "panel.upload" and rateColumns[3].props.text == "panel.download")
  env[rows[2].props.onHover]("true", rows[2].props.key)
  state.workloads.rows = { service, app }
  watchers.workloads()
  local hovered = workloadRows(tree, {})[2].props
  assert(hovered.key == "workload-" .. service.key and hovered.onHover == rows[2].props.onHover)
  now = 3999
  env.update()
  assert(not fullName(tree))
  now = 4000
  env.update()
  assert(fullName(tree), "three-second hover shows the full name")
  env[hovered.onHover]("false", hovered.key)
  env.update()
  assert(workloadRows(tree, {})[1].props.key == "workload-" .. service.key)
  assert(not fullName(tree))
  workloadRows(tree, {})[1].props.onClick()
  assert(fullName(tree), "click expands the full name immediately")
  state.workloads.rows = { app, service }
  watchers.workloads()
  assert(workloadRows(tree, {})[1].props.key == "workload-" .. service.key)
  assert(find(tree, "traffic.action_pause") and find(tree, "traffic.action_kill"))
  assert(not find(tree, "traffic.copy_name") and not find(tree, "traffic.operations"))
  find(tree, "traffic.action_pause").props.onClick()
  assert(command[7] == "pause" and not find(tree, "traffic.confirm"))
  finish({ exitCode = 0, stdout = "{}" })
  service.actions[1] = "resume"
  watchers.workloads()
  find(tree, "traffic.action_resume").props.onClick()
  assert(command[7] == "resume")
  finish({ exitCode = 0, stdout = "{}" })
  command = nil
  find(tree, "traffic.action_restart").props.onClick()
  assert(not command, "choosing an action still requires confirmation")
  controlScript = "updated control script"
  find(tree, "traffic.confirm").props.onClick()
  assert(command[3] == controlScript, "unit action uses the current script after a path-source update")
  assert(command[4] == "control" and command[5] == service.key and command[6] == service.identity and command[7] == "restart")
  finish({ exitCode = 0, stdout = "{}" })
  assert(find(tree, "traffic.operation_done"))
  find(tree, "traffic.unpin").props.onClick()
  assert(workloadRows(tree, {})[2].props.key == "workload-" .. service.key)
  report("ok - workload hover and expansion show the full name, preserve position and confirm actions")

  find(tree, "tab.ports").props.onClick()
  assert(find(tree, "panel.listening_ports") and not find(tree, "traffic.uplinks"))
  assert(find(tree, ipv6).props.maxWidth and find(tree, second))
  assert(state.scan == 0)
  find(tree, "tab.wifi").props.onClick()
  assert(find(tree, "Office") and find(tree, "Saved Wi-Fi"))
  assert(state["wifi.request"].action == "scan" and not state["wifi.request"].rescan)
  local scan = find(tree, "wifi.scan")
  assert(scan and scan.props.enabled, "an enabled Wi-Fi page has an explicit Scan button")
  scan.props.onClick()
  assert(state["wifi.request"].rescan)
  watchers["wifi.password_prompt"]({ ssid = "Office" })
  local input = find(tree, "wifi.password_placeholder", "placeholder")
  assert(input and input.props.password)
  input.props.onSubmit("test-password")
  local request = state["wifi.request"]
  assert(request.action == "join" and request.password == "test-password")
  input.props.onSubmit("test-password")
  assert(state["wifi.request"] == request and not find(tree, "wifi.password_placeholder", "placeholder"))
  state["wifi.state"].radio = "disabled"
  watchers["wifi.state"]()
  find(tree, "wifi.forget").props.onClick()
  assert(state["wifi.request"] == request, "forgetting a connection requires confirmation")
  find(tree, "wifi.forget_confirm").props.onClick()
  assert(state["wifi.request"].action == "forget" and state["wifi.request"].uuid == "test")
  assert(not find(tree, "overview.policy"))
  find(tree, "tab.hotspot").props.onClick()
  assert(find(tree, "hotspot.title") and find(tree, "ap0") and not find(tree, "Office"))
  assert(find(tree, ipv6).props.maxWidth and find(tree, second))
  watchers["network.state"]()
  assert(find(tree, "hotspot.neighbors"))
  env.onClose()
  assert(state["panel.view"] == "closed")
  report("ok - Overview, Wi-Fi, Hotspot, Traffic and Ports render independently")
end
