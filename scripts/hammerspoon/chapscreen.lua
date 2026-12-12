-- Chapscreen: keeps the screen-sharing helper running for as long as Hammerspoon runs.
--
-- The helper inherits Hammerspoon's Screen Recording and Accessibility permissions, which is why
-- Hammerspoon launches it. It sits idle until a phone connects, and stops capturing 10 seconds
-- after the last one leaves. scripts/mac.sh installs this file and the helper
-- (~/Library/Caches/chapscreen/run.sh starts it).
--
--   chapscreen.start()    start now and whenever Hammerspoon opens
--   chapscreen.stop()     stop now and stay stopped, across restarts, until start()
--   chapscreen.status()
local M = {}
local dir = os.getenv("HOME") .. "/Library/Caches/chapscreen"

-- One state for every copy of this module, so loading it again after a deploy takes over the
-- running helper instead of starting a second supervisor that fights the first.
local state = _G.__chapscreenState or {}
_G.__chapscreenState = state
if state.retry then state.retry:stop(); state.retry = nil end

local function enabled() return hs.settings.get("chapscreen.enabled") ~= false end

-- Callbacks go through state, so they always run the newest copy's code.
function state.launch()
  state.retry = nil
  if not enabled() or (state.task and state.task:isRunning()) then return end
  if not hs.fs.attributes(dir .. "/run.sh") then return end
  local task
  task = hs.task.new("/bin/zsh", function() state.exited(task) end, { dir .. "/run.sh" })
  state.task = task
  task:start()
end

function state.exited(task)
  if state.task ~= task then return end
  state.task = nil
  -- Crashed or killed: try again shortly, unless it was stopped on purpose.
  if enabled() then state.retry = hs.timer.doAfter(5, function() state.launch() end) end
end

function M.status()
  if state.task and state.task:isRunning() then return "running, pid " .. state.task:pid() end
  return enabled() and "starting" or "stopped"
end

function M.start()
  hs.settings.set("chapscreen.enabled", true)
  state.launch()
  return M.status()
end

function M.stop()
  hs.settings.set("chapscreen.enabled", false)
  if state.retry then state.retry:stop(); state.retry = nil end
  if state.task then state.task:terminate() end
  return "stopped"
end

-- After a deploy: stop the old binary; the exit callback starts the new one.
function M.restart()
  hs.settings.set("chapscreen.enabled", true)
  if state.task and state.task:isRunning() then state.task:terminate() else state.launch() end
  return "restarting"
end

state.launch()
return M
