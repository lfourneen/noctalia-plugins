--!nonstrict
local rates = require("./rates.luau")
local PAGE_SIZE = 16
local HOVER_MS = 3000
local ACTION_MS = 52000
local ROW_PREFIX = "workload-"

local M = {}

local function tr(key, values)
  return noctalia.tr("traffic." .. key, values)
end

local function caption(text, color)
  return ui.label({ text = text, fontSize = 12, color = color or "on_surface_variant", maxWidth = 400 })
end

local function heading(text)
  return ui.label({ text = text, fontSize = 14, fontWeight = "bold", flexGrow = 1 })
end

local function rateCell(value, color)
  return ui.label({
    text = if value == nil then noctalia.tr("panel.empty") else rates.full(value),
    width = 86, textAlign = "end", fontFamily = "monospace", fontSize = 11, color = color,
  })
end

function M.new(repaint)
  local page = 1
  local displayed = {}
  local frozen, hovered, pinned
  local confirmation, job, outcome

  local function unpin()
    pinned, confirmation = nil, nil
  end

  local function reset()
    page, displayed = 1, {}
    frozen, hovered = nil, nil
    unpin()
  end

  local function complete(operation, value)
    if job ~= operation then return end
    job = nil
    outcome = { key = operation.key, status = value.status, message = value.message }
    repaint()
  end

  local function runAction(row, request)
    if job or confirmation ~= request or row.identity ~= request.identity then return end
    confirmation = nil
    local operation = { key = row.key, startedAt = noctalia.nowMs() }
    job, outcome = operation, nil
    local script = noctalia.readFile("workloads.py")
    if type(script) ~= "string" or script == "" then return complete(operation, { status = "unavailable" }) end
    local argv = { "python3", "-c", script, "control", row.key, row.identity, request.action }
    local started = noctalia.runAsync(argv, function(result)
      if result.timedOut then
        return complete(operation, { status = "timeout" })
      end
      local valid, value = pcall(noctalia.json.decode, result.stdout)
      complete(operation, if valid and type(value) == "table" and result.exitCode == 0
        then value else { status = "failed" })
    end, ACTION_MS)
    if not started then return complete(operation, { status = "failed" }) end
    repaint()
  end

  local function controlMenu(row)
    local children = { caption(row.label, "on_surface") }
    local available = row.identity ~= nil and #(row.actions or {}) > 0
    if available then
      local choices = {}
      for _, action in ipairs(row.actions) do
        table.insert(choices, ui.button({
          text = tr("action_" .. action), variant = "outline", controlSize = "sm", enabled = job == nil,
          onClick = function()
            confirmation = { action = action, identity = row.identity }
            if action == "pause" or action == "resume" then
              return runAction(row, confirmation)
            end
            outcome = nil
            repaint()
          end,
        }))
      end
      table.insert(children, ui.row({ gap = 8, align = "center" }, choices))
    end
    local request = confirmation
    if request and row.identity == request.identity then
      table.insert(children, caption(tr("confirm_" .. request.action)))
      table.insert(children, ui.row({ gap = 8, align = "center" }, {
        ui.button({
          text = tr("confirm"), variant = "destructive", controlSize = "sm", enabled = job == nil,
          onClick = function() runAction(row, request) end,
        }),
        ui.button({ text = tr("cancel"), variant = "ghost", controlSize = "sm", onClick = function()
          confirmation = nil
          repaint()
        end }),
      }))
    end
    if job and job.key == row.key then
      table.insert(children, caption(tr("operation_running")))
    elseif outcome and outcome.key == row.key then
      table.insert(children, caption(tr("operation_" .. outcome.status), if outcome.status == "done" then "primary" else "error"))
      if outcome.message and outcome.message ~= "" then
        table.insert(children, caption(outcome.message))
      end
    elseif not available then
      table.insert(children, caption(tr("operation_unavailable")))
    end
    return ui.column({ gap = 6, padding = 8, fill = "surface", radius = 8 }, children)
  end

  local function rowsFor(sample)
    local rows = sample.rows or {}
    if hovered == nil and pinned == nil then frozen = nil end
    if frozen == nil then return rows end

    local latest = {}
    for _, row in ipairs(rows) do latest[row.key] = row end
    local stable = {}
    for _, before in ipairs(frozen) do
      table.insert(stable, latest[before.key] or {
        key = before.key, label = before.label, infrastructure = before.infrastructure,
      })
    end
    return stable
  end

  local function hover(inside, nodeKey)
    local key = nodeKey:sub(#ROW_PREFIX + 1)
    if inside == "true" then
      if hovered and hovered.key == key then return end
      frozen = frozen or displayed
      hovered = { key = key, startedAt = noctalia.nowMs() }
    elseif hovered and hovered.key == key then
      hovered = nil
    end
  end

  local function workloadRow(row, down, up)
    local selected = pinned == row.key
    local names = { ui.label({ text = row.label, fontSize = 12, maxWidth = 236, maxLines = 1 }) }
    if row.infrastructure then table.insert(names, caption(tr("infrastructure"))) end
    local line = ui.row({
      key = ROW_PREFIX .. row.key, gap = 8, align = "center", padding = 4, radius = 6,
      fill = if selected then "primary/0.12" else "surface/0",
      -- Keep the callback name stable as rates repaint the hovered row.
      onHover = "onWorkloadHover",
      onClick = function()
        if pinned == row.key then
          unpin()
        else
          frozen = frozen or displayed
          pinned, confirmation = row.key, nil
        end
        repaint()
      end,
    }, {
      ui.column({ flexGrow = 1, gap = 2 }, names),
      rateCell(row.tx, up),
      rateCell(row.rx, down),
    })

    local children = { line }
    if selected then
      table.insert(children, controlMenu(row))
    elseif hovered and hovered.key == row.key and hovered.revealed then
      table.insert(children, caption(row.label, "on_surface"))
    end
    return ui.column({ key = row.key, gap = 4 }, children)
  end

  local function render(sample, down, up)
    local status = sample.status or "sampling"
    local rows = rowsFor(sample)
    displayed = rows
    local titleRow = { heading(tr("workloads")) }
    if pinned then
      table.insert(titleRow, ui.button({
        text = tr("unpin"), variant = "ghost", controlSize = "sm", onClick = function()
          unpin()
          repaint()
        end,
      }))
    end
    local children = {
      ui.row({ gap = 8, align = "center" }, titleRow),
      caption(tr("accounting_note")),
    }
    if status ~= "ready" then table.insert(children, caption(tr(status))) end
    if #rows == 0 and status == "ready" then table.insert(children, caption(tr("no_workloads"))) end
    if #rows > 0 then
      table.insert(children, ui.row({ align = "center", gap = 8, paddingH = 4 }, {
        ui.label({ text = tr("workload"), flexGrow = 1, fontSize = 11 }),
        ui.label({ text = noctalia.tr("panel.upload"), width = 86, textAlign = "end", color = up, fontSize = 11 }),
        ui.label({ text = noctalia.tr("panel.download"), width = 86, textAlign = "end", color = down, fontSize = 11 }),
      }))
    end
    local pages = math.max(1, math.ceil(#rows / PAGE_SIZE))
    page = math.min(page, pages)
    for i = (page - 1) * PAGE_SIZE + 1, math.min(#rows, page * PAGE_SIZE) do
      table.insert(children, workloadRow(rows[i], down, up))
    end
    if pages > 1 then
      table.insert(children, ui.row({ align = "center", gap = 8 }, {
        ui.label({ text = tr("page", { page = page, pages = pages }), flexGrow = 1 }),
        ui.button({ glyph = "chevron-left", variant = "ghost", enabled = page > 1,
          tooltip = tr("previous"), onClick = function()
            page = math.max(1, page - 1)
            repaint()
          end }),
        ui.button({ glyph = "chevron-right", variant = "ghost", enabled = page < pages,
          tooltip = tr("next"), onClick = function()
            page = math.min(pages, page + 1)
            repaint()
          end }),
      }))
    end
    return ui.column({ fill = "surface_container", radius = 12, padding = 14, gap = 8 }, children)
  end

  local function update()
    local now = noctalia.nowMs()
    if job and (now < job.startedAt or now - job.startedAt >= ACTION_MS + 2000) then
      complete(job, { status = "timeout" })
    end
    if hovered and now < hovered.startedAt then hovered.startedAt = now end
    if hovered and not hovered.revealed and now - hovered.startedAt >= HOVER_MS then
      hovered.revealed = true
      repaint()
    elseif hovered == nil and pinned == nil and frozen ~= nil then
      repaint()
    end
  end

  return { reset = reset, update = update, render = render, hover = hover }
end

return M
