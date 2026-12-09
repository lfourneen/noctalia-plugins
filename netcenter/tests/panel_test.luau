--!nonstrict
return function(report, loadPanel)
  local tree, paints = nil, 0
  local function find(node, text)
    if type(node) ~= "table" then return nil end
    if node.props and node.props.text == text then return node end
    for _, child in ipairs(node.children or {}) do
      local found = find(child, text)
      if found then return found end
    end
    return nil
  end
  local ipv6 = "2001:0db8:1111:2222:3333:4444:5555:6666"
  local second = "2001:0db8:1111:2222:3333:4444:5555:7777"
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
    traffic = { rx = 0, tx = 0 },
    workloads = { status = "ready", rows = { { key = "app", label = "Firefox", rx = 1024, tx = 256 } } },
    listeners = { { key = "tcp:80:0", proto = "tcp", port = 80, pid = 0, process = "", addresses = { ipv6, second } } },
  }
  local watchers = {}
  local api = {
    tr = function(key) return key end,
    getConfig = function() return nil end,
    state = {
      get = function(key) return state[key] end,
      set = function(key, value) state[key] = value end,
      watch = function(key, handler) watchers[key] = handler end,
    },
  }
  local ui = setmetatable({}, { __index = function(_, kind)
    return function(props, children) return { kind = kind, props = props, children = children } end
  end })
  local env = loadPanel(api, ui, { render = function(value) tree = value; paints += 1 end })
  assert(find(tree, "overview.ready"), "hot reload must seed live state")
  assert(find(tree, ipv6).props.maxWidth and find(tree, second))
  local before = paints
  find(tree, "tab.traffic").props.onClick()
  assert(paints == before + 1 and find(tree, "tab.traffic").props.selected)
  assert(find(tree, "Firefox") and not find(tree, "panel.listening_ports"))
  watchers.listeners()
  assert(paints == before + 1, "socket updates must not repaint the Traffic tab")
  find(tree, "tab.ports").props.onClick()
  assert(find(tree, "panel.listening_ports") and not find(tree, "traffic.uplinks"))
  assert(find(tree, ipv6).props.maxWidth and find(tree, second))
  assert(state.scan == 0)
  find(tree, "tab.wifi").props.onClick()
  assert(find(tree, "Office") and find(tree, "Saved Wi-Fi"))
  assert(state["wifi.request"].action == "scan" and not state["wifi.request"].rescan)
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
