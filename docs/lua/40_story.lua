-- Story panel: which stage the game is in, jumps to a chapter or one of its save points, and the
-- event flags. Not tested in the game yet; how it works is in lib/story.lua.
local S = require "lib.story"

local chapter = vw.get("story.chapter", 1)
local group = vw.get("story.flag_group", 1)
local only_set = vw.get("story.only_set", false)
local filter, allow = "", false
local MAX_ROWS = 300

local function jumps()
  ui.text_disabled("Save in another slot first.")
  local list = S.chapters()
  if #list == 0 then ui.text_disabled("No chapter list yet") return end
  local labels = {}
  for i, no in ipairs(list) do labels[i] = string.format("%s (%s)", S.episode_label(no) or "?", S.stage_label(no)) end
  chapter = math.max(1, math.min(chapter, #labels))
  ui.width(200); chapter = ui.combo("##chapter", chapter, labels); vw.put("story.chapter", chapter)
  local no = list[chapter]
  ui.text_disabled("Start / Gate go straight to this chapter, keeping items, flags and the party.")
  local points = S.save_points(no)
  if #points == 0 then
    if ui.button("Start") then S.goto_stage(no, S.START_GATE) end
  end
  for i, p in ipairs(points) do
    ui.id(i, function()
      if ui.button(p.gate == S.START_GATE and "Start" or string.format("Gate %d", p.gate)) then
        S.goto_stage(no, p.gate)
      end
      ui.tooltip(string.format("Save point %d, gate %d", p.id, p.gate))
    end)
    if i % 5 ~= 0 and i < #points then ui.same_line() end
  end
  ui.separator()
  ui.text_disabled("Game screens (the chapter above is not used):")
  if ui.button("Title screen") then S.title() end
  ui.same_line()
  if ui.button("Stage select menu") then S.chapter_select() end
  ui.tooltip("The game's own developer stage select: pick the chapter, gate and sex there. Entering a stage from it resets sex, names and worn clothes.")
end

local function flags()
  if not S.flag_base() then ui.text_disabled("No game data yet") return end
  local groups, members = S.flag_groups()
  group = math.max(1, math.min(group, #groups))
  ui.width(110); group = ui.combo("##flag_group", group, groups); vw.put("story.flag_group", group)
  ui.same_line(); ui.width(180); filter = ui.input_text("Filter##flags", filter)
  ui.tooltip("Part of the name, or a flag number")
  ui.same_line(); only_set = ui.checkbox("Only set", only_set); vw.put("story.only_set", only_set)
  allow = ui.checkbox("Allow changes", allow)
  ui.tooltip("Writes with the game's own function. Scripts check flags at fixed points (stage start, waits, talks), so most changes show after the stage is entered again. Saving keeps them.")

  local list, f = members[groups[group]], filter:upper()
  local set = 0
  for _, n in ipairs(list) do if S.flag(n) then set = set + 1 end end
  ui.text(string.format("%d of %d set", set, #list))
  local rows = 0
  for _, n in ipairs(list) do
    local on, name = S.flag(n), S.flag_name(n)
    if (f == "" or name:find(f, 1, true) or tostring(n) == f) and (on or not only_set) then
      rows = rows + 1
      if rows > MAX_ROWS then ui.text_disabled("... more: use the filter") break end
      local label = string.format("%4d %s", n, name)
      if allow then
        ui.id(n, function()
          local v = ui.checkbox(label, on)
          if v ~= on then S.set_flag(n, v) end
        end)
      elseif on then
        ui.text_color(0x80ff80, "[x] " .. label)
      else
        ui.text_disabled("[ ] " .. label)
      end
    end
  end
end

vw.panel("Story", function()
  local no, gate, pending = S.current()
  ui.text(string.format("Stage %s%s   gate %s%s", no and S.stage_label(no) or "?",
    no and S.episode_label(no) and ("  " .. S.episode_label(no)) or "", gate or "?",
    pending and "   (changing)" or ""))
  ui.tooltip("Gate: where the stage was entered; 10 is its start")
  if S.status ~= "" then ui.text(S.status) end
  if ui.header("Chapters (experiment)") then jumps() end
  if ui.header("Event flags") then flags() end
end)

vw.on_frame(S.tick)
