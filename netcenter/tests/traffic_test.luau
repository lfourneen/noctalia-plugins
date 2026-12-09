--!nonstrict
return function(report, loadTraffic)
  local now, period, launches = 100000, 3, 0
  local state = { ["network.state"] = { interfaces = { "eth0" } } }
  local watchers, history = {}, 0
  local env = loadTraffic({
    getSetting = function() return period end,
    nowMs = function() return now end,
    readFile = function(path)
      if path == "/proc/net/dev" then
        return `eth0: {now} 0 0 0 0 0 0 0 {now * 2}`
      end
      return "test script"
    end,
    setUpdateInterval = function() end,
    runAsync = function()
      launches += 1
      return false
    end,
    state = {
      get = function(key) return state[key] end,
      set = function(key, value) state[key] = value end,
      watch = function(key, handler) watchers[key] = handler end,
    },
  })
  assert(#state.traffic.rxHistory == 1)
  period = 0
  now += 1000
  env.update()
  assert(state.traffic.status == "paused")
  period = 1
  for _ = 1, 65 do
    now += 1000
    env.update()
  end
  history = #state.traffic.rxHistory
  assert(history == 60 and #state.traffic.txHistory == 60)
  assert(launches == 0, "workloads should run when the Traffic tab is open")
  state["panel.view"] = "traffic"
  watchers["panel.view"]("traffic")
  assert(launches == 1 and state.workloads.status == "error")
  state["panel.view"] = "ports"
  now += 5000
  env.update()
  assert(launches == 1 and #state.traffic.rxHistory == history)
  report("ok - physical rates keep sampling while workload collection follows the Traffic tab")
end
