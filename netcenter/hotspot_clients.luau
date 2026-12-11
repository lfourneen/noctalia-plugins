--!nonstrict
local M = {}

local function tr(key, substitutions)
  return noctalia.tr("hotspot." .. key, substitutions)
end

local function parseMacs(text)
  local macs = {}
  for mac in text:gmatch("[^,%s]+") do
    mac = mac:lower()
    if not mac:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") or tonumber(mac:sub(1, 2), 16) % 2 ~= 0
        or mac == "00:00:00:00:00:00" then return nil end
    if not table.find(macs, mac) then table.insert(macs, mac) end
  end
  if #macs <= 128 then return macs end
  return nil
end

local function label(text, color)
  return ui.label({ text = text, fontSize = 12, maxLines = 3, color = color or "on_surface_variant" })
end

local function card(children)
  return ui.column({ fill = "surface_container", radius = 12, padding = 14, gap = 8 }, children)
end

function M.new(onChange, request)
  local editor
  local generation = 0

  local function edit(policy)
    generation += 1
    editor = {
      allow_only = policy.allow_only,
      allowed = table.concat(policy.allowed, "\n"), denied = table.concat(policy.denied, "\n"),
      max_clients = tostring(policy.max_clients), upload_mbps = tostring(policy.upload_mbps),
      download_mbps = tostring(policy.download_mbps),
    }
    editor.initial = table.clone(editor)
    onChange()
  end

  local function form(locked)
    local draft = editor
    local function submit()
      if locked or editor ~= draft then return end
      local policy = { allow_only = draft.allow_only, allowed = parseMacs(draft.allowed), denied = parseMacs(draft.denied) }
      local limits = { max_clients = 64, upload_mbps = 10000, download_mbps = 10000 }
      for name, limit in pairs(limits) do
        local value = draft[name]:match("^%s*(%d+)%s*$")
        local number = tonumber(value)
        if not number or number > limit then
          draft.invalid = true
          return onChange()
        end
        policy[name] = number
      end
      if not policy.allowed or not policy.denied then
        draft.invalid = true
        return onChange()
      end
      editor = nil
      request({ action = "client_policy", policy = policy })
      onChange()
    end

    local function input(key, multiline)
      return ui.input({
        key = "hotspot-policy-" .. key .. "-" .. tostring(generation), value = draft.initial[key],
        multiline = multiline, height = if multiline then 64 else nil, enabled = not locked,
        onChange = function(value) draft[key] = value end,
      })
    end

    local rows = {
      ui.row({ gap = 8, align = "center" }, {
        ui.label({ text = tr("allow_only"), flexGrow = 1, fontSize = 12 }),
        ui.toggle({
          checked = draft.allow_only, enabled = not locked,
          onChange = function(value)
            draft.allow_only = value == true or value == "true"
            onChange()
          end,
        }),
      }),
    }
    for _, key in ipairs({ "allowed", "denied" }) do
      table.insert(rows, label(tr(key)))
      table.insert(rows, input(key, true))
    end
    for _, key in ipairs({ "max_clients", "upload_mbps", "download_mbps" }) do
      table.insert(rows, ui.row({ align = "center", gap = 8 }, {
        ui.label({ text = tr(key), flexGrow = 1, fontSize = 12 }), input(key, false),
      }))
    end
    if draft.invalid then table.insert(rows, label(tr("invalid_client_policy"), "error")) end
    table.insert(rows, ui.row({ gap = 8 }, {
      ui.button({ text = tr("save"), variant = "primary", controlSize = "sm", enabled = not locked, onClick = submit }),
      ui.button({ text = tr("cancel"), variant = "ghost", controlSize = "sm", onClick = function()
        editor = nil
        onChange()
      end }),
    }))
    return ui.column({ gap = 6, padding = 8, radius = 8, fill = "surface_container_high" }, rows)
  end

  local function toggleClient(policy, mac, key)
    local updated = table.clone(policy)
    updated[key] = table.clone(policy[key])
    local index = table.find(updated[key], mac)
    if index then table.remove(updated[key], index) else table.insert(updated[key], mac) end
    request({ action = "client_policy", policy = updated })
  end

  local function deviceRow(device, policy, locked)
    local blocked = policy and (table.find(policy.denied, device.mac) or (
      policy.allow_only and not table.find(policy.allowed, device.mac)
    ))
    local details = {
      ui.label({ text = device.mac, fontFamily = "monospace", fontSize = 12 }),
    }
    for _, address in ipairs(device.addresses or {}) do
      table.insert(details, ui.label({
        text = address, fontFamily = "monospace", fontSize = 11, maxWidth = 360, maxLines = 2,
      }))
    end
    if #(device.addresses or {}) == 0 then table.insert(details, label(tr("address_pending"))) end
    if device.signal then table.insert(details, label(tostring(device.signal) .. " dBm")) end
    if blocked then table.insert(details, label(tr("client_blocked"), "tertiary")) end
    if policy then
      table.insert(details, ui.row({ gap = 6 }, {
        ui.button({ text = tr(if table.find(policy.allowed, device.mac) then "remove_allow" else "add_allow"),
          variant = "ghost", controlSize = "sm", enabled = not locked, onClick = function()
            toggleClient(policy, device.mac, "allowed")
          end }),
        ui.button({ text = tr(if table.find(policy.denied, device.mac) then "remove_block" else "add_block"),
          variant = "ghost", controlSize = "sm", enabled = not locked, onClick = function()
            toggleClient(policy, device.mac, "denied")
          end }),
        ui.button({ text = tr("disconnect_client"), variant = "outline", controlSize = "sm", enabled = not locked,
          onClick = function() request({ action = "disconnect", mac = device.mac }) end }),
      }))
    end
    return ui.column({ key = "hotspot-client-" .. device.mac, gap = 4, padding = 8, radius = 6,
      fill = "surface_container_high" }, details)
  end

  local function render(state)
    local status = state.status or {}
    local policy = status.client_policy
    local locked = state.operation ~= nil
    local devices = status.clients
    local header = {
      ui.label({
        text = tr(if devices then "clients_count" else "clients", { count = #(devices or {}) }), fontSize = 14,
        fontWeight = "bold", flexGrow = 1,
      }),
    }
    if policy then
      table.insert(header, ui.button({ text = tr("client_rules"), glyph = "settings", variant = "ghost",
        controlSize = "sm", enabled = not locked, onClick = function() edit(policy) end }))
    end
    local rows = { ui.row({ gap = 8, align = "center" }, header) }
    if not devices then
      table.insert(rows, label(tr("clients_unavailable")))
    elseif #devices == 0 then
      table.insert(rows, label(tr("clients_empty")))
    end
    if editor then table.insert(rows, form(locked or not policy)) end
    for _, device in ipairs(devices or {}) do table.insert(rows, deviceRow(device, policy, locked)) end
    return card(rows)
  end

  return { render = render, reset = function() editor = nil end }
end

return M
