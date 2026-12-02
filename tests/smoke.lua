-- Runs Script Regions inside REAPER without any dialogs, then saves the project
-- and quits. Driven by tests/smoke.py through environment variables:
--   SR_ROOT    repository root
--   SR_SCRIPT  screenplay to use
--   SR_TIMING  seconds | beats
--   SR_SNAP    beat | grid | bar
--   SR_LOG     file to write messages to
--   SR_NUMBERS, SR_SHORTEN  yes | no (region name options)
--   SR_SKIP_TRACK  name of a track to leave out
--   SR_SPLICED join | split, SR_GATE  dB (or off), SR_LANES  stack | same

local log_path = os.getenv("SR_LOG")

local function log(text)
  local f = io.open(log_path, "ab")
  if f then f:write(text, "\n") f:close() end
end

local function quit()
  reaper.Main_SaveProject(0, false)
  reaper.Main_OnCommand(40004, 0) -- File: Quit REAPER
end

local started = reaper.time_precise()
local function watchdog()
  if reaper.time_precise() - started > 600 then
    log("TIMEOUT")
    return quit()
  end
  reaper.defer(watchdog)
end
watchdog()

SCRIPT_REGIONS_TEST = {
  ask_script = function() return os.getenv("SR_SCRIPT") end,
  ask_options = function(done)
    -- SR_SKIP_TRACK leaves the track with that name out, like unticking it.
    local tracks, skip = nil, os.getenv("SR_SKIP_TRACK")
    if skip then
      tracks = {}
      for i = 0, reaper.CountTracks(0) - 1 do
        local tr = reaper.GetTrack(0, i)
        local _, name = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
        if name ~= skip then tracks[reaper.GetTrackGUID(tr)] = true end
      end
    end
    done { timing = os.getenv("SR_TIMING"), snap = os.getenv("SR_SNAP") or "beat", pad_before = "0", pad_after = "0", model = "accurate", items = "all", replace = "yes", numbers = os.getenv("SR_NUMBERS") or "yes", shorten = os.getenv("SR_SHORTEN") or "no", spliced = os.getenv("SR_SPLICED") or "join", gate = os.getenv("SR_GATE") or "off", lanes = os.getenv("SR_LANES") or "stack", tracks = tracks }
  end,
  message = function(text)
    log("MESSAGE " .. text)
    if text:find("^Couldn't") or text:find("missing") then quit() end
  end,
  confirm = function(text)
    log("CONFIRM " .. text)
    return false
  end,
  -- SR_WINDOW=1 keeps the real progress window.
  progress_window = os.getenv("SR_WINDOW") ~= "1" and function()
    return { frac = 0, msg = "", draw = function() return nil end, close = function() end }
  end or nil,
  debug = os.getenv("SR_DEBUG") and function(text) log("DEBUG " .. text) end or nil,
  finished = function(plan)
    log("FINISHED " .. #plan)
    quit()
  end,
}

dofile(os.getenv("SR_ROOT") .. "/reaper/Script Regions.lua")
