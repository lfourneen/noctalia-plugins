--!nonstrict
local M = {}

function M.new(onChange)
  local editor
  local generation = 0

  local function tr(key)
    return noctalia.tr("hotspot." .. key)
  end

  local function note(key, color)
    return ui.label({ text = tr(key), fontSize = 12, color = color or "on_surface_variant", maxLines = 3 })
  end

  local function request(value)
    noctalia.state.set("hotspot.request", value)
  end

  local clients = require("./hotspot_clients.luau").new(onChange, request)

  local function edit(profile, status)
    generation += 1
    local modes = status.security_modes or { "mixed" }
    local previous = profile and (profile.security or "mixed")
    local chosen = if previous and table.find(modes, previous) then previous else modes[2] or modes[1]
    local draft = {
      uuid = profile and profile.uuid, initial = profile and profile.ssid or "", security = chosen,
      previous = previous, modes = modes, password = "", passwordRevision = 0, revealed = false,
      loadingPassword = profile ~= nil and status.can_read_password == true and previous ~= "open" and previous ~= "unsupported",
    }
    draft.ssid = draft.initial
    editor = draft
    if draft.loadingPassword then
      local function received(result)
        if editor ~= draft then return end
        local ok, reply = pcall(noctalia.json.decode, result.stdout or "")
        if result.exitCode == 0 and not result.timedOut and ok and type(reply) == "table" and type(reply.password) == "string" then
          draft.password = reply.password
        else
          draft.error = "secret_unavailable"
        end
        draft.loadingPassword = false
        draft.passwordRevision += 1
        onChange()
      end
      if not noctalia.runAsync({ "hotspotctl", "--json", "secret", profile.uuid }, received, 5500) then
        received({ exitCode = 1 })
      end
    end
    onChange()
  end

  local function reset()
    editor = nil
    clients.reset()
  end

  local function inputForm(locked)
    local draft = editor
    local function submit()
      if locked or draft.loadingPassword or editor ~= draft then return end
      if #draft.ssid > 32 or not draft.ssid:find("%S") or draft.ssid:find("%c") then
        draft.error = "invalid_name"
        return onChange()
      end
      local pw = if draft.security == "open" then "" else draft.password
      local keep = draft.uuid and draft.previous ~= "open" and draft.previous ~= "unsupported" and pw == ""
      if draft.security ~= "open" and not keep and not ((#pw >= 8 and #pw <= 63 and not pw:find("[^ -~]"))
          or (draft.security ~= "wpa3" and #pw == 64 and pw:match("^%x+$"))) then
        draft.error = "invalid_password"
        return onChange()
      end
      editor = nil
      request({ action = if draft.uuid then "edit" else "create", uuid = draft.uuid, ssid = draft.ssid,
        security = draft.security, password = pw })
      onChange()
    end

    local key = tostring(generation)
    local contents = {
      note(if draft.uuid then "edit_profile" else "new_profile", "on_surface"),
      note("ssid"),
      ui.input({
        key = "hotspot-ssid-" .. key, value = draft.initial, enabled = not locked,
        onChange = function(value) draft.ssid = value end,
      }),
    }
    if #draft.modes > 1 then
      local labels = {}
      for _, mode in ipairs(draft.modes) do table.insert(labels, tr("security_" .. mode)) end
      table.insert(contents, note("security"))
      table.insert(contents, ui.select({
        options = labels, selectedIndex = (table.find(draft.modes, draft.security) or 1) - 1,
        enabled = not locked and not draft.loadingPassword,
        onChange = function(value)
          local mode = draft.modes[(tonumber(value) or -1) + 1]
          if not mode then return end
          draft.security = mode
          draft.error = nil
          draft.passwordRevision += 1
          onChange()
        end,
      }))
    end
    if draft.security == "open" then
      table.insert(contents, note("open_access", "tertiary"))
    else
      table.insert(contents, note("password"))
      local revision = if draft.passwordRevision == 0 then "" else "-" .. tostring(draft.passwordRevision)
      table.insert(contents, ui.row({ gap = 6, align = "center" }, {
        ui.input({
          key = "hotspot-password-" .. key .. revision, value = draft.password, password = not draft.revealed,
          flexGrow = 1, submitOnEnter = true, enabled = not locked and not draft.loadingPassword,
          placeholder = tr(if draft.loadingPassword then "loading_password"
            elseif draft.uuid and draft.previous ~= "open" then "keep_password"
            elseif draft.security == "wpa3" then "password_format_wpa3" else "password_format"),
          onChange = function(value) draft.password = value end,
          onSubmit = function(value)
            draft.password = value
            submit()
          end,
        }),
        ui.button({
          glyph = if draft.revealed then "eye-off" else "eye", variant = "ghost", controlSize = "sm",
          tooltip = tr(if draft.revealed then "hide_password" else "show_password"),
          enabled = not locked and not draft.loadingPassword,
          onClick = function()
            draft.revealed = not draft.revealed
            draft.passwordRevision += 1
            onChange()
          end,
        }),
      }))
    end
    table.insert(contents, ui.row({ gap = 8 }, {
        ui.button({ text = tr("save"), glyph = "check", variant = "primary", controlSize = "sm",
          enabled = not locked and not draft.loadingPassword, onClick = submit }),
        ui.button({ text = tr("cancel"), variant = "ghost", controlSize = "sm",
          onClick = function()
            editor = nil
            onChange()
          end }),
    }))
    if draft.error then table.insert(contents, note(draft.error, "error")) end
    return ui.column({ gap = 6, padding = 8, radius = 8, fill = "surface_container_high" }, contents)
  end

  local function render(state)
    local status = state.status or {}
    local locked = state.operation ~= nil
    local contents = {
      ui.row({ gap = 8, align = "center" }, {
        ui.label({ text = tr("controls"), fontSize = 14, fontWeight = "bold", flexGrow = 1 }),
        ui.button({ text = tr("new_profile"), glyph = "plus", variant = "outline", controlSize = "sm",
          enabled = status.configured and not locked or false, onClick = function() edit(nil, status) end }),
      }),
    }
    if locked then table.insert(contents, note("working")) end
    if status.reason then
      table.insert(contents, note(status.reason, "tertiary"))
    elseif not status.configured and not locked then
      table.insert(contents, note("loading"))
    end
    if state.notice and state.notice ~= status.reason then table.insert(contents, note(state.notice)) end
    local profiles = status.profiles or {}
    if status.configured and #profiles == 0 and editor == nil then
      table.insert(contents, note("no_profiles"))
    end
    if editor then table.insert(contents, inputForm(locked or not status.configured)) end
    for _, profile in ipairs(profiles) do
      local active = profile.uuid == status.active
      table.insert(contents, ui.row({
        key = "hotspot-profile-" .. profile.uuid, align = "center", gap = 8, padding = 8, radius = 6,
        fill = "surface_container_high",
      }, {
        ui.column({ flexGrow = 1, gap = 2 }, {
          ui.label({ text = profile.ssid, maxLines = 2 }),
          ui.label({
            text = tr(if active then "active" else "inactive") .. " · " .. tr("security_" .. (profile.security or "mixed")),
            fontSize = 12, maxLines = 2, color = if active then "primary" else "on_surface_variant",
          }),
        }),
        ui.button({ text = tr("edit"), variant = "ghost", controlSize = "sm",
          enabled = not locked, onClick = function() edit(profile, status) end }),
        ui.button({ text = tr(if active then "stop" else "start"), variant = if active then "outline" else "primary",
          controlSize = "sm", enabled = not locked and (active or (status.active == nil and status.reason == nil)),
          onClick = function()
            request({ action = if active then "stop" else "start", uuid = profile.uuid })
          end }),
      }))
    end
    return ui.column({ fill = "surface_container", radius = 12, padding = 14, gap = 8 }, contents)
  end

  return { render = render, renderClients = clients.render, reset = reset }
end

return M
