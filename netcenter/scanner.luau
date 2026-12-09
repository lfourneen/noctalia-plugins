--!nonstrict

local TICK_MS = 1000
local SCAN_TIMEOUT_MS = 10000
local SCAN_WATCHDOG_MS = SCAN_TIMEOUT_MS + 2000
local scanScript = noctalia.readFile("scan_ports.py")
local published = nil
local scanPending = false
local scanStartedAt = 0
local scanGeneration = 0
local scanCount = 0
local nextScanAt = 0
local lastNowMs = 0

-- nowMs() is wall-clock based. If it steps backwards (NTP correction,
-- suspend/resume), every deadline computed from it can sit in the future and
-- freeze sampling, so reset the schedules when that happens.
local function nowMs()
  local now = noctalia.nowMs()
  if now < lastNowMs then
    nextScanAt = 0
  end
  lastNowMs = now
  return now
end

local function scan()
  if scanPending then
    return
  end
  local refresh = noctalia.getConfig("refresh_interval")
  if type(refresh) ~= "number" or refresh <= 0 then
    refresh = 5
  end
  nextScanAt = nowMs() + refresh * 1000
  scanGeneration += 1
  local generation = scanGeneration
  scanPending = true
  scanStartedAt = nowMs()
  local started = noctalia.runAsync({ "python3", "-c", scanScript or "",
    tostring(noctalia.getConfig("include_udp") == true),
    tostring(noctalia.getConfig("hide_system_ports") == true),
    tostring(noctalia.getConfig("only_own_processes") == true),
  }, function(result)
    if generation ~= scanGeneration then
      return -- a watchdog retry owns the current scan
    end
    scanPending = false
    if result.exitCode ~= 0 or result.timedOut then
      noctalia.log(`ss failed: {result.stderr}`)
      noctalia.state.set("scan_error", true)
      return
    end
    scanCount += 1
    local ok, list = pcall(noctalia.json.decode, result.stdout)
    if not ok or type(list) ~= "table" then
      noctalia.state.set("scan_error", true)
      noctalia.log("port collector returned invalid JSON")
      return
    end
    if result.stdout ~= published then
      noctalia.state.set("listeners", list)
      published = result.stdout
    end
    noctalia.state.set("scan_error", false)
  end, SCAN_TIMEOUT_MS)
  if not started then
    scanPending = false
    noctalia.log("ss could not be started; retrying on the next scan interval")
    noctalia.state.set("scan_error", true)
  end
end

function update()
  noctalia.setUpdateInterval(TICK_MS)
  local now = nowMs()
  if scanPending and (now < scanStartedAt or now - scanStartedAt >= SCAN_WATCHDOG_MS) then
    scanPending = false
    scanGeneration += 1
    nextScanAt = 0
    noctalia.state.set("scan_error", true)
    noctalia.log("ss callback overdue; retrying scan")
  end
  if now >= nextScanAt then
    scan()
  end
end

function onConfigChanged()
  nextScanAt = 0
end

noctalia.state.watch("scan", function(delayMs)
  if type(delayMs) ~= "number" or delayMs ~= delayMs then
    return
  end
  delayMs = math.max(0, delayMs)
  nextScanAt = nowMs() + delayMs
  if delayMs == 0 then
    scan()
  else
    noctalia.setUpdateInterval(math.min(delayMs, TICK_MS))
  end
end)

function onIpc(event)
  if event == "refresh" then
    scan()
  elseif event == "status" then
    local ports = noctalia.state.get("listeners") or {}
    noctalia.log(`scanner scans={scanCount} pending={scanPending} error={noctalia.state.get("scan_error")} ports={#ports}`)
  elseif event == "selftest" then
    local ok, err = pcall(function()
      require("./tests/rates_test.luau")(noctalia.log)
    end)
    if not ok then
      noctalia.log(`not ok - {err}`)
    end
  end
end

noctalia.setUpdateInterval(TICK_MS)
update()
