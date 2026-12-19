--[[
  REAPER Lua Action
  Insert Drum MIDI Pattern  (v3)

  Fixes vs v2:
   1. END OF PATTERN: CreateNewMIDIItemInProj was called with qnIn = true
      while being passed project TIME, so the MIDI source was created with the
      wrong length whenever tempo ~= 120 BPM. Now created in time (qnIn=false).
   2. END OF PATTERN: grids were built by repeatedly adding to a float, which
      can drift and leave a stray/missing last note (worst with triplets).
      Grid positions are now computed by index (start + i * step).
   3. END OF PATTERN: the last note is no longer shortened just because it sits
      close to the item end (length is based on the grid step, only clipped to
      the item boundary).
   4. Multi-measure lengths now add up the REAL measures (time-signature
      changes are respected) instead of repeating the first bar's length.
   5. Triplet feel: "Eighth Note + Triplet" is now 3 notes per quarter
      (it used to be 6). Triplet = grid * 2/3.
   6. CENTERING: v2 called reaper.JS_Window_GetViewport, which does not exist,
      so the correction never ran. Now uses JS_Window_GetViewportFromRect
      (monitor under the mouse / the window), and passes the centred position
      straight into gfx.init. Without js_ReaScriptAPI it falls back to
      centring on the mouse cursor.
]]

------------------------------------------------------------
-- CONFIGURATION
------------------------------------------------------------
local PROJ  = 0
local TITLE = "Insert Drum MIDI"

local WINDOW_W = 420
local WINDOW_H = 365

local MIDI_CHANNEL = 9 -- MIDI channel 10, zero based

local EPS = 1e-6

local instruments = {
  { name = "Kick",          note = 36 },
  { name = "Snare",         note = 38 },
  { name = "Rim",           note = 37 },
  { name = "Clap",          note = 39 },
  { name = "Closed Hi-Hat", note = 42 },
  { name = "Open Hi-Hat",   note = 46 },
  { name = "Low Tom",       note = 45 },
  { name = "Mid Tom",       note = 47 },
  { name = "High Tom",      note = 50 },
  { name = "Floor Tom",     note = 43 },
  { name = "Cowbell",       note = 56 },
  { name = "Crash",         note = 49 },
  { name = "Ride",          note = 51 },
  { name = "Ride Bell",     note = 53 },
  { name = "Tambourine",    note = 54 },
  { name = "Shaker",        note = 70 },
}

local instrumentNames = {}
for i, inst in ipairs(instruments) do instrumentNames[i] = inst.name end

local subdivisionNames = {
  "Single Note / Measure", "Half Note", "Quarter Note",
  "Eighth Note", "16th Note", "32nd Note", "64th Note",
}
-- index 1 (single note / measure) is handled separately
local subdivisionQN = { false, 2.0, 1.0, 0.5, 0.25, 0.125, 0.0625 }

local feelNames = { "Normal", "Swing", "Triplet" }

local lengthNames    = { "1 Measure", "x2", "x3", "x4", "x5", "x6", "x7", "x8" }
local lengthMeasures = { 1, 2, 3, 4, 5, 6, 7, 8 }

-- defaults
local instrumentChoice  = 5
local subdivisionChoice = 3
local feelChoice        = 1
local lengthChoice      = 1
local humanize          = 0
local intensity         = 80

------------------------------------------------------------
-- TRACK
------------------------------------------------------------
local track = reaper.GetSelectedTrack(PROJ, 0)
if not track then
  reaper.ShowMessageBox("Please select a track first.", TITLE, 0)
  return
end

------------------------------------------------------------
-- GUI STATE / COLORS
------------------------------------------------------------
local dialogDone    = false
local cancelled     = false
local lastMouseCap  = 0
local frameCount    = 0

local COLORS = {
  background = {0.115, 0.115, 0.125, 1},
  panel      = {0.155, 0.155, 0.170, 1},
  border     = {0.32, 0.32, 0.35, 1},
  text       = {0.92, 0.92, 0.94, 1},
  label      = {0.68, 0.68, 0.72, 1},
  blue       = {0.20, 0.48, 0.78, 1},
  blueHover  = {0.25, 0.55, 0.88, 1},
  button     = {0.22, 0.22, 0.24, 1},
  hover      = {0.28, 0.28, 0.31, 1},
  white      = {1, 1, 1, 1},
  slider     = {0.28, 0.28, 0.31, 1},
  sliderFill = {0.20, 0.48, 0.78, 1},
}

------------------------------------------------------------
-- HELPERS
------------------------------------------------------------
local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function setColor(c) gfx.set(c[1], c[2], c[3], c[4]) end

local function drawRect(x, y, w, h, color, filled)
  setColor(color)
  gfx.rect(x, y, w, h, filled ~= false)
end

local function mouseIn(x, y, w, h)
  return gfx.mouse_x >= x and gfx.mouse_x <= x + w
     and gfx.mouse_y >= y and gfx.mouse_y <= y + h
end

local function drawButton(x, y, w, h, text, hovered, primary)
  local color
  if primary then
    color = hovered and COLORS.blueHover or COLORS.blue
  else
    color = hovered and COLORS.hover or COLORS.button
  end
  drawRect(x, y, w, h, color, true)
  setColor(COLORS.border)
  gfx.rect(x, y, w, h, false)
  gfx.setfont(1, "Arial", 14)
  setColor(COLORS.white)
  local tw = gfx.measurestr(text)
  gfx.x = x + (w - tw) / 2
  gfx.y = y + 7
  gfx.drawstr(text)
end

local function drawDropdown(x, y, w, h, text, hovered)
  drawRect(x, y, w, h, hovered and COLORS.hover or COLORS.panel, true)
  setColor(COLORS.border)
  gfx.rect(x, y, w, h, false)
  gfx.setfont(1, "Arial", 14)
  setColor(COLORS.text)
  gfx.x = x + 10
  gfx.y = y + 7
  gfx.drawstr(text)
  local ax, ay = x + w - 18, y + h / 2
  setColor(COLORS.label)
  gfx.triangle(ax - 5, ay - 3, ax + 5, ay - 3, ax, ay + 4)
end

local function chooseFromList(items, current)
  local oldX, oldY = gfx.x, gfx.y
  gfx.x, gfx.y = gfx.mouse_x, gfx.mouse_y
  local result = gfx.showmenu(table.concat(items, "|"))
  gfx.x, gfx.y = oldX, oldY
  if result >= 1 and result <= #items then return result end
  return current
end

local function drawSlider(x, y, w, value, label)
  gfx.setfont(1, "Arial", 14)
  setColor(COLORS.label)
  gfx.x, gfx.y = x, y
  gfx.drawstr(label)

  local valueText = tostring(math.floor(value + 0.5)) .. "%"
  setColor(COLORS.text)
  gfx.x = x + w - gfx.measurestr(valueText)
  gfx.y = y
  gfx.drawstr(valueText)

  local trackY, trackH = y + 23, 6
  drawRect(x, trackY, w, trackH, COLORS.slider, true)
  local fillW = w * clamp(value, 0, 100) / 100
  drawRect(x, trackY, fillW, trackH, COLORS.sliderFill, true)
  setColor(COLORS.white)
  gfx.circle(x + fillW, trackY + trackH / 2, 6, true)
end

local function sliderValueFromMouse(x, w)
  local value = ((gfx.mouse_x - x) / w) * 100
  return clamp(math.floor(value + 0.5), 0, 100)
end

------------------------------------------------------------
-- GUI LAYOUT
------------------------------------------------------------
local margin = 25
local labelX = margin
local fieldX, fieldW, fieldH = 165, 230, 28

local instrumentY  = 55
local subdivisionY = 91
local feelY        = 127
local lengthY      = 163

local sliderX, sliderW = 25, 370
local humanizeY  = 208
local intensityY = 260

local buttonY, buttonW, buttonH = 315, 110, 30
local insertX, cancelX = 85, 225

local function drawWindow()
  drawRect(0, 0, WINDOW_W, WINDOW_H, COLORS.background, true)

  gfx.setfont(1, "Arial", 18)
  setColor(COLORS.text)
  gfx.x, gfx.y = margin, 16
  gfx.drawstr(TITLE)

  gfx.setfont(1, "Arial", 14)
  setColor(COLORS.label)
  gfx.x, gfx.y = labelX, instrumentY + 7;  gfx.drawstr("Instrument")
  gfx.x, gfx.y = labelX, subdivisionY + 7; gfx.drawstr("Subdivision")
  gfx.x, gfx.y = labelX, feelY + 7;        gfx.drawstr("Feel")
  gfx.x, gfx.y = labelX, lengthY + 7;      gfx.drawstr("Length")

  drawDropdown(fieldX, instrumentY,  fieldW, fieldH, instrumentNames[instrumentChoice],
               mouseIn(fieldX, instrumentY,  fieldW, fieldH))
  drawDropdown(fieldX, subdivisionY, fieldW, fieldH, subdivisionNames[subdivisionChoice],
               mouseIn(fieldX, subdivisionY, fieldW, fieldH))
  drawDropdown(fieldX, feelY,        fieldW, fieldH, feelNames[feelChoice],
               mouseIn(fieldX, feelY,        fieldW, fieldH))
  drawDropdown(fieldX, lengthY,      fieldW, fieldH, lengthNames[lengthChoice],
               mouseIn(fieldX, lengthY,      fieldW, fieldH))

  drawSlider(sliderX, humanizeY,  sliderW, humanize,  "Humanize")
  drawSlider(sliderX, intensityY, sliderW, intensity, "Intensity")

  drawButton(insertX, buttonY, buttonW, buttonH, "Insert",
             mouseIn(insertX, buttonY, buttonW, buttonH), true)
  drawButton(cancelX, buttonY, buttonW, buttonH, "Cancel",
             mouseIn(cancelX, buttonY, buttonW, buttonH), false)
end

------------------------------------------------------------
-- WINDOW CENTERING
------------------------------------------------------------
local OS     = reaper.GetOS() or ""
local IS_MAC = OS:find("OSX") ~= nil or OS:find("macOS") ~= nil

-- Work area of the monitor containing the given screen rect.
-- Uses REAPER's built-in my_getViewport (no extension needed), falling back
-- to js_ReaScriptAPI if that is somehow missing.
local function getScreenRect(x1, y1, x2, y2)
  if reaper.my_getViewport then
    local l, t, r, b = reaper.my_getViewport(0, 0, 0, 0, x1, y1, x2, y2, true)
    if l and r and r ~= l then return l, t, r, b end
  end
  if reaper.JS_Window_GetViewportFromRect then
    local l, t, r, b = reaper.JS_Window_GetViewportFromRect(x1, y1, x2, y2, true)
    if l and r and r ~= l then return l, t, r, b end
  end
  return nil
end

-- Initial position handed to gfx.init: centre of the monitor under the mouse
-- (i.e. where the user just launched the action).
local function initialWindowPos()
  local mx, my = reaper.GetMousePosition()
  local l, t, r, b = getScreenRect(mx, my, mx + 1, my + 1)
  if l then
    local sw = r - l
    local sh = math.abs(b - t)
    local x = math.floor(l + (sw - WINDOW_W) / 2 + 0.5)
    local y
    if t > b then -- macOS: origin bottom-left, larger value = higher up
      y = math.floor(t - (sh - WINDOW_H) / 2 + 0.5)
    else
      y = math.floor(t + (sh - WINDOW_H) / 2 + 0.5)
    end
    return x, y
  end
  -- Last resort: centre on the mouse cursor
  return math.max(0, mx - WINDOW_W // 2), math.max(0, my - WINDOW_H // 2)
end

-- Correct the position once the native frame exists (outer size includes
-- title bar / borders, which gfx.init's client size doesn't know about).
local function centerNativeWindow()
  if not (reaper.JS_Window_Find and reaper.JS_Window_GetRect
      and reaper.JS_Window_SetPosition) then
    return
  end

  local hwnd = reaper.JS_Window_Find(TITLE, true)
  if not hwnd then return end

  local ok, l, t, r, b = reaper.JS_Window_GetRect(hwnd)
  if not ok then return end

  local w = r - l
  local h = math.abs(b - t)
  if w <= 0 or h <= 0 then return end

  -- Monitor: the one the user's mouse is on (where they just launched the
  -- action); fall back to the monitor the window is on.
  local mx, my = reaper.GetMousePosition()
  local sl, st, sr, sb = getScreenRect(mx, my, mx + 1, my + 1)
  if not sl then
    sl, st, sr, sb = getScreenRect(l, t, r, b)
  end
  if not sl then return end

  local sw = sr - sl
  local sh = math.abs(sb - st)

  local newX = math.floor(sl + (sw - w) / 2 + 0.5)
  local newY
  if st > sb then
    -- macOS: origin at bottom-left, "top" is the larger value
    newY = math.floor(st - (sh - h) / 2 + 0.5)
  else
    newY = math.floor(st + (sh - h) / 2 + 0.5)
  end

  reaper.JS_Window_SetPosition(hwnd, newX, newY, w, h)
end

------------------------------------------------------------
-- RANDOM / HUMANIZE
------------------------------------------------------------
math.randomseed(math.floor(reaper.time_precise() * 1000000))

local function humanizePPQ(ppq, spacingPPQ)
  if humanize <= 0 then return ppq end
  local maximum = math.max(1, spacingPPQ * 0.20)
  local amount  = maximum * (humanize / 100)
  return ppq + ((math.random() * 2) - 1) * amount
end

local function humanizeVelocity(v)
  if humanize <= 0 then return v end
  local amount = v * 0.20 * (humanize / 100)
  return math.floor(v + ((math.random() * 2) - 1) * amount + 0.5)
end

------------------------------------------------------------
-- INSERT NOTE
--   startQN : where the grid point is
--   stepQN  : the grid spacing this note represents (used for length +
--             humanize range); the note is only clipped to the item end.
------------------------------------------------------------
local function insertNote(take, startQN, stepQN, itemStartQN, itemEndQN)
  if startQN >= itemEndQN - EPS then return end
  if stepQN <= 0 then return end

  local startPPQ     = reaper.MIDI_GetPPQPosFromProjQN(take, startQN)
  local itemStartPPQ = reaper.MIDI_GetPPQPosFromProjQN(take, itemStartQN)
  local itemEndPPQ   = reaper.MIDI_GetPPQPosFromProjQN(take, itemEndQN)
  local stepPPQ      = reaper.MIDI_GetPPQPosFromProjQN(take, startQN + stepQN) - startPPQ

  local noteLength = math.max(1, stepPPQ * 0.25)

  local s = humanizePPQ(startPPQ, stepPPQ)
  s = clamp(s, itemStartPPQ, math.max(itemStartPPQ, itemEndPPQ - 1))
  s = math.floor(s + 0.5)

  local e = math.min(math.floor(s + noteLength + 0.5), math.floor(itemEndPPQ + 0.5))
  if e <= s then return end

  local velocity = math.floor(1 + (126 * intensity / 100) + 0.5)
  velocity = clamp(humanizeVelocity(velocity), 1, 127)

  reaper.MIDI_InsertNote(take, false, false, s, e, MIDI_CHANNEL,
                         instruments[instrumentChoice].note, velocity, true)
end

------------------------------------------------------------
-- GRIDS (index based: no accumulated floating-point drift)
------------------------------------------------------------
local function gridCount(startQN, endQN, stepQN)
  -- number of grid points strictly inside [start, end)
  return math.max(0, math.ceil((endQN - startQN) / stepQN - EPS))
end

local function insertNormalGrid(take, startQN, endQN, gridQN)
  for i = 0, gridCount(startQN, endQN, gridQN) - 1 do
    insertNote(take, startQN + i * gridQN, gridQN, startQN, endQN)
  end
end

local function insertSwingGrid(take, startQN, endQN, gridQN)
  local pairQN = gridQN * 2
  for i = 0, gridCount(startQN, endQN, pairQN) - 1 do
    local p = startQN + i * pairQN
    insertNote(take, p, pairQN * (2 / 3), startQN, endQN)               -- downbeat
    insertNote(take, p + pairQN * (2 / 3), pairQN * (1 / 3), startQN, endQN) -- swung offbeat
  end
end

local function insertTripletGrid(take, startQN, endQN, gridQN)
  local tripletQN = gridQN * 2 / 3 -- 3 notes in the space of 2
  for i = 0, gridCount(startQN, endQN, tripletQN) - 1 do
    insertNote(take, startQN + i * tripletQN, tripletQN, startQN, endQN)
  end
end

------------------------------------------------------------
-- MEASURES
------------------------------------------------------------
-- Returns a list of the lengths (in QN) of `count` consecutive COMPLETE
-- measures beginning with the measure that contains cursorQN.
-- Walks the real time map, so time-signature changes are respected.
local function getMeasureLengths(cursorQN, count)
  local lengths = {}
  local probeQN = cursorQN
  for i = 1, count do
    local _, mStart, mEnd = reaper.TimeMap_QNToMeasures(PROJ, probeQN)
    if not mStart or not mEnd or mEnd <= mStart then return nil end
    lengths[i] = mEnd - mStart
    probeQN = mEnd + 0.001 -- inside the next measure
  end
  return lengths
end

------------------------------------------------------------
-- INSERT DRUM PATTERN
------------------------------------------------------------
local function insertDrumPattern()
  local cursorTime = reaper.GetCursorPosition()
  local cursorQN   = reaper.TimeMap2_timeToQN(PROJ, cursorTime)

  local numberOfMeasures = lengthMeasures[lengthChoice] or 1
  local lengths = getMeasureLengths(cursorQN, numberOfMeasures)
  if not lengths then
    reaper.ShowMessageBox("Could not determine the measure at the edit cursor.", TITLE, 0)
    return
  end

  local totalQN = 0
  for _, l in ipairs(lengths) do totalQN = totalQN + l end

  local patternStartQN = cursorQN
  local patternEndQN   = cursorQN + totalQN

  local itemStartTime = reaper.TimeMap2_QNToTime(PROJ, patternStartQN)
  local itemEndTime   = reaper.TimeMap2_QNToTime(PROJ, patternEndQN)
  if not itemStartTime or not itemEndTime or itemEndTime <= itemStartTime then
    reaper.ShowMessageBox("Invalid MIDI item boundaries.", TITLE, 0)
    return
  end

  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)

  local function bail(msg)
    reaper.PreventUIRefresh(-1)
    reaper.Undo_EndBlock("Insert Drum MIDI", -1)
    reaper.ShowMessageBox(msg, TITLE, 0)
  end

  -- qnIn = FALSE: we are passing project TIME, not quarter notes.
  -- (v2 passed true here, which made the source the wrong length at any
  --  tempo other than 120 BPM.)
  local item = reaper.CreateNewMIDIItemInProj(track, itemStartTime, itemEndTime, false)
  if not item then return bail("Could not create the MIDI item.") end

  local take = reaper.GetActiveTake(item)
  if not take or not reaper.TakeIsMIDI(take) then
    reaper.DeleteTrackMediaItem(track, item)
    return bail("Could not create a MIDI take.")
  end

  reaper.SetMediaItemInfo_Value(item, "B_LOOPSRC", 0)

  if subdivisionChoice == 1 then
    -- one note at the start of each complete measure
    local pos = patternStartQN
    for _, len in ipairs(lengths) do
      insertNote(take, pos, len, patternStartQN, patternEndQN)
      pos = pos + len
    end
  else
    local gridQN = subdivisionQN[subdivisionChoice]
    if not gridQN then
      reaper.DeleteTrackMediaItem(track, item)
      return bail("Invalid subdivision.")
    end
    if feelChoice == 2 then
      insertSwingGrid(take, patternStartQN, patternEndQN, gridQN)
    elseif feelChoice == 3 then
      insertTripletGrid(take, patternStartQN, patternEndQN, gridQN)
    else
      insertNormalGrid(take, patternStartQN, patternEndQN, gridQN)
    end
  end

  reaper.MIDI_Sort(take)

  -- Keep the item glued to the musical grid if the tempo map changes later.
  reaper.SetMediaItemInfo_Value(item, "C_BEATATTACHMODE", 1)

  reaper.SetOnlyTrackSelected(track)
  reaper.SetMediaItemSelected(item, true)
  reaper.UpdateItemInProject(item)
  reaper.UpdateArrange()

  reaper.PreventUIRefresh(-1)
  reaper.Undo_EndBlock("Insert Drum MIDI - " .. instruments[instrumentChoice].name, -1)
end

------------------------------------------------------------
-- GUI LOOP
------------------------------------------------------------
local function finishInsert()
  dialogDone = true
  gfx.quit()
end

local function cancelDialog()
  cancelled = true
  dialogDone = true
  gfx.quit()
end

local function guiLoop()
  local char = gfx.getchar()
  if char == -1 or char == 27 then return cancelDialog() end
  if char == 13 then return finishInsert() end

  -- Re-centre once the native frame exists (first few frames only, so we
  -- never fight the user if they drag the window).
  frameCount = frameCount + 1
  if frameCount == 2 or frameCount == 4 then centerNativeWindow() end

  drawWindow()

  local mouseCap  = gfx.mouse_cap
  local leftDown  = (mouseCap & 1) ~= 0
  local clicked   = leftDown and (lastMouseCap & 1) == 0

  if clicked then
    if mouseIn(fieldX, instrumentY, fieldW, fieldH) then
      instrumentChoice = chooseFromList(instrumentNames, instrumentChoice)
      lastMouseCap = mouseCap
      reaper.defer(guiLoop)
      return
    elseif mouseIn(fieldX, subdivisionY, fieldW, fieldH) then
      subdivisionChoice = chooseFromList(subdivisionNames, subdivisionChoice)
      lastMouseCap = mouseCap
      reaper.defer(guiLoop)
      return
    elseif mouseIn(fieldX, feelY, fieldW, fieldH) then
      feelChoice = chooseFromList(feelNames, feelChoice)
      lastMouseCap = mouseCap
      reaper.defer(guiLoop)
      return
    elseif mouseIn(fieldX, lengthY, fieldW, fieldH) then
      lengthChoice = chooseFromList(lengthNames, lengthChoice)
      lastMouseCap = mouseCap
      reaper.defer(guiLoop)
      return
    elseif mouseIn(insertX, buttonY, buttonW, buttonH) then
      return finishInsert()
    elseif mouseIn(cancelX, buttonY, buttonW, buttonH) then
      return cancelDialog()
    end
  end

  if leftDown then
    if mouseIn(sliderX, humanizeY + 14, sliderW, 25) then
      humanize = sliderValueFromMouse(sliderX, sliderW)
    elseif mouseIn(sliderX, intensityY + 14, sliderW, 25) then
      intensity = sliderValueFromMouse(sliderX, sliderW)
    end
  end

  lastMouseCap = mouseCap
  reaper.defer(guiLoop)
end

local function waitForDialog()
  if not dialogDone then
    reaper.defer(waitForDialog)
    return
  end
  if cancelled then return end
  insertDrumPattern()
end

------------------------------------------------------------
-- OPEN WINDOW (already positioned at screen centre)
------------------------------------------------------------
local startX, startY = initialWindowPos()
gfx.init(TITLE, WINDOW_W, WINDOW_H, 0, startX, startY)

reaper.defer(guiLoop)
reaper.defer(waitForDialog)
