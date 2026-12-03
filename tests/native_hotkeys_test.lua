-- hs -c 'return dofile(hs.configdir .. "/tests/native_hotkeys_test.lua")'
local root = hs.configdir
local decode = hs.json.decode
local function fixture(files, opts)
  opts = opts or {}
  local tasks, actions, failures, readyCount, timers = {}, {}, {}, 0, {}
  local fake = {
    configdir = root, processInfo = { processID = 1234 },
    logger = { new = function() return { ef = function() end, wf = function() end } end },
    json = { decode = function(line)
      if line == "invalid" then error("malformed helper output") end
      return decode(line)
    end },
    fs = { attributes = function(path)
      return files[path:match("%.swift$") and "source" or "binary"]
    end },
    task = { new = function(path, complete, stream, args)
      if type(stream) == "table" then args, stream = stream, nil end
      local task = { path = path, complete = complete, stream = stream, args = args,
        inputs = {}, running = false, terminated = 0 }
      function task:start() self.running = true; return self end
      function task:pid() return 9000 + self.index end
      function task:isRunning() return self.running end
      function task:setInput(input) self.inputs[#self.inputs + 1] = input end
      function task:terminate() self.terminated = self.terminated + 1 end
      function task:finish(code) self.running = false; self.complete(code) end
      tasks[#tasks + 1] = task
      task.index = #tasks
      return task
    end },
  }
  if opts.withTimers then
    fake.timer = {
      doAfter = function(delay, cb)
        local t = { delay = delay, cb = cb, stopped = false, fired = false }
        function t:stop() self.stopped = true end
        function t:fire()
          if not self.stopped and not self.fired then
            self.fired = true
            self.cb()
          end
        end
        timers[#timers + 1] = t
        return t
      end,
    }
  end
  local module = assert(loadfile(root .. "/modules/window_switcher/native_hotkeys.lua", "t",
    setmetatable({ hs = fake }, { __index = _G })))()
  local startOpts = {
    onAction = function(event) actions[#actions + 1] = event end,
    onReady = function() readyCount = readyCount + 1 end,
    onUnavailable = function() failures[#failures + 1] = true end,
  }
  for k, v in pairs(opts.startOpts or {}) do startOpts[k] = v end
  local driver = module.start(startOpts)
  return driver, tasks, actions, failures, timers, function() return readyCount end
end

local files = { source = { modification = 1 }, binary = { modification = 2 } }
local driver, tasks, actions, failures = fixture(files)
local guard = tasks[1]
assert(guard.args[1] == "--lease" and guard.args[2] == "1234")
guard.stream(guard, '{"event":"rea')
assert(not driver.active)
guard.stream(guard, 'dy","original":[true,false]}\ninvalid\n{"event":"next"}\n')
assert(driver.active and driver.original[1] and not driver.original[2])
assert(#actions == 1 and actions[1].event == "next")
driver:setSessionActive(true, 42)
driver:setSessionActive(true, 42)
driver:setSessionActive(false)
assert(#guard.inputs == 2 and guard.inputs[1] == "active 42\n" and guard.inputs[2] == "inactive 42\n")
guard:finish(9)
assert(not driver.active and #failures == 1)
assert(tasks[2].args[1] == "--restore" and tasks[2].args[2] == tostring(guard:pid()))
assert(guard.stream(nil, '{"event":"next"}\n') == false and #actions == 1)

driver, tasks, actions, failures = fixture(files)
guard = tasks[1]
guard.stream(guard, '{"event":"ready"}\n')
driver:stop()
driver:stop()
assert(guard.terminated == 1 and not driver.active)
assert(not guard.stream(guard, '{"event":"next"}\n') and #actions == 0)
guard:finish(0)
assert(#failures == 0 and tasks[2].args[1] == "--restore")

driver, tasks, actions, failures = fixture({ source = { modification = 3 } })
assert(tasks[1].path == "/usr/bin/swiftc")
tasks[1]:finish(0)
assert(tasks[2].args[1] == "--lease")
driver:stop()

driver, tasks, actions, failures = fixture({ source = { modification = 3 } })
driver:stop()
tasks[1]:finish(0)
assert(#tasks == 1 and tasks[1].terminated == 1)

driver, tasks, actions, failures = fixture({ source = { modification = 3 } })
tasks[1]:finish(1)
assert(not driver.active and #tasks == 1 and #failures == 1)
driver, tasks, actions, failures = fixture({})
assert(#tasks == 0 and #failures == 1)

-- Deduplicated error reporting + auto-restart with backoff, restore coordination, and healthy reset.
local timers, getReadyCount
driver, tasks, actions, failures, timers, getReadyCount = fixture(files, {
  withTimers = true,
  startOpts = { maxRestarts = 2, baseRestartDelay = 0.5, healthyResetSeconds = 10 },
})
guard = tasks[1]
guard.stream(guard, '{"event":"ready"}\n')
assert(getReadyCount() == 1 and driver.active)
-- Emit error event then exit: onUnavailable must fire only once!
guard.stream(guard, '{"event":"error","message":"transient"}\n')
guard:finish(1)
assert(#failures == 1, "error + exit must not double-report unavailability")
local restore1 = tasks[2]
assert(restore1.args[1] == "--restore")
-- Restart timer scheduled at 0.5s, waits if restore1 is still running.
local restartTimer1 = timers[#timers]
assert(restartTimer1.delay == 0.5)
restartTimer1:fire()
assert(#tasks == 2, "must wait while restore task is still running")
restore1:finish(0)
timers[#timers]:fire()
assert(#tasks == 3 and tasks[3].args[1] == "--lease")
tasks[3].stream(tasks[3], '{"event":"ready"}\n')
assert(driver.active and getReadyCount() == 2 and driver.restartAttempts == 1)
-- Healthy window resets restartAttempts back to 0.
timers[#timers]:fire()
assert(driver.restartAttempts == 0)

-- Exhaust maxRestarts (2) without becoming healthy, then stop retrying.
tasks[3]:finish(1)
tasks[4]:finish(0) -- restore
timers[#timers]:fire() -- attempt 1 -> tasks[5]
assert(#tasks == 5 and driver.restartAttempts == 1)
tasks[5]:finish(1)
tasks[6]:finish(0) -- restore
assert(timers[#timers].delay == 1.0)
timers[#timers]:fire() -- attempt 2 -> tasks[7]
assert(#tasks == 7 and driver.restartAttempts == 2)
local timerCountBeforeExhaust = #timers
tasks[7]:finish(1)
tasks[8]:finish(0)
assert(#timers == timerCountBeforeExhaust, "must stop scheduling restarts after maxRestarts")
driver:stop()

-- Stopping while a restart is pending cancels the timer.
driver, tasks, actions, failures, timers = fixture(files, { withTimers = true })
tasks[1]:finish(1)
tasks[2]:finish(0)
local pendingRestart = timers[#timers]
driver:stop()
assert(pendingRestart.stopped)
pendingRestart:fire()
assert(#tasks == 2)

return "PASS: native helper streaming, session commands, crash recovery, auto-restart, stop and compilation lifecycle"
