local M = {}
local log = hs.logger.new("native-hotkeys", "warning")

local DEFAULT_MAX_RESTARTS = 5
local DEFAULT_BASE_RESTART_DELAY = 0.5
local DEFAULT_MAX_RESTART_DELAY = 8.0
local DEFAULT_HEALTHY_RESET_SECONDS = 10.0

function M.start(options)
  options = options or {}
  local directory = hs.configdir .. "/modules/window_switcher"
  local binary = directory .. "/native_guard"
  local source = binary .. ".swift"
  local journal = directory .. "/.native-hotkeys.json"
  local maxRestarts = options.maxRestarts or DEFAULT_MAX_RESTARTS
  local baseRestartDelay = options.baseRestartDelay or DEFAULT_BASE_RESTART_DELAY
  local maxRestartDelay = options.maxRestartDelay or DEFAULT_MAX_RESTART_DELAY
  local healthyResetSeconds = options.healthyResetSeconds or DEFAULT_HEALTHY_RESET_SECONDS
  local autoRestart = options.autoRestart ~= false
  local driver = {
    active = false,
    stopped = false,
    sessionActive = false,
    restartAttempts = 0,
  }

  local function stopTimer(key)
    if driver[key] ~= nil then
      pcall(function() driver[key]:stop() end)
      driver[key] = nil
    end
  end

  local function unavailable(message)
    driver.active = false
    driver.error = message
    stopTimer("healthyTimer")
    if not driver.stopped then
      log.ef("%s; restoring system Command-Tab", message)
      if options.onUnavailable then options.onUnavailable() end
    end
  end

  local function recover(ownerPID)
    if ownerPID == nil then return end
    -- The journal includes its owner PID. A stale completion cannot restore
    -- over a replacement guardian that has already acquired a new lease.
    local restoreTask
    restoreTask = hs.task.new(binary, function(code)
      if driver.restoreTask == restoreTask then driver.restoreTask = nil end
      if code ~= 0 then log.ef("native hotkey recovery failed (%s)", code) end
    end, { "--restore", tostring(ownerPID), journal })
    driver.restoreTask = restoreTask
    if restoreTask then restoreTask:start() end
  end

  local launch

  local function scheduleRestart()
    if driver.stopped or not autoRestart or driver.restartTimer ~= nil then return end
    if not (hs.timer and hs.timer.doAfter) then return end
    if driver.restartAttempts >= maxRestarts then
      log.ef("native hotkey helper exceeded %d restart attempts; staying on system Command-Tab", maxRestarts)
      return
    end
    driver.restartAttempts = driver.restartAttempts + 1
    local delay = math.min(maxRestartDelay, baseRestartDelay * (2 ^ (driver.restartAttempts - 1)))
    if log.wf then
      log.wf("scheduling native hotkey helper restart #%d in %.1fs", driver.restartAttempts, delay)
    end
    local function attemptLaunch()
      driver.restartTimer = nil
      if driver.stopped or driver.task ~= nil then return end
      if driver.restoreTask ~= nil then
        driver.restartTimer = hs.timer.doAfter(0.2, attemptLaunch)
        return
      end
      launch()
    end
    driver.restartTimer = hs.timer.doAfter(delay, attemptLaunch)
  end

  launch = function()
    if driver.stopped then return end
    stopTimer("restartTimer")
    driver.error = nil
    local buffer = ""
    local reportedUnavailable = false
    local task
    task = hs.task.new(binary, function(code)
      if driver.task ~= task then return end
      driver.task = nil
      driver.active = false
      driver.sessionActive = false
      driver.sessionGesture = nil
      stopTimer("healthyTimer")
      recover(task:pid())
      if not driver.stopped then
        if not reportedUnavailable then
          reportedUnavailable = true
          unavailable(driver.error or ("native hotkey helper exited (" .. code .. ")"))
        end
        scheduleRestart()
      end
    end, function(current, stdout)
      if current == nil or driver.task ~= task or driver.stopped then return false end
      buffer = buffer .. (stdout or "")
      while true do
        local ending = buffer:find("\n", 1, true)
        if not ending then break end
        local line = buffer:sub(1, ending - 1)
        buffer = buffer:sub(ending + 1)
        local ok, event = pcall(hs.json.decode, line)
        if ok and type(event) == "table" then
          if event.event == "ready" then
            driver.active = true
            driver.error = nil
            driver.original = event.original
            stopTimer("healthyTimer")
            if hs.timer and hs.timer.doAfter then
              driver.healthyTimer = hs.timer.doAfter(healthyResetSeconds, function()
                driver.healthyTimer = nil
                if driver.active and not driver.stopped then
                  driver.restartAttempts = 0
                end
              end)
            end
            if options.onReady then options.onReady() end
          elseif event.event == "error" then
            driver.lastError = event
            if not reportedUnavailable then
              reportedUnavailable = true
              unavailable(event.message or "native hotkey helper error")
            end
          elseif driver.active then
            options.onAction(event)
          end
        end
      end
      return true
    end, { "--lease", tostring(hs.processInfo.processID), journal })
    driver.task = task
    if not task or not task:start() then
      driver.task = nil
      unavailable("could not launch native hotkey helper")
      scheduleRestart()
    end
  end

  function driver:setSessionActive(active, gesture)
    if active and gesture == nil then return end
    if self.sessionActive == active and self.sessionGesture == gesture then return end
    if self.active and self.task and self.task:isRunning() then
      local id = active and gesture or self.sessionGesture
      if id then self.task:setInput((active and "active " or "inactive ") .. id .. "\n") end
    end
    self.sessionActive = active
    self.sessionGesture = active and gesture or nil
  end

  function driver:stop()
    if self.stopped then return end
    self:setSessionActive(false)
    self.stopped = true
    self.active = false
    stopTimer("restartTimer")
    stopTimer("healthyTimer")
    if self.compileTask then self.compileTask:terminate(); self.compileTask = nil end
    if self.task and self.task:isRunning() then
      -- Ask the helper to release cleanly, then send SIGTERM. EOF and a
      -- parent-PID monitor also restore if Hammerspoon disappears abruptly.
      pcall(function() self.task:setInput("release\n") end)
      self.task:terminate()
    end
  end

  local sourceInfo = hs.fs.attributes(source)
  local binaryInfo = hs.fs.attributes(binary)
  if not sourceInfo then
    unavailable("native hotkey helper source is missing")
  elseif not binaryInfo or sourceInfo.modification > binaryInfo.modification then
    driver.compileTask = hs.task.new("/usr/bin/swiftc", function(code)
      driver.compileTask = nil
      if driver.stopped then return end
      if code == 0 then launch() else unavailable("native hotkey helper compilation failed") end
    end, { "-O", source, "-o", binary })
    if not driver.compileTask or not driver.compileTask:start() then
      driver.compileTask = nil
      unavailable("could not start Swift compiler")
    end
  else
    launch()
  end
  return driver
end

return M
