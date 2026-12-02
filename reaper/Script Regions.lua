-- @description Script Regions: a region for every screenplay line spoken in the project's recordings
-- @version 0.1.4
-- @about
--   Choose a screenplay (PDF, Final Draft, Fountain or text). Every recording
--   used by the project's items is transcribed with local Whisper (through the
--   script-regions helper next to this file), and each place a line is spoken
--   gets a region named after it: "Bartender: What can I get for you?",
--   optionally with the line's number in front ("12 Bartender: ...") or cut
--   to the first few words.
--
--   Only the recordings themselves are read, so effects, item volume and
--   envelopes make no difference. Timing follows what REAPER plays, even for
--   MP3s, whose start REAPER pads differently from other decoders. The character speaking is taken from the
--   track name when it matches one in the script, and worked out from the
--   words otherwise. A recording with several voices (a table read) is
--   matched against every line.
--
--   Timing:
--   - seconds: regions sit exactly on the speech, with optional padding.
--   - beats: region edges snap outward to the beat, the grid or the bar.
--     Regions follow later tempo changes when Project Settings > "Timebase for
--     items/envelopes/markers" is set to Beats; the script offers to open it.
--
--   Running it again replaces the regions it made before and leaves every other
--   region alone.

local NAME = "Script Regions"
local EXT = "ScriptRegions"
-- Ruler lanes (REAPER 7.62 and newer) let overlapping regions sit one above
-- another instead of on top of each other.
local HAS_LANES = reaper.AddRegionOrMarker ~= nil and reaper.SetRegionOrMarkerInfo_Value ~= nil
local SEP = package.config:sub(1, 1)

local function here()
  local src = debug.getinfo(1, "S").source:sub(2)
  return src:match("^(.*)[/\\]") or "."
end

local HELPER = here() .. SEP .. "script-regions.exe"

-- Colours per character, in script order.
local PALETTE = {
  { 230, 159, 0 }, { 86, 180, 233 }, { 0, 158, 115 }, { 213, 94, 0 },
  { 204, 121, 167 }, { 240, 228, 66 }, { 0, 114, 178 }, { 150, 150, 150 },
}

-- ---- small helpers -----------------------------------------------------------

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function write_file(path, text)
  local f = io.open(path, "wb")
  if not f then return false end
  f:write(text)
  f:close()
  return true
end

local function split(s, sep)
  local out = {}
  for field in (s .. sep):gmatch("(.-)" .. sep) do out[#out + 1] = field end
  return out
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

local function title_case(s)
  return (s:lower():gsub("(%a)([%w']*)", function(a, b) return a:upper() .. b end))
end

local function snippet(text, n)
  local words = {}
  for w in text:gmatch("%S+") do words[#words + 1] = w end
  if #words <= n then return table.concat(words, " ") end
  return table.concat(words, " ", 1, n) .. "..."
end

local function quote(s) return '"' .. s .. '"' end

-- ---- the parts that talk to the user (replaced when testing) -----------------

local ui = {}

function ui.message(text) reaper.ShowMessageBox(text, NAME, 0) end

function ui.confirm(text) return reaper.ShowMessageBox(text, NAME, 4) == 6 end

function ui.ask_script()
  local _, last = reaper.GetProjExtState(0, EXT, "script")
  local ok, path = reaper.GetUserFileNameForRead(last or "", NAME .. ": choose the screenplay (PDF, Final Draft, Fountain or text)", "")
  if not ok or path == "" then return nil end
  reaper.SetProjExtState(0, EXT, "script", path)
  return path
end

local DEFAULTS = { timing = "seconds", snap = "beat", pad_before = "0", pad_after = "0", model = "accurate", items = "all", replace = "yes", numbers = "no", shorten = "no", spliced = "join", gate = "off", lanes = "stack" }
local FIELDS = { "timing", "snap", "pad_before", "pad_after", "model", "items", "replace", "numbers", "shorten", "spliced", "gate", "lanes" }

-- What each field accepts, to throw out saved values that no longer fit.
local VALID = {
  timing = { seconds = true, beats = true },
  snap = { beat = true, grid = true, bar = true },
  model = { accurate = true, fast = true },
  items = { all = true, selected = true },
  replace = { yes = true, no = true },
  numbers = { yes = true, no = true },
  shorten = { yes = true, no = true },
  spliced = { join = true, split = true },
  lanes = { stack = true, same = true },
}

-- The last choices, falling back to the defaults for anything missing or stale.
local function load_options()
  local cur = {}
  for k, v in pairs(DEFAULTS) do cur[k] = v end
  local saved = reaper.GetExtState(EXT, "options2")
  if saved ~= "" then
    local vals = split(saved, "|")
    for i, k in ipairs(FIELDS) do
      local v = trim((vals[i] or ""):lower())
      if k == "gate" then
        if tonumber(v) then cur.gate = string.format("%g", -math.abs(tonumber(v))) end
      elseif VALID[k] then
        if VALID[k][v] then cur[k] = v end
      elseif tonumber(v) and tonumber(v) >= 0 then
        cur[k] = string.format("%g", tonumber(v))
      end
    end
  end
  return cur
end

local function save_options(cur)
  local values = {}
  for i, k in ipairs(FIELDS) do values[i] = cur[k] end
  reaper.SetExtState(EXT, "options2", table.concat(values, "|"), true)
end

-- Where our last window was on screen ({ x, y, w }), so the progress window
-- opens where the options were.
local window_at

local function open_window(w, h)
  local x, y
  if window_at then
    x, y = window_at[1] + (window_at[3] - w) / 2, window_at[2]
  else
    local mx, my = reaper.GetMousePosition()
    x, y = mx - w / 2, my - h / 2
    local l, t, r, b = reaper.my_getViewport(0, 0, 0, 0, mx, my, mx, my, true)
    x = math.max(l, math.min(x, r - w))
    y = math.max(t, math.min(y, b - h - 40))
  end
  gfx.init(NAME, w, h, 0, math.floor(x), math.floor(y))
  gfx.setfont(1, "Arial", 15)
end

local function remember_window()
  local _, x, y, w = gfx.dock(-1, 0, 0, 0, 0)
  if x then window_at = { x, y, w } end
end

local function inside(x, y, w, h)
  return gfx.mouse_x >= x and gfx.mouse_x < x + w and gfx.mouse_y >= y and gfx.mouse_y < y + h
end

-- Draw `s` at x, centred vertically in a row of height h starting at y.
local function text_at(s, x, y, h)
  local _, th = gfx.measurestr(s)
  gfx.x, gfx.y = x, y + math.floor((h - th) / 2)
  gfx.drawstr(s)
end

-- A button; returns true when it was clicked this frame.
local function button(x, y, w, h, label, primary, released, enabled)
  enabled = enabled ~= false
  local over = enabled and inside(x, y, w, h)
  if not enabled then
    gfx.set(0.2, 0.2, 0.21)
  elseif primary then
    local k = over and 1 or 0.88
    gfx.set(0.9 * k, 0.62 * k, 0)
  else
    local k = over and 0.32 or 0.24
    gfx.set(k, k, k + 0.02)
  end
  gfx.rect(x, y, w, h, 1)
  if not enabled then gfx.set(0.45, 0.45, 0.45) elseif primary then gfx.set(0.1, 0.08, 0.05) else gfx.set(0.9, 0.9, 0.9) end
  local tw = gfx.measurestr(label)
  text_at(label, x + math.floor((w - tw) / 2), y, h)
  return over and released
end

local PADS = { "0", "0.1", "0.25", "0.5", "1", "2" }
local function pad_text(v) return v == "0" and "None" or v .. " s" end

-- The options window, one dropdown per row. `when` greys a row out unless
-- Timing has that value.
local ROWS = {
  { key = "timing", label = "Timing", choices = { { "seconds", "Seconds" }, { "beats", "Beats (follow the tempo)" } } },
  { key = "snap", label = "Snap to", when = "beats", choices = { { "beat", "Beat" }, { "grid", "Grid" }, { "bar", "Bar" } } },
  { key = "pad_before", label = "Pad before", when = "seconds", pad = true },
  { key = "pad_after", label = "Pad after", when = "seconds", pad = true },
  { key = "model", label = "Speech model", choices = { { "accurate", "Accurate" }, { "fast", "Fast" } } },
  { key = "items", label = "Items", choices = { { "all", "All items" }, { "selected", "Selected items only" } } },
  { key = "replace", label = "Earlier regions", choices = { { "yes", "Replace them" }, { "no", "Keep them" } } },
  { key = "numbers", label = "Line numbers", choices = { { "no", "Off" }, { "yes", "On  (12 Bartender: ...)" } } },
  { key = "shorten", label = "Long lines", choices = { { "no", "Full text" }, { "yes", "First 8 words..." } } },
  { key = "spliced", label = "Spliced lines", choices = { { "join", "Join the pieces into one region" }, { "split", "A region per piece, with its words" } } },
  { key = "lanes", label = "Overlapping lines", needs_lanes = true, choices = { { "stack", "Stack in separate lanes" }, { "same", "Keep in one lane" } } },
  { key = "gate", label = "Gate", text = true, placeholder = "Off  (type a level, like -45)", hint = "quieter peaks are ignored" },
}

local function row_choices(row, v)
  if not row.pad then return row.choices end
  local out, known = {}, false
  for _, p in ipairs(PADS) do
    out[#out + 1] = { p, pad_text(p) }
    if p == v then known = true end
  end
  if not known then out[#out + 1] = { v, pad_text(v) } end
  out[#out + 1] = { "other", "Other..." }
  return out
end

local function value_text(row, v)
  for _, c in ipairs(row_choices(row, v)) do
    if c[1] == v then return c[2] end
  end
  return v
end

-- Tracks that hold audio items, in project order.
local function audio_tracks()
  local out = {}
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    local n = 0
    for j = 0, reaper.CountTrackMediaItems(tr) - 1 do
      local take = reaper.GetActiveTake(reaper.GetTrackMediaItem(tr, j))
      if take and not reaper.TakeIsMIDI(take) then n = n + 1 end
    end
    if n > 0 then
      local _, name = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
      if name == "" then name = "Track " .. (i + 1) end
      local c = reaper.GetTrackColor(tr)
      out[#out + 1] = { track = tr, guid = reaper.GetTrackGUID(tr), name = name, items = n, color = c ~= 0 and { reaper.ColorFromNative(c) } or nil }
    end
  end
  return out
end

-- Cut `s` with "..." until it fits in `w` pixels.
local function fit(s, w)
  if gfx.measurestr(s) <= w then return s end
  while #s > 1 and gfx.measurestr(s .. "...") > w do s = s:sub(1, -2) end
  return s .. "..."
end

-- Show the options window and call `done(options)`, or `done(nil)` if the
-- user cancels. `options.tracks` is the set of chosen tracks' GUIDs. REAPER
-- stays usable meanwhile.
function ui.ask_options(done)
  local cur = load_options()
  local tracks = audio_tracks()
  -- Tracks are on unless switched off in this project before.
  local off = {}
  local _, saved_off = reaper.GetProjExtState(0, EXT, "tracks_off")
  for g in saved_off:gmatch("%S+") do off[g] = true end

  local PAD, LABEL_W, ROW_H, FIELD_H, BTN_H, TRACK_H, MAX_SHOWN = 18, 128, 34, 26, 30, 24, 8
  local shown = math.max(1, math.min(#tracks, MAX_SHOWN))
  local head_y = PAD + #ROWS * ROW_H + 8
  local list_y = head_y + 26
  open_window(470, list_y + shown * TRACK_H + 18 + BTN_H + PAD)
  local was_down, scroll = false, 0

  -- Selecting tracks in REAPER ticks just those (a selected folder counts for
  -- the tracks in it), now and whenever the selection changes while the
  -- window is open. Ticking by hand still works in between.
  local last_selection, from_selection
  local function follow_selection()
    local picked, key = {}, {}
    for _, t in ipairs(tracks) do
      local tr = t.track
      while tr and reaper.ValidatePtr2(0, tr, "MediaTrack*") do
        if reaper.IsTrackSelected(tr) then
          picked[t.guid] = true
          key[#key + 1] = t.guid
          break
        end
        tr = reaper.GetParentTrack(tr)
      end
    end
    key = table.concat(key, " ")
    if key == last_selection then return end
    last_selection = key
    if key == "" then
      from_selection = false
      return
    end
    off = {}
    for _, t in ipairs(tracks) do
      if not picked[t.guid] then off[t.guid] = true end
    end
    from_selection = true
  end
  follow_selection()

  local function chosen()
    local n = 0
    for _, t in ipairs(tracks) do if not off[t.guid] then n = n + 1 end end
    return n
  end

  local function finish(ok)
    remember_window()
    gfx.quit()
    if not ok then return done(nil) end
    save_options(cur)
    local still_off, on = {}, {}
    for _, t in ipairs(tracks) do
      if off[t.guid] then still_off[#still_off + 1] = t.guid else on[t.guid] = true end
    end
    reaper.SetProjExtState(0, EXT, "tracks_off", table.concat(still_off, " "))
    local o = { tracks = on }
    for k, v in pairs(cur) do o[k] = v end
    done(o)
  end

  local function choose(row, x, y)
    local list = row_choices(row, cur[row.key])
    local items = {}
    for i, c in ipairs(list) do items[i] = (c[1] == cur[row.key] and "!" or "") .. c[2] end
    gfx.x, gfx.y = x, y
    local c = list[gfx.showmenu(table.concat(items, "|"))]
    if not c then return end
    if c[1] ~= "other" then
      cur[row.key] = c[1]
      return
    end
    local ok, v = reaper.GetUserInputs(NAME, 1, row.label .. " (seconds)", cur[row.key])
    local n = ok and tonumber(v)
    if n and n >= 0 then cur[row.key] = string.format("%g", n) end
  end

  -- A text link; returns true when clicked.
  local function link(label, x, y, released)
    local w, h = gfx.measurestr(label)
    local over = inside(x - 4, y, w + 8, 20)
    if over then gfx.set(0.95, 0.7, 0.2) else gfx.set(0.6, 0.6, 0.6) end
    gfx.x, gfx.y = x, y + math.floor((20 - h) / 2)
    gfx.drawstr(label)
    return over and released
  end

  -- The text box being typed in, and what's typed so far.
  local editing, typed = nil, ""
  local function commit()
    local n = tonumber(typed)
    -- dBFS never goes above 0, so "45" means -45. Empty or not a number: off.
    cur[editing.key] = n and string.format("%g", math.max(-120, -math.abs(n))) or "off"
    editing = nil
  end

  local function frame()
    follow_selection()
    local can_go = #tracks == 0 or chosen() > 0
    local ch = gfx.getchar()
    if ch < 0 then return done(nil) end
    if editing then
      if ch == 13 or ch == 9 then commit()
      elseif ch == 27 then editing = nil
      elseif ch == 8 then typed = typed:sub(1, -2)
      elseif (ch >= 48 and ch <= 57) or ch == 45 or ch == 46 then
        if #typed < 7 then typed = typed .. string.char(ch) end
      end
      ch = 0
    end
    if ch == 27 then return finish(false) end
    if ch == 13 and can_go then return finish(true) end
    local down = gfx.mouse_cap & 1 == 1
    local released = was_down and not down
    was_down = down

    gfx.set(0.13, 0.13, 0.14) gfx.rect(0, 0, gfx.w, gfx.h, 1)
    local fx = PAD + LABEL_W
    local fw = gfx.w - PAD - fx
    -- A click anywhere else finishes typing.
    if editing and released then
      local i = 0
      for n, row in ipairs(ROWS) do if row == editing then i = n end end
      if not inside(fx, PAD + (i - 1) * ROW_H, fw, FIELD_H) then commit() end
    end
    local open
    for i, row in ipairs(ROWS) do
      local y = PAD + (i - 1) * ROW_H
      local on = (not row.when or row.when == cur.timing) and (not row.needs_lanes or HAS_LANES)
      local over = on and inside(fx, y, fw, FIELD_H)
      local k = on and 0.75 or 0.42
      gfx.set(k, k, k) text_at(row.label, PAD, y, FIELD_H)
      k = not on and 0.16 or (over or editing == row) and 0.27 or 0.2
      gfx.set(k, k, k + 0.02) gfx.rect(fx, y, fw, FIELD_H, 1)
      if row.text then
        local v = cur[row.key]
        if editing == row then
          gfx.set(0.9, 0.62, 0) gfx.rect(fx, y, fw, FIELD_H, 0)
          gfx.set(0.95, 0.95, 0.95) text_at(typed, fx + 10, y, FIELD_H)
          local tw = gfx.measurestr(typed)
          if reaper.time_precise() % 1 < 0.55 then gfx.line(fx + 11 + tw, y + 6, fx + 11 + tw, y + FIELD_H - 7) end
          gfx.set(0.5, 0.5, 0.5) text_at("dB", fx + 16 + tw, y, FIELD_H)
        elseif v == "off" then
          gfx.set(0.5, 0.5, 0.5) text_at(row.placeholder, fx + 10, y, FIELD_H)
        else
          gfx.set(0.92, 0.92, 0.92) text_at(v .. " dB", fx + 10, y, FIELD_H)
          local hw = gfx.measurestr(row.hint)
          gfx.set(0.5, 0.5, 0.5) text_at(row.hint, fx + fw - 10 - hw, y, FIELD_H)
        end
        if over and released and editing ~= row then
          editing, typed = row, v ~= "off" and v or ""
        end
      elseif on then
        gfx.set(0.92, 0.92, 0.92) text_at(value_text(row, cur[row.key]), fx + 10, y, FIELD_H)
        local ax, ay = fx + fw - 20, y + math.floor(FIELD_H / 2) - 2
        gfx.set(0.7, 0.7, 0.7) gfx.triangle(ax, ay, ax + 8, ay, ax + 4, ay + 4)
      else
        gfx.set(0.42, 0.42, 0.42) text_at(row.when and ("only with " .. row.when .. " timing") or "needs REAPER 7.62 or newer", fx + 10, y, FIELD_H)
      end
      if over and released and not row.text then open = { row, fx, y + FIELD_H } end
    end

    -- Which tracks to read.
    local lw = gfx.w - PAD * 2
    gfx.set(0.75, 0.75, 0.75) text_at("Tracks", PAD, head_y, 20)
    if #tracks > 0 then
      gfx.set(0.5, 0.5, 0.5) text_at(string.format("%d of %d%s", chosen(), #tracks, from_selection and ", as selected in REAPER" or ""), PAD + 62, head_y, 20)
      local none_x = gfx.w - PAD - gfx.measurestr("None")
      local all_x = none_x - 18 - gfx.measurestr("All")
      if link("All", all_x, head_y, released) then off, from_selection = {}, false end
      if link("None", none_x, head_y, released) then
        for _, t in ipairs(tracks) do off[t.guid] = true end
        from_selection = false
      end
    end
    local list_h = shown * TRACK_H
    local max_scroll = math.max(0, #tracks - shown)
    if gfx.mouse_wheel ~= 0 then
      if inside(PAD, list_y, lw, list_h) then
        scroll = math.max(0, math.min(max_scroll, scroll + (gfx.mouse_wheel > 0 and -1 or 1)))
      end
      gfx.mouse_wheel = 0
    end
    gfx.set(0.17, 0.17, 0.18) gfx.rect(PAD, list_y, lw, list_h, 1)
    if #tracks == 0 then
      gfx.set(0.45, 0.45, 0.45) text_at("No audio items in this project", PAD + 10, list_y, TRACK_H)
    end
    local rw = lw - (max_scroll > 0 and 8 or 0)
    for v = 1, shown do
      local t = tracks[v + scroll]
      if not t then break end
      local y = list_y + (v - 1) * TRACK_H
      local over = inside(PAD, y, rw, TRACK_H)
      if over then gfx.set(0.23, 0.23, 0.25) gfx.rect(PAD, y, rw, TRACK_H, 1) end
      local on = not off[t.guid]
      local bx, by = PAD + 10, y + math.floor((TRACK_H - 14) / 2)
      if on then
        gfx.set(0.9, 0.62, 0) gfx.rect(bx, by, 14, 14, 1)
        gfx.set(0.1, 0.08, 0.05)
        for d = 0, 1 do
          gfx.line(bx + 3, by + 7 + d, bx + 6, by + 10 + d)
          gfx.line(bx + 6, by + 10 + d, bx + 11, by + 4 + d)
        end
      else
        gfx.set(0.5, 0.5, 0.52) gfx.rect(bx, by, 14, 14, 0)
      end
      if t.color then
        gfx.set(t.color[1] / 255, t.color[2] / 255, t.color[3] / 255)
        gfx.rect(bx + 24, y + 6, 4, TRACK_H - 12, 1)
      end
      local count = t.items == 1 and "1 item" or t.items .. " items"
      local cw = gfx.measurestr(count)
      local k = on and 0.92 or 0.5
      gfx.set(k, k, k) text_at(fit(t.name, rw - 36 - 34 - cw - 20), bx + 36, y, TRACK_H)
      gfx.set(0.5, 0.5, 0.5) text_at(count, PAD + rw - 10 - cw, y, TRACK_H)
      if over and released then off[t.guid], from_selection = not off[t.guid] or nil, false end
    end
    if max_scroll > 0 then
      local th = math.max(16, math.floor(list_h * shown / #tracks))
      local ty = list_y + math.floor((list_h - th) * scroll / max_scroll)
      gfx.set(0.4, 0.4, 0.42) gfx.rect(PAD + lw - 5, ty, 4, th, 1)
    end

    local by = gfx.h - PAD - BTN_H
    local okx = gfx.w - PAD - 132
    if button(okx - 10 - 90, by, 90, BTN_H, "Cancel", false, released) then return finish(false) end
    if button(okx, by, 132, BTN_H, "Make regions", true, released, can_go) then return finish(true) end
    gfx.update()

    if open then
      choose(open[1], open[2], open[3])
      was_down = false
    end
    reaper.defer(frame)
  end
  frame()
end

-- Read the dialog's answers, forgiving about spelling.
local function parse_options(o)
  local function pick(v, choices, default)
    v = v or ""
    for _, c in ipairs(choices) do if v ~= "" and c:sub(1, #v) == v then return c end end
    return default
  end
  return {
    beats = pick(o.timing, { "seconds", "beats", "bpm" }, "seconds") ~= "seconds",
    snap = pick(o.snap, { "beat", "grid", "bar" }, "beat"),
    pad_before = math.max(0, tonumber(o.pad_before) or 0),
    pad_after = math.max(0, tonumber(o.pad_after) or 0),
    model = pick(o.model, { "accurate", "fast" }, "accurate"),
    selected = pick(o.items, { "all", "selected" }, "all") == "selected",
    replace = pick(o.replace, { "yes", "no" }, "yes") == "yes",
    numbers = pick(o.numbers, { "yes", "no" }, "no") == "yes",
    shorten = pick(o.shorten, { "yes", "no" }, "no") == "yes",
    join = pick(o.spliced, { "join", "split" }, "join") == "join",
    gate = tonumber(o.gate) and -math.abs(tonumber(o.gate)) or nil, -- dBFS; nil is off
    lanes = HAS_LANES and pick(o.lanes, { "stack", "same" }, "stack") == "stack",
    tracks = o.tracks, -- GUID set; nil means every track
  }
end

-- ---- what's in the project ---------------------------------------------------

-- Every audio item to look through, grouped by the file it plays.
-- Returns files ({ path, hint, items }) in project order.
local function collect(selected_only, tracks)
  local n = selected_only and reaper.CountSelectedMediaItems(0) or reaper.CountMediaItems(0)
  local files, by_path = {}, {}
  for i = 0, n - 1 do
    local item = selected_only and reaper.GetSelectedMediaItem(0, i) or reaper.GetMediaItem(0, i)
    local take = item and reaper.GetActiveTake(item)
    local wanted = not tracks or tracks[reaper.GetTrackGUID(reaper.GetMediaItem_Track(item))]
    if take and wanted and not reaper.TakeIsMIDI(take) then
      -- Walk out of section and reverse wrappers to the file itself.
      local src = reaper.GetMediaItemTake_Source(take)
      local offs, reversed = 0, false
      while src do
        local parent = reaper.GetMediaSourceParent(src)
        if not parent then break end
        local ok, s_offs, _, rev = reaper.PCM_Source_GetSectionInfo(src)
        if ok then
          offs = offs + s_offs
          if rev then reversed = not reversed end
        end
        src = parent
      end
      local path = src and reaper.GetMediaSourceFileName(src) or ""
      local srate = src and reaper.GetMediaSourceSampleRate(src) or 0
      if path ~= "" and not reversed then
        local key = path:lower():gsub("/", "\\")
        local f = by_path[key]
        if not f then
          f = { path = path, items = {}, names = {}, srate = srate }
          by_path[key] = f
          files[#files + 1] = f
        end
        local _, track_name = reaper.GetSetMediaTrackInfo_String(reaper.GetMediaItem_Track(item), "P_NAME", "", false)
        f.names[track_name] = (f.names[track_name] or 0) + 1
        local rate = reaper.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
        f.items[#f.items + 1] = {
          take = take,
          pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION"),
          len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH"),
          offs = offs + reaper.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS"),
          rate = rate > 0 and rate or 1,
        }
      end
    end
  end
  -- The track most of a file's items sit on names who's speaking in it.
  for _, f in ipairs(files) do
    local best, count = "", 0
    for name, c in pairs(f.names) do if c > count then best, count = name, c end end
    f.hint = best
  end
  return files
end

-- ---- the helper's answer -----------------------------------------------------

local function parse_result(text)
  local r = { speakers = {}, lines = {}, files = {}, takes = {} }
  local first = text:match("^[^\n]*") or ""
  if first:sub(1, 3) == "ERR" then
    r.error = first:sub(5)
    return r
  end
  for row in text:gmatch("[^\n]+") do
    local f = split(row:gsub("\r$", ""), "\t")
    local kind = f[1]
    if kind == "S" then
      r.speakers[tonumber(f[2])] = f[3]
    elseif kind == "L" then
      r.lines[tonumber(f[2])] = { number = tonumber(f[3]), speaker = tonumber(f[4]), text = f[5] or "" }
    elseif kind == "F" then
      r.files[tonumber(f[2])] = { voice = f[3], speaker = tonumber(f[4]), found = tonumber(f[5]), error = f[6] or "", shift = tonumber(f[7]) or 0, gated = tonumber(f[8]) or 0 }
    elseif kind == "T" then
      local words = {}
      for w in (f[8] or ""):gmatch("[^,]+") do
        local i, a, b = w:match("^(%d+):([^:]+):([^:]+)$")
        if i then words[#words + 1] = { i = tonumber(i), s = tonumber(a), e = tonumber(b) } end
      end
      r.takes[#r.takes + 1] = { file = tonumber(f[2]), line = tonumber(f[3]), start = tonumber(f[4]), stop = tonumber(f[5]), level = tonumber(f[7]) or 0, words = words }
    end
  end
  return r
end

-- ---- timing ------------------------------------------------------------------

-- Move a time to a beat, grid line or bar line: down for a start, up for an end.
local function snap(t, up, unit)
  local eps = 1e-6
  if unit == "bar" then
    local _, measures = reaper.TimeMap2_timeToBeats(0, t)
    local start = reaper.TimeMap2_beatsToTime(0, 0, measures)
    if up and t - start > eps then return reaper.TimeMap2_beatsToTime(0, 0, measures + 1) end
    return start
  elseif unit == "grid" then
    -- Grid lines count from each bar line, like REAPER's own grid.
    local _, measures = reaper.TimeMap2_timeToBeats(0, t)
    local bar = reaper.TimeMap2_beatsToTime(0, 0, measures)
    local next_bar = reaper.TimeMap2_beatsToTime(0, 0, measures + 1)
    local _, division = reaper.GetSetProjectGrid(0, false)
    local step = (division and division > 0 and division or 0.25) * 4
    local qbar, qnext, qn = reaper.TimeMap2_timeToQN(0, bar), reaper.TimeMap2_timeToQN(0, next_bar), reaper.TimeMap2_timeToQN(0, t)
    local k = (qn - qbar) / step
    local q = qbar + (up and math.ceil(k - eps) or math.floor(k + eps)) * step
    return reaper.TimeMap2_QNToTime(0, math.min(q, qnext))
  end
  local _, _, _, fullbeats = reaper.TimeMap2_timeToBeats(0, t)
  local b = up and math.ceil(fullbeats - eps) or math.floor(fullbeats + eps)
  return reaper.TimeMap2_beatsToTime(0, b)
end

-- ---- regions -----------------------------------------------------------------

local function previous_regions()
  local _, saved = reaper.GetProjExtState(0, EXT, "regions")
  local set = {}
  for row in (saved or ""):gmatch("[^\n]+") do
    local idx, name = row:match("^(%d+)\t(.*)$")
    if idx then set[tonumber(idx)] = name end
  end
  return set
end

-- Remove the regions this script made last time (and nothing else).
local function remove_previous()
  local mine, gone = previous_regions(), 0
  local doomed = {}
  local i = 0
  while true do
    local ret, isrgn, _, _, name, idx = reaper.EnumProjectMarkers2(0, i)
    if ret == 0 then break end
    if isrgn and mine[idx] == name then doomed[#doomed + 1] = idx end
    i = i + 1
  end
  for _, idx in ipairs(doomed) do
    if reaper.DeleteProjectMarker(0, idx, true) then gone = gone + 1 end
  end
  return gone
end

-- How much quieter (dB) a line must be than another line playing at the same
-- time on another track to count as that track's mic hearing the other actor.
local BLEED_DB = 8

-- The words of `text` from index `first` to `last` (0-based, as the helper
-- counts them), with "..." where the line goes on.
local function words_of(text, first, last)
  local w = {}
  for x in text:gmatch("%S+") do w[#w + 1] = x end
  local part = table.concat(w, " ", first + 1, math.min(last + 1, #w))
  if first > 0 and part:sub(1, 3) ~= "..." then part = "..." .. part end
  if last + 1 < #w and part:sub(-3) ~= "..." then part = part .. "..." end
  return part
end

-- Turn the helper's takes (seconds into each file) into regions on the timeline.
local function plan_regions(files, r, opt)
  local by_file = {}
  for _, t in ipairs(r.takes) do
    if r.lines[t.line] then
      by_file[t.file] = by_file[t.file] or {}
      table.insert(by_file[t.file], t)
    end
  end

  -- 1. Each piece of a take an item plays.
  local found = {}
  for fi, f in ipairs(files) do
    local takes = by_file[fi - 1] or {}
    for _, it in ipairs(f.items) do
      -- The part of the file this item plays, and the take that fills most of it.
      local a, b = it.offs, it.offs + it.len * it.rate
      local function at(t) return it.pos + (t - a) / it.rate end
      local best, best_ov = nil, 0
      for _, t in ipairs(takes) do
        local ov = math.min(t.stop, b) - math.max(t.start, a)
        if ov > best_ov then best, best_ov = t, ov end
      end
      local here = {}
      for _, t in ipairs(takes) do
        local vs, ve = math.max(t.start, a), math.min(t.stop, b)
        if ve > vs then
          -- The take's words that play here (their middle inside the item).
          local heard, first, last, ws, we = 0, nil, nil, nil, nil
          for _, w in ipairs(t.words) do
            if (w.s + w.e) / 2 >= a and (w.s + w.e) / 2 <= b then
              heard = heard + 1
              first, last = math.min(first or w.i, w.i), math.max(last or w.i, w.i)
              ws, we = math.min(ws or w.s, w.s), math.max(we or w.e, w.e)
            end
          end
          -- A piece counts when most of the take shows, when the item was
          -- trimmed to part of its main take, or when it plays a few of the
          -- line's words or a good share of them. A word or two is a weak
          -- piece: kept only when it carries on another piece of the line.
          -- (Whisper's word times can be a little off, so time counts too.)
          local share = (ve - vs) / math.max(t.stop - t.start, 1e-6)
          local strong = share >= 0.6 or (t == best and ve - vs >= 0.3 * (b - a))
            or (#t.words > 0 and (heard >= 3 or heard >= 0.4 * #t.words))
          local weak = heard > 0
          if strong or weak then
            here[#here + 1] = {
              line = t.line, file = fi, level = t.level,
              start = at(vs), stop = at(ve),
              -- Where the piece's words are, to keep neighbours off them.
              words_from = at(math.max(ws or vs, a)), words_to = at(math.min(we or ve, b)),
              first = first, last = last,
              whole = heard == #t.words or heard == 0 or share >= 0.9,
              weak = not strong,
            }
          end
        end
      end
      -- An item that plays a line whole: bits of other readings of that line
      -- at its edges are spill, not pieces.
      local whole = {}
      for _, g in ipairs(here) do if g.whole then whole[g.line] = true end end
      for _, g in ipairs(here) do
        if g.whole or not whole[g.line] then found[#found + 1] = g end
      end
    end
  end
  table.sort(found, function(x, y) if x.start ~= y.start then return x.start < y.start end return x.line < y.line end)

  -- 2. Pieces at the same time. One line twice (copies of a recording, two mics
  -- on one voice): keep the louder. Two lines on different tracks with one much
  -- quieter: that's the other actor bleeding into its mic, so drop it.
  local drop = {}
  for i = 1, #found do
    local x = found[i]
    for j = i + 1, #found do
      local y = found[j]
      if y.start >= x.stop then break end
      if not drop[i] and not drop[j] then
        local ov = math.min(x.stop, y.stop) - y.start
        if ov >= 0.5 * math.min(x.stop - x.start, y.stop - y.start) then
          if x.line == y.line then
            drop[y.level > x.level + 0.5 and i or j] = true
          elseif x.file ~= y.file and math.abs(x.level - y.level) >= BLEED_DB
            and ov >= 0.5 * math.max(x.stop - x.start, y.stop - y.start) then
            -- Bleed lines up with what it bleeds from both ways; a short line
            -- laid over a long one is just overlapping dialogue.
            drop[x.level < y.level and i or j] = true
          end
        end
      end
    end
  end

  if ui.debug then
    for i, g in ipairs(found) do
      ui.debug(string.format("piece %7.2f %7.2f line %d file %d level %.1f words %s-%s whole %s weak %s%s", g.start, g.stop, g.line, g.file, g.level, tostring(g.first), tostring(g.last), tostring(g.whole), tostring(g.weak), drop[i] and " DROPPED" or ""))
    end
  end

  -- 3. Pieces of one line cut apart: join them into one region, or keep a
  -- region per piece. They join when each picks up later in the line and
  -- nothing else from the same recording comes between.
  local pieces = {}
  for i, g in ipairs(found) do
    if not drop[i] then
      -- The piece this one carries on: same line, later in it. When joining,
      -- a piece touching another of its line joins it too ("No. No.").
      local prev, touching
      for k = #pieces, 1, -1 do
        local o = pieces[k]
        if g.start - o.stop > 4 then break end
        if o.line == g.line then
          if o.first and g.first and g.first > o.first and not (o.whole and g.whole) then prev = o end
          touching = g.start - o.stop <= 0.25 and o
          break
        end
        if o.file == g.file then break end
      end
      if opt.join then prev = prev or touching end
      if prev and opt.join then
        prev.stop, prev.words_to = math.max(prev.stop, g.stop), math.max(prev.words_to, g.words_to)
        prev.first, prev.last = prev.first or g.first, math.max(prev.last or -1, g.last or -1)
        prev.weak = prev.weak and g.weak
      else
        if prev then prev.next, g.prev = g, prev end
        pieces[#pieces + 1] = g
      end
    end
  end
  local out = {}
  for _, g in ipairs(pieces) do
    if not g.weak or (g.prev and not g.prev.weak) or (g.next and not g.next.weak) then out[#out + 1] = g end
  end

  -- 4. Don't let a region run into the next line's words.
  for i = 1, #out - 1 do
    local x, y = out[i], out[i + 1]
    if x.line ~= y.line and x.stop > y.start and x.words_to <= y.words_from then
      local c = math.min(x.stop, math.max(y.start, (x.words_to + y.words_from) / 2))
      x.stop, y.start = c, c
    end
  end

  for _, g in ipairs(out) do
    if opt.beats then
      g.start, g.stop = snap(g.start, false, opt.snap), snap(g.stop, true, opt.snap)
    else
      g.start, g.stop = math.max(0, g.start - opt.pad_before), g.stop + opt.pad_after
    end
    local line = r.lines[g.line]
    local who = title_case(r.speakers[line.speaker] or "")
    local text = line.text
    if not opt.join and not g.whole and g.first then text = words_of(line.text, g.first, g.last) end
    g.name = string.format("%s%s: %s", opt.numbers and (line.number .. " ") or "", who, opt.shorten and snippet(text, 8) or text)
    local c = PALETTE[(line.speaker % #PALETTE) + 1]
    g.color = reaper.ColorToNative(c[1], c[2], c[3]) | 0x1000000
  end
  return out
end

-- Put each region in the lowest layer that's free where it starts, so ones
-- that overlap end up one above another. Returns how many layers it takes.
local function stack(plan)
  local order = {}
  for i = 1, #plan do order[i] = i end
  table.sort(order, function(x, y) return plan[x].start < plan[y].start end)
  local ends, layers = {}, 1
  for _, i in ipairs(order) do
    local g = plan[i]
    local k = 1
    while ends[k] and ends[k] > g.start + 1e-6 do k = k + 1 end
    ends[k], g.layer = g.stop, k
    layers = math.max(layers, k)
  end
  return layers
end

local function lane_count() return math.floor(reaper.GetSetProjectInfo(0, "RULER_LANE_COUNT", 0, false)) end

local function lane_named(name)
  for i = 0, lane_count() - 1 do
    local _, x = reaper.GetSetProjectInfo_String(0, "RULER_LANE_NAME:" .. i, "", false)
    if x == name then return i end
  end
end

-- The lane new regions go in.
local function region_lane()
  for i = 0, lane_count() - 1 do
    if math.floor(reaper.GetSetProjectInfo(0, "RULER_LANE_DEFAULT:" .. i, 0, false)) & 1 == 1 then return i end
  end
  return 0
end

local function layer_name(k) return NAME .. " " .. k end

-- The ruler lane for each layer: the regions lane, then lanes of our own
-- ("Script Regions 2", "Script Regions 3"...) right under it, made the first
-- time they're needed. When the earlier regions were replaced, ours that
-- aren't needed this time are hidden (they'd be empty).
local function layer_lanes(layers, hide_unused)
  for k = 2, layers do
    if not lane_named(layer_name(k)) then
      local n = lane_count()
      reaper.GetSetProjectInfo(0, "RULER_LANE_ORDER:" .. n, -1, true)
      reaper.GetSetProjectInfo_String(0, "RULER_LANE_NAME:" .. n, layer_name(k), true)
      local above = k == 2 and region_lane() or lane_named(layer_name(k - 1))
      if above and above + 1 < n then reaper.GetSetProjectInfo(0, "RULER_LANE_ORDER:" .. n, above + 1, true) end
    end
  end
  local lanes = { region_lane() }
  for k = 2, layers do lanes[k] = lane_named(layer_name(k)) end
  local k = 2
  while true do
    local i = lane_named(layer_name(k))
    if not i then break end
    if k <= layers then
      reaper.GetSetProjectInfo(0, "RULER_LANE_HIDDEN:" .. i, 0, true)
    elseif hide_unused then
      reaper.GetSetProjectInfo(0, "RULER_LANE_HIDDEN:" .. i, 1, true)
    end
    k = k + 1
  end
  return lanes
end

-- Returns how many earlier regions were removed and how many lanes the new
-- ones take.
local function make_regions(plan, opt)
  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)
  local removed = opt.replace and remove_previous() or 0
  local layers = opt.lanes and stack(plan) or 1
  local lanes = HAS_LANES and layer_lanes(layers, opt.replace) or nil
  local saved = {}
  if not opt.replace then
    local _, prev = reaper.GetProjExtState(0, EXT, "regions")
    saved[1] = prev ~= "" and prev or nil
  end
  for _, g in ipairs(plan) do
    local idx
    if HAS_LANES then
      local m = reaper.AddRegionOrMarker(0, true, g.start, g.stop, g.name, -1, g.color)
      if m then
        if lanes and lanes[g.layer] then reaper.SetRegionOrMarkerInfo_Value(0, m, "I_LANENUMBER", lanes[g.layer]) end
        idx = math.floor(reaper.GetRegionOrMarkerInfo_Value(0, m, "I_NUMBER"))
      end
    else
      idx = reaper.AddProjectMarker2(0, true, g.start, g.stop, g.name, -1, g.color)
    end
    if idx and idx >= 0 then saved[#saved + 1] = idx .. "\t" .. g.name end
  end
  reaper.SetProjExtState(0, EXT, "regions", table.concat(saved, "\n"))
  reaper.PreventUIRefresh(-1)
  reaper.UpdateTimeline()
  reaper.Undo_EndBlock(NAME, -1)
  return removed, layers
end

local function summary(files, r, plan, removed, layers)
  local lines_hit, lines_total = {}, 0
  for _, g in ipairs(plan) do lines_hit[g.line] = true end
  local hit = 0
  for _ in pairs(lines_hit) do hit = hit + 1 end
  for _ in pairs(r.lines) do lines_total = lines_total + 1 end
  local out = { string.format("Made %d regions for %d of %d lines from %d recordings.", #plan, hit, lines_total, #files) }
  if removed > 0 then out[#out + 1] = string.format("Replaced the %d regions from last time.", removed) end
  if (layers or 1) > 1 then out[#out + 1] = string.format("Lines that overlap are stacked in %d ruler lanes.", layers) end
  out[#out + 1] = ""
  for i, f in ipairs(files) do
    local fr = r.files[i - 1] or {}
    local name = f.path:match("[^/\\]+$") or f.path
    local who
    if fr.voice == "track" then who = title_case(r.speakers[fr.speaker] or "?") .. " (track name)"
    elseif fr.voice == "auto" then who = title_case(r.speakers[fr.speaker] or "?") .. " (from the words)"
    elseif fr.voice == "all" then who = "several voices"
    end
    if fr.error and fr.error ~= "" then
      out[#out + 1] = string.format("%s: couldn't read it: %s", name, fr.error)
    else
      local shift = (fr.shift and math.abs(fr.shift) >= 0.0005) and string.format(" (REAPER plays it %d ms later than it decodes, allowed for)", math.floor(fr.shift * 1000 + 0.5)) or ""
      local n = fr.found or 0
      local gated = (fr.gated or 0) > 0 and string.format(" (%d more under the gate)", fr.gated) or ""
      out[#out + 1] = string.format("%s: %s, %d line%s%s%s", name, who or "?", n, n == 1 and "" or "s", gated, shift)
    end
  end
  return table.concat(out, "\n")
end

-- ---- running the helper without freezing REAPER ------------------------------

-- Where this run's files go: a unique prefix in the temp folder (plain files,
-- so they can all be deleted again; Lua can't remove folders).
local function temp_base()
  local base = os.getenv("TEMP") or os.getenv("TMP") or reaper.GetResourcePath()
  return string.format("%s%sscript-regions-%d-%d", base, SEP, os.time(), math.random(100000, 999999))
end

local function cleanup(base, extra)
  for _, n in ipairs({ "-job.txt", "-out.txt", "-out.tmp", "-progress.txt", "-progress.tmp", "-cancel" }) do
    os.remove(base .. n)
  end
  for _, f in ipairs(extra or {}) do os.remove(f) end
end

-- REAPER doesn't always play a file's first sample where other decoders put
-- it: lossy formats start with encoder padding, which REAPER skips
-- differently (77 ms on a LAME MP3). So the helper gets a few seconds of what
-- REAPER actually plays from some of the file's items, and lines its own
-- decode up against them. Returns the job field ("at|rate|file;...") and the
-- files written.
local function probes(f, base, n)
  local fields, files = {}, {}
  if not f.srate or f.srate <= 0 then return "", files end
  local plain = {}
  for _, it in ipairs(f.items) do
    if math.abs(it.rate - 1) < 1e-9 and it.len >= 1 then plain[#plain + 1] = it end
  end
  table.sort(plain, function(x, y) return x.len > y.len end)
  for k = 1, math.min(3, #plain) do
    local it = plain[k]
    local secs = math.min(3, it.len - 0.2)
    local t0 = (it.len - secs) / 2 -- the middle, away from fades
    local count = math.floor(f.srate * secs)
    local buf = reaper.new_array(count)
    local acc = reaper.CreateTakeAudioAccessor(it.take)
    local ok = reaper.GetAudioAccessorSamples(acc, f.srate, 1, t0, count, buf)
    reaper.DestroyAudioAccessor(acc)
    if ok == 1 then
      local t = buf.table()
      local parts = {}
      for i = 1, #t, 4096 do
        local j = math.min(i + 4095, #t)
        parts[#parts + 1] = string.pack("<" .. string.rep("f", j - i + 1), table.unpack(t, i, j))
      end
      local file = string.format("%s-probe-%d-%d.f32", base, n, k)
      if write_file(file, table.concat(parts)) then
        fields[#fields + 1] = string.format("%.6f|%d|%s", it.offs + t0, f.srate, file)
        files[#files + 1] = file
      end
    end
  end
  return table.concat(fields, ";"), files
end

-- A small window with a bar and a Cancel button while the helper works.
local Progress = {}
Progress.__index = Progress

function Progress.open()
  local self = setmetatable({ frac = 0, msg = "Starting", was_down = false, open = true }, Progress)
  open_window(440, 110)
  return self
end

-- Returns "cancel" when the user asks to stop, "closed" if the window went away.
function Progress:draw()
  if not self.open then return nil end
  local ch = gfx.getchar()
  if ch < 0 then self.open = false return "closed" end
  gfx.set(0.13, 0.13, 0.14) gfx.rect(0, 0, gfx.w, gfx.h, 1)
  gfx.set(0.85, 0.85, 0.85) gfx.x, gfx.y = 16, 16 gfx.drawstr(self.msg)
  local bw = gfx.w - 32
  gfx.set(0.25, 0.25, 0.27) gfx.rect(16, 46, bw, 8, 1)
  gfx.set(0.9, 0.62, 0.0) gfx.rect(16, 46, math.floor(bw * self.frac + 0.5), 8, 1)
  gfx.set(0.6, 0.6, 0.6) gfx.x, gfx.y = 16, 66 gfx.drawstr(string.format("%d%%", math.floor(self.frac * 100 + 0.5)))
  local bx, by, bwid, bh = gfx.w - 96, 70, 80, 26
  local over = gfx.mouse_x >= bx and gfx.mouse_x < bx + bwid and gfx.mouse_y >= by and gfx.mouse_y < by + bh
  gfx.set(over and 0.32 or 0.24, over and 0.32 or 0.24, over and 0.34 or 0.26) gfx.rect(bx, by, bwid, bh, 1)
  gfx.set(0.9, 0.9, 0.9)
  local tw, th = gfx.measurestr("Cancel")
  gfx.x, gfx.y = bx + (bwid - tw) / 2, by + (bh - th) / 2
  gfx.drawstr("Cancel")
  gfx.update()
  local down = gfx.mouse_cap & 1 == 1
  local clicked = self.was_down and not down and over
  self.was_down = down
  if clicked or ch == 27 then return "cancel" end
  return nil
end

function Progress:close()
  if self.open then gfx.quit() end
  self.open = false
end

-- Start the helper and call `done(result)` when it has finished. While it runs,
-- REAPER stays usable.
local function run_helper(script_path, files, opt, done)
  local base = temp_base()
  local job, out, prog, cancel = base .. "-job.txt", base .. "-out.txt", base .. "-progress.txt", base .. "-cancel"
  local rows, probe_files = {}, {}
  for i, f in ipairs(files) do
    local field, written = probes(f, base, i)
    for _, p in ipairs(written) do probe_files[#probe_files + 1] = p end
    rows[#rows + 1] = f.path .. "\t" .. (f.hint or "") .. "\t" .. field
  end
  if not write_file(job, table.concat(rows, "\n") .. "\n") then
    cleanup(base, probe_files)
    return done({ error = "couldn't write to " .. job })
  end
  local args = { quote(HELPER), "--script", quote(script_path), "--job", quote(job), "--out", quote(out), "--progress", quote(prog), "--cancel", quote(cancel), "--model", opt.model }
  if opt.gate then
    args[#args + 1] = "--gate"
    args[#args + 1] = string.format("%g", opt.gate)
  end
  local cmd = table.concat(args, " ")
  reaper.ExecProcess(cmd, -2)

  local win = ui.progress_window and ui.progress_window() or Progress.open()
  local stopping, last_change, last_text = false, reaper.time_precise(), ""
  local function finish(result)
    win:close()
    cleanup(base, probe_files)
    done(result)
  end
  local function tick()
    local text = read_file(out)
    if text and text:sub(-1) == "\n" then
      return finish(parse_result(text))
    end
    local p = read_file(prog)
    if p and p ~= last_text then
      last_text, last_change = p, reaper.time_precise()
      local frac, msg = p:match("^([%d%.]+)\t([^\n]*)")
      if frac then win.frac, win.msg = tonumber(frac) or 0, msg end
    end
    -- The helper always writes a result, even on errors. Silence this long
    -- means it never started or died.
    if reaper.time_precise() - last_change > 900 then
      return finish({ error = "the helper stopped responding" })
    end
    local action = win:draw()
    if (action == "cancel" or action == "closed") and not stopping then
      stopping = true
      write_file(cancel, "stop")
      win.msg = "Stopping..."
    end
    reaper.defer(tick)
  end
  tick()
end

-- ---- main --------------------------------------------------------------------

local function main()
  if not reaper.file_exists(HELPER) then
    return ui.message("The helper program is missing. Put script-regions.exe next to this script:\n" .. HELPER)
  end
  local script_path = ui.ask_script()
  if not script_path then return end
  ui.ask_options(function(raw)
    if not raw then return end
    local opt = parse_options(raw)

    local files = collect(opt.selected, opt.tracks)
    if #files == 0 then
      return ui.message(opt.selected and "Select some audio items on the chosen tracks first." or "There are no audio items on the chosen tracks.")
    end

    run_helper(script_path, files, opt, function(r)
      if r.error then
        if r.error ~= "cancelled" then ui.message("Couldn't make regions: " .. r.error) end
        return
      end
      local plan = plan_regions(files, r, opt)
      local removed, layers = make_regions(plan, opt)
      ui.message(summary(files, r, plan, removed, layers))
      if opt.beats and reaper.GetSetProjectInfo(0, "PROJECT_TIMEBASE", 0, false) == 0 then
        if ui.confirm("The regions are on the beat now, but this project's timebase is Time, so they won't move if the tempo changes.\n\nTo make them follow the tempo, set Project Settings > \"Timebase for items/envelopes/markers\" to Beats. Open Project Settings now?") then
          reaper.Main_OnCommand(40021, 0) -- File: Project settings...
        end
      end
      if ui.finished then ui.finished(plan) end
    end)
  end)
end

-- A test can set SCRIPT_REGIONS_TEST to a table of replacements for `ui`.
if SCRIPT_REGIONS_TEST then
  for k, v in pairs(SCRIPT_REGIONS_TEST) do ui[k] = v end
end

main()
