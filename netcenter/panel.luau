--!nonstrict

local rates = require("./rates.luau")
local net = require("./net.luau")

local activeTab = "overview"
local GRAPH_MIN_PEAK = 10000
local snapshot, traffic, workloads, listeners, scanError, wifi, hotspot
local wifiPasswordSsid, wifiPassword, manualSsid, manualPassword = nil, "", "", ""
local wifiPasswordHidden = false
local forgetWifiUuid
local wifiGen = 0
local render
local workloadPanel = require("./workload_panel.luau").new(function()
  if activeTab == "traffic" then render() end
end)
local hotspotPanel = require("./hotspot_panel.luau").new(function()
  if activeTab == "hotspot" then render() end
end)

local function tr(key, subst)
  return noctalia.tr(key, subst)
end

local function label(text, color)
  return ui.label({ text = text, fontSize = 12, color = color or "on_surface_variant", maxLines = 3 })
end

local function title(key)
  return ui.label({ text = tr(key), fontSize = 14, fontWeight = "bold" })
end

local function card(children)
  return ui.column({ fill = "surface_container", radius = 12, padding = 14, gap = 8 }, children)
end

local function field(name, value, color)
  return ui.row({ align = "center", gap = 12 }, {
    ui.label({ text = name, fontSize = 12, flexGrow = 1, maxLines = 2 }),
    label(tostring(value), color),
  })
end

local function optionalField(rows, key, value, color)
  if value ~= nil and value ~= "" then
    table.insert(rows, field(tr(key), value, color))
  end
end

local function addressLabels(addresses)
  local rows = {}
  for _, address in ipairs(addresses or {}) do
    table.insert(rows, ui.label({
      text = address, fontFamily = "monospace", fontSize = 11,
      color = "on_surface_variant", maxWidth = 360, maxLines = 2,
    }))
  end
  return rows
end

local function addressField(rows, key, addresses)
  local values = addressLabels(addresses)
  if #values == 0 then return end
  table.insert(values, 1, label(tr(key), "on_surface"))
  table.insert(rows, ui.column({ gap = 3, align = "start" }, values))
end

local function linkCard()
  local rows = { title("overview.links") }
  for _, link in ipairs(snapshot.uplinks or {}) do
    local active = snapshot.primary and snapshot.primary.device == link.device
    local status = if active then tr("overview.primary") elseif link.connected then tr("overview.connected") else tr("overview.disconnected")
    local name = link.device .. " · " .. tr("overview." .. link.live.kind)
    table.insert(rows, field(name, status, if active then "primary" else nil))
    addressField(rows, "tooltip.ipv4", link.live.ipv4_addresses)
    addressField(rows, "tooltip.ipv6", link.live.ipv6_addresses)
    if (link.live.ipv4_gateway or "") ~= "" then
      addressField(rows, "tooltip.gateway", { link.live.ipv4_gateway })
    end
  end
  if #rows == 1 then
    table.insert(rows, label(tr(if snapshot.links_available then "overview.no_uplinks" else "overview.links_unavailable")))
  end
  return card(rows)
end

local function proxyCard(proxy)
  local rows = { title("overview.policy") }
  local modes = { direct = "overview.mode_direct", proxy = "overview.mode_proxy", blocked = "overview.mode_blocked" }
  if not proxy then
    table.insert(rows, label(tr("overview.proxy_unavailable")))
    return card(rows)
  end
  local status = if proxy.alarm then "overview.alarm"
    elseif proxy.ready and proxy.reason == "rules-degraded" then "overview.degraded"
    elseif proxy.ready then "overview.ready"
    elseif proxy.mode == "blocked" then "overview.protected"
    else "overview.not_ready"
  table.insert(rows, field(tr("overview.health"), tr(status), if proxy.alarm then "error" elseif proxy.ready then "primary" else "tertiary"))
  table.insert(rows, field(tr("overview.mode"), tr(modes[proxy.mode] or "overview.unknown")))
  if proxy.target ~= proxy.mode then
    table.insert(rows, field(tr("overview.requested_mode"), tr(modes[proxy.target] or "overview.unknown")))
  end
  if proxy.mode ~= "direct" then
    optionalField(rows, "overview.routing_requested", proxy.routing_requested)
    optionalField(rows, "overview.routing_applied", proxy.routing_applied)
    optionalField(rows, "overview.routing_phase", proxy.routing_phase)
    optionalField(rows, "overview.core_mode", proxy.core_mode)
  end
  optionalField(rows, "overview.relay_mode", proxy.relay_mode)
  optionalField(rows, "overview.firewall", proxy.verification)
  local observation = (proxy.observations or {}).verification
  if observation and (not observation.fresh or not observation.generation_matches) then
    table.insert(rows, label(tr("overview.firewall_stale"), "tertiary"))
  end
  local lease = proxy.authorization_lease or {}
  if lease.required then
    optionalField(rows, "overview.lease", if lease.active then tr("overview.seconds", { seconds = lease.remaining or 0 }) else tr("overview.lease_inactive"),
      if lease.active then "primary" else "error")
  end
  for _, reason in ipairs(proxy.reasons or {}) do
    table.insert(rows, label(reason, "tertiary"))
  end
  return card(rows)
end

local function pathsCard(proxy)
  local rows = { title("overview.paths") }
  for _, key in ipairs({ "core", "transparent", "relay", "dns", "strict", "loopback" }) do
    local path = (proxy.paths or {})[key]
    if path then
      table.insert(rows, field(tr("overview.path_" .. key), tr(if path.ready then "overview.ready" else "overview.not_ready"),
        if path.ready then "primary" else "tertiary"))
    end
  end
  optionalField(rows, "overview.dns_mode", proxy.dns_mode)
  optionalField(rows, "overview.dns_validation", proxy.dns_validation)
  if proxy.mode == "direct" then
    optionalField(rows, "overview.dns_encryption", proxy.dns_encryption)
    optionalField(rows, "overview.dns_local", proxy.dns_local)
    optionalField(rows, "overview.dns_transport", proxy.dns_transport)
  end
  local capabilities = proxy.capabilities or {}
  optionalField(rows, "overview.udp", capabilities.udp)
  local checks = (proxy.application_health or {}).checks or {}
  for _, key in ipairs({ "system-dns", "rules-https", "strict-connect", "strict-https" }) do
    optionalField(rows, "overview.check_" .. key, checks[key], if checks[key] == "failed" then "error" else nil)
  end
  return card(rows)
end

local function servicesCard()
  local rows = { title("overview.services") }
  local names = {}
  for name in pairs(snapshot.units or {}) do table.insert(names, name) end
  table.sort(names)
  for _, name in ipairs(names) do
    local state = snapshot.units[name]
    table.insert(rows, field(name, state, if state == "failed" then "error" elseif state == "active" then "primary" else nil))
  end
  if #names == 0 then table.insert(rows, label(tr("overview.units_unavailable"))) end
  return card(rows)
end

local function num(value)
  return tonumber(value) or 0
end

local function trafficColors()
  return noctalia.getConfig("traffic_download_color") or "primary",
      noctalia.getConfig("traffic_upload_color") or "secondary"
end

local function trafficGraph()
  local rxHistory = (type(traffic) == "table" and traffic.rxHistory) or {}
  local txHistory = (type(traffic) == "table" and traffic.txHistory) or {}
  local peak = GRAPH_MIN_PEAK
  for i = 1, math.max(#rxHistory, #txHistory) do
    peak = math.max(peak, num(rxHistory[i]), num(txHistory[i]))
  end
  local rx, tx = {}, {}
  for i = 1, #rxHistory do
    rx[i] = num(rxHistory[i]) / peak
  end
  for i = 1, #txHistory do
    tx[i] = num(txHistory[i]) / peak
  end
  local downloadColor, uploadColor = trafficColors()
  return ui.graph({
    values = tx,
    values2 = rx,
    color = uploadColor,
    color2 = downloadColor,
    fillOpacity = 0.15,
    height = 56,
  })
end

local function legend(glyph: string, label: string, bytesPerSecond, color: string)
  return ui.row({ gap = 4, align = "center" }, {
    ui.glyph({ name = glyph, size = 12, color = color }),
    ui.label({
      text = label .. "  " .. rates.full(num(bytesPerSecond)),
      fontSize = 11,
      fontFamily = "monospace",
      color = color,
    }),
  })
end

local function trafficCard()
  local downloadColor, uploadColor = trafficColors()
  return ui.column({ fill = "surface_container", radius = 12, padding = 14, gap = 8 }, {
    ui.row({ gap = 8, align = "center" }, {
      ui.label({ text = tr("traffic.uplinks"), fontSize = 13, color = "on_surface_variant", flexGrow = 1 }),
    }),
    trafficGraph(),
    ui.row({ gap = 16, align = "center" }, {
      legend("upload-speed", tr("panel.upload"), traffic.tx, uploadColor),
      legend("download-speed", tr("panel.download"), traffic.rx, downloadColor),
    }),
  })
end

local function listenerRow(listener)
  local metadata = { string.upper(listener.proto) }
  if listener.pid > 0 then table.insert(metadata, tr("panel.pid", { pid = listener.pid })) end
  local header = ui.row({ gap = 12, align = "center" }, {
    ui.label({ text = string.format("%-5d", listener.port), fontSize = 16, fontFamily = "monospace", color = "primary" }),
    ui.column({ gap = 2, flexGrow = 1 }, {
      ui.label({ text = listener.process ~= "" and listener.process or tr("panel.unknown_process"), maxWidth = 240, maxLines = 1 }),
      label(table.concat(metadata, " · ")),
    }),
    label(tr(if listener.localOnly then "panel.local" else "panel.non_loopback"),
      if listener.localOnly then nil else "tertiary"),
  })
  local rows = addressLabels(listener.addresses)
  table.insert(rows, 1, header)
  return ui.column({ key = listener.key, fill = "surface", radius = 8, padding = 8, gap = 4 }, rows)
end

local function portsCard()
  local rows = { title("panel.listening_ports"), label(tr("panel.port_scope")) }
  if scanError then table.insert(rows, label(tr("panel.scan_error"), "error")) end
  if #listeners == 0 and not scanError then table.insert(rows, label(tr("panel.no_ports"))) end
  for _, listener in ipairs(listeners) do table.insert(rows, listenerRow(listener)) end
  return card(rows)
end

local function hotspotCard()
  local rows = { title("hotspot.title") }
  local hotspot = snapshot.hotspot
  if not hotspot then
    table.insert(rows, label(tr("hotspot.unavailable")))
    return card(rows)
  end
  optionalField(rows, "hotspot.policy", tr(if hotspot.enabled then "hotspot.enabled" else "hotspot.disabled"))
  optionalField(rows, "hotspot.interface", hotspot.interface)
  optionalField(rows, "hotspot.uplink", hotspot.uplink)
  optionalField(rows, "hotspot.subnet", hotspot.subnet)
  optionalField(rows, "hotspot.gateway", hotspot.address)
  local link = if hotspot.present == nil then "overview.unknown" elseif not hotspot.present then "hotspot.absent"
    elseif hotspot.carrier then "hotspot.carrier" elseif hotspot.up then "hotspot.no_carrier" else "hotspot.down"
  optionalField(rows, "hotspot.link", tr(link))
  addressField(rows, "hotspot.live_addresses", hotspot.addresses)
  local mode = snapshot.proxy and snapshot.proxy.mode
  local egress
  if not hotspot.enabled then egress = "hotspot.disabled"
  elseif mode == "direct" then egress = "hotspot.direct"
  elseif mode == "proxy" and hotspot.transparent then egress = "hotspot.transparent"
  elseif mode == "proxy" or mode == "blocked" then egress = "hotspot.blocked"
  else egress = "overview.unknown" end
  optionalField(rows, "hotspot.egress", tr(egress))
  return card(rows)
end

local function neighborsCard()
  local hotspot = snapshot.hotspot or {}
  local rows = { title("hotspot.neighbors"), label(tr("hotspot.neighbor_note")) }
  if hotspot.neighbors == nil then
    table.insert(rows, label(tr("hotspot.neighbors_unavailable")))
  elseif #hotspot.neighbors == 0 then
    table.insert(rows, label(tr("hotspot.neighbors_empty")))
  else
    for _, neighbor in ipairs(hotspot.neighbors) do
      table.insert(rows, field(neighbor.address, neighbor.state))
    end
  end
  return card(rows)
end

local function wifiRequest(value)
  noctalia.state.set("wifi.request", value)
end

local function clearWifiInputs()
  wifiPasswordSsid, wifiPassword, manualSsid, manualPassword = nil, "", "", ""
  wifiPasswordHidden = false
  forgetWifiUuid = nil
  wifiGen += 1
end

local function securityGlyph(network)
  if net.isOpenNetwork(network.security) then
    return "lock-open"
  end
  return "lock"
end

local function networkDetail(network, saved)
  local parts = { net.isOpenNetwork(network.security) and tr("wifi.open") or network.security }
  if network.aps > 1 then
    table.insert(parts, tr("wifi.aps", { count = network.aps }))
  end
  if net.isEnterprise(network.security) then
    table.insert(parts, tr("wifi.enterprise_short"))
  end
  if saved then
    table.insert(parts, tr("wifi.saved"))
  end
  return table.concat(parts, " · ")
end

local function submitWifiPassword(network, secret)
  if wifi.operation or wifiPasswordSsid ~= network.ssid or type(secret) ~= "string" or secret == "" then return end
  local hidden = wifiPasswordHidden
  wifiPasswordSsid = nil
  wifiPassword = ""
  wifiPasswordHidden = false
  wifiGen += 1
  wifiRequest({ action = "join", ssid = network.ssid, password = secret, hidden = hidden })
  render()
end

local function passwordRow(network)
  return ui.row({ gap = 6, align = "center", padding = 6, radius = 6, fill = "surface_container/0.35" }, {
    ui.input({
      key = "wifi-pw:" .. network.ssid .. ":" .. tostring(wifiGen),
      value = "",
      placeholder = tr("wifi.password_placeholder"),
      fontSize = 12,
      controlSize = "sm",
      password = true,
      submitOnEnter = true,
      focus = true,
      flexGrow = 1,
      onChange = function(text)
        wifiPassword = tostring(text)
      end,
      onSubmit = function(secret) submitWifiPassword(network, secret) end,
    }),
    ui.button({
      text = tr("wifi.connect"),
      glyph = "check",
      variant = "primary",
      controlSize = "sm",
      onClick = function() submitWifiPassword(network, wifiPassword) end,
    }),
    ui.button({
      glyph = "x",
      variant = "ghost",
      controlSize = "sm",
      tooltip = tr("wifi.cancel"),
      onClick = function()
        wifiPasswordSsid = nil
        wifiPassword = ""
        wifiPasswordHidden = false
        wifiGen = wifiGen + 1
        render()
      end,
    }),
  })
end

local function networkRow(network)
  local saved = type(wifi.saved) == "table" and wifi.saved[network.ssid] ~= nil
  local enterprise = net.isEnterprise(network.security)
  local locked = wifi.operation ~= nil
  local busyLabel = network.in_use and tr("wifi.connected") or tr("wifi.connect")

  local children = {
    ui.row({ gap = 8, align = "center" }, {
      ui.glyph({
        name = "antenna-bars-" .. tostring(net.signalBars(network.signal)),
        size = 16,
        color = network.in_use and "primary" or "on_surface_variant",
      }),
      ui.column({ gap = 0, flexGrow = 1 }, {
        ui.label({ text = network.ssid, fontSize = 12, maxLines = 1, fontWeight = network.in_use and "bold" or "normal" }),
        ui.label({ text = networkDetail(network, saved), fontSize = 10, color = "on_surface_variant", maxLines = 1 }),
      }),
      ui.glyph({ name = securityGlyph(network), size = 13, color = "on_surface_variant" }),
      ui.label({
        text = tostring(network.signal) .. "%",
        fontSize = 10,
        width = 42,
        textAlign = "end",
        color = "on_surface_variant",
      }),
      ui.button({
        text = busyLabel,
        variant = network.in_use and "secondary" or "outline",
        controlSize = "sm",
        enabled = not locked and not network.in_use and (saved or not enterprise),
        onClick = function()
          if enterprise and not saved then
            return
          end
          if net.needsPassword(network.security) and not saved then
            -- Ask for the secret before touching the radio.
            wifiPasswordSsid = network.ssid
            wifiPassword = ""
            wifiPasswordHidden = false
            wifiGen = wifiGen + 1
            render()
            return
          end
          wifiRequest({ action = "join", ssid = network.ssid })
        end,
      }),
    }),
  }
  if wifiPasswordSsid == network.ssid then
    table.insert(children, passwordRow(network))
  end
  return ui.column({ gap = 4 }, children)
end

local function manualRow()
  local connect = function()
    if manualSsid == "" or wifi.operation then
      return
    end
    wifiRequest({ action = "join", ssid = manualSsid, password = manualPassword, hidden = true })
    manualSsid = ""
    manualPassword = ""
    wifiGen = wifiGen + 1
    render()
  end
  local locked = wifi.operation ~= nil
  return ui.column({ gap = 4, padding = 6, radius = 6, fill = "surface_container/0.2" }, {
    ui.label({ text = tr("wifi.manual"), fontSize = 10, color = "on_surface_variant" }),
    ui.row({ gap = 6, align = "center" }, {
      ui.input({
        key = "manual-ssid:" .. tostring(wifiGen),
        value = "",
        placeholder = tr("wifi.manual_placeholder"),
        fontSize = 12,
        controlSize = "sm",
        flexGrow = 1,
        enabled = not locked,
        onChange = function(text)
          manualSsid = tostring(text)
          render()
        end,
        onSubmit = connect,
      }),
      ui.input({
        key = "manual-pw:" .. tostring(wifiGen),
        value = "",
        placeholder = tr("wifi.password"),
        fontSize = 12,
        controlSize = "sm",
        password = true,
        flexGrow = 1,
        enabled = not locked,
        onChange = function(text)
          manualPassword = tostring(text)
          render()
        end,
        onSubmit = connect,
      }),
      ui.button({
        glyph = "arrow-right",
        variant = "outline",
        controlSize = "sm",
        tooltip = tr("wifi.connect"),
        enabled = not locked and manualSsid ~= "",
        onClick = connect,
      }),
    }),
  })
end

local function wifiCards()
  local radioOn = wifi.radio == "enabled"
  local scanning = wifi.operation == "scan"
  local locked = wifi.operation ~= nil
  local rows = { title("wifi.section") }
  if wifi.available == false then
    table.insert(rows, label(tr("wifi.unavailable"), "error"))
    return { card(rows) }
  end
  table.insert(rows, ui.row({ align = "center", gap = 8 }, {
    ui.label({ text = tr("panel.wifi_radio"), flexGrow = 1 }),
    ui.toggle({
      key = "radio-wifi", checked = radioOn, enabled = wifi.radio ~= nil and not locked,
      onChange = function(value)
        wifiRequest({ action = "radio", on = tostring(value) == "true" })
      end,
    }),
  }))
  if wifi.message then table.insert(rows, label(wifi.message, "error")) end
  if locked then
    table.insert(rows, label(tr(if scanning then "wifi.scanning" else "wifi.connecting")))
  elseif wifi.radio ~= nil and not radioOn then
    table.insert(rows, label(tr("wifi.radio_off")))
  end

  local profiles = { title("wifi.profiles") }
  for _, connection in ipairs(wifi.connections or {}) do
    if connection.client then
      local action = if connection.active then "down" else "up"
      local row = ui.row({ gap = 8, align = "center" }, {
        ui.column({ flexGrow = 1, gap = 2 }, {
          ui.label({ text = connection.name, fontSize = 12, maxLines = 1 }),
          label(connection.active and tr("wifi.on_device", { device = connection.device or "" }) or tr("wifi.saved")),
        }),
        ui.button({
          text = tr(if connection.active then "wifi.disconnect" else "wifi.connect"),
          variant = "outline", controlSize = "sm", enabled = radioOn and not locked,
          onClick = function() wifiRequest({ action = action, uuid = connection.uuid }) end,
        }),
        ui.button({
          text = tr("wifi.forget"), variant = "outline", controlSize = "sm", enabled = not locked,
          onClick = function()
            if locked then return end
            forgetWifiUuid = connection.uuid
            render()
          end,
        }),
      })
      local content = { row }
      if forgetWifiUuid == connection.uuid then
        table.insert(content, label(tr(if connection.active then "wifi.confirm_forget_active" else "wifi.confirm_forget")))
        table.insert(content, ui.row({ gap = 8, align = "center" }, {
          ui.button({
            text = tr("wifi.forget_confirm"), variant = "destructive", controlSize = "sm", enabled = not locked,
            onClick = function()
              if forgetWifiUuid ~= connection.uuid or wifi.operation then return end
              forgetWifiUuid = nil
              wifiRequest({ action = "forget", uuid = connection.uuid })
              render()
            end,
          }),
          ui.button({
            text = tr("wifi.cancel"), variant = "ghost", controlSize = "sm",
            onClick = function()
              forgetWifiUuid = nil
              render()
            end,
          }),
        }))
      end
      table.insert(profiles, ui.column({ key = connection.uuid, gap = 5 }, content))
    end
  end
  local nearby = { ui.row({ gap = 8, align = "center" }, {
    ui.label({ text = tr("wifi.nearby"), fontSize = 14, fontWeight = "bold", flexGrow = 1 }),
    ui.button({
      text = tr("wifi.scan"), glyph = "refresh", variant = "outline", controlSize = "sm",
      enabled = radioOn and not locked,
      onClick = function() wifiRequest({ action = "scan", rescan = true }) end,
    }),
  }) }
  local hasPasswordRow = false
  for _, network in ipairs(wifi.networks or {}) do
    if wifiPasswordSsid == network.ssid then hasPasswordRow = true end
    table.insert(nearby, networkRow(network))
  end
  if #nearby == 1 then table.insert(nearby, label(tr("wifi.empty_hint"))) end
  local children = { card(rows) }
  if #profiles > 1 then table.insert(children, card(profiles)) end
  if radioOn then
    table.insert(children, card(nearby))
    if wifiPasswordSsid and not hasPasswordRow then
      table.insert(children, card({ label(wifiPasswordSsid), passwordRow({ ssid = wifiPasswordSsid }) }))
    end
    table.insert(children, manualRow())
  end
  return children
end

local function refreshTab()
  if activeTab == "wifi" then
    wifiRequest({ action = "scan", rescan = true })
  elseif activeTab == "hotspot" then
    noctalia.state.set("hotspot.request", { action = "refresh" })
    noctalia.state.set("network.request", { action = "refresh" })
  elseif activeTab == "overview" then
    noctalia.state.set("network.request", { action = "refresh" })
  elseif activeTab == "ports" then
    noctalia.state.set("scan", 0)
  else
    noctalia.state.set("panel.view", "traffic")
  end
end

local function tabButton(id)
  return ui.button({
    text = tr("tab." .. id), variant = "ghost", controlSize = "sm", selected = activeTab == id,
    onClick = function()
      if activeTab == "wifi" and id ~= "wifi" then clearWifiInputs() end
      if activeTab == "hotspot" and id ~= "hotspot" then hotspotPanel.reset() end
      if activeTab == "traffic" and id ~= "traffic" then workloadPanel.reset() end
      activeTab = id
      panel.setWantsSecondTicks(id == "traffic")
      noctalia.state.set("panel.view", id)
      if id == "wifi" then wifiRequest({ action = "scan" }) end
      if id == "ports" or id == "hotspot" then refreshTab() end
      render()
    end,
  })
end

function render()
  local header = ui.row({ align = "center", gap = 8 }, {
    ui.glyph({ name = "network", size = 20, color = "primary" }),
    ui.label({ text = tr("title"), fontSize = 16, fontWeight = "bold", flexGrow = 1 }),
    ui.button({ glyph = "refresh", variant = "ghost", tooltip = tr("panel.refresh"), onClick = refreshTab }),
    ui.button({ glyph = "settings", variant = "ghost", tooltip = tr("panel.settings"), onClick = function()
      noctalia.openSettings()
    end }),
    ui.button({ glyph = "x", variant = "ghost", tooltip = tr("panel.close"), onClick = function() panel.close() end }),
  })
  local children
  if activeTab == "traffic" then
    local uplinks = if traffic.rx ~= nil then trafficCard() else card({
      title("traffic.uplinks"), label(tr(if traffic.status == "paused" then "traffic.paused" else "traffic.sampling")),
    })
    local down, up = trafficColors()
    children = { uplinks, workloadPanel.render(workloads, down, up) }
  elseif activeTab == "ports" then
    children = { portsCard() }
  elseif activeTab == "wifi" then
    children = wifiCards()
  elseif activeTab == "hotspot" then
    children = {
      hotspotPanel.render(hotspot),
      if (hotspot.status or {}).security_modes then hotspotPanel.renderClients(hotspot) else neighborsCard(),
      hotspotCard(),
    }
  else
    children = { linkCard(), proxyCard(snapshot.proxy) }
    if snapshot.proxy then table.insert(children, pathsCard(snapshot.proxy)) end
    table.insert(children, servicesCard())
  end
  panel.render(ui.column({ flexGrow = 1, gap = 10, padding = 10 }, {
    header,
    ui.row({ gap = 4, align = "center" }, {
      tabButton("overview"), tabButton("wifi"), tabButton("hotspot"), tabButton("traffic"), tabButton("ports"),
    }),
    ui.scroll({ key = activeTab, flexGrow = 1, gap = 10 }, children),
  }))
end

local function readState()
  snapshot = noctalia.state.get("network.state") or {}
  traffic = noctalia.state.get("traffic") or {}
  workloads = noctalia.state.get("workloads") or {}
  listeners = noctalia.state.get("listeners") or {}
  scanError = noctalia.state.get("scan_error") == true
  wifi = noctalia.state.get("wifi.state") or {}
  hotspot = noctalia.state.get("hotspot.state") or {}
end

function onOpen()
  activeTab = "overview"
  workloadPanel.reset()
  panel.setWantsSecondTicks(false)
  readState()
  noctalia.state.set("panel.view", activeTab)
  refreshTab()
  render()
end

function onClose()
  workloadPanel.reset()
  hotspotPanel.reset()
  panel.setWantsSecondTicks(false)
  clearWifiInputs()
  noctalia.state.set("panel.view", "closed")
end

function update()
  workloadPanel.update()
end

function onWorkloadHover(inside, key)
  if activeTab == "traffic" then workloadPanel.hover(inside, key) end
end

local views = {
  ["network.state"] = "overview", ["wifi.state"] = "wifi", traffic = "traffic", workloads = "traffic",
  ["hotspot.state"] = "hotspot",
  listeners = "ports", scan_error = "ports",
}
noctalia.state.watch("wifi.password_prompt", function(prompt)
  if activeTab ~= "wifi" or type(prompt) ~= "table" or type(prompt.ssid) ~= "string" then return end
  readState()
  wifiPasswordSsid, wifiPassword, wifiPasswordHidden = prompt.ssid, "", prompt.hidden == true
  wifiGen += 1
  render()
end)
for channel, tab in pairs(views) do
  noctalia.state.watch(channel, function()
    readState()
    if activeTab == tab or (channel == "network.state" and activeTab == "hotspot") then render() end
  end)
end

readState()
render()
