-- Items panel: give items and wear what you own, without the game's menu.
local U = require "lib.units"

local CATS = {}
for c = 0, 15 do CATS[c + 1] = U.CATEGORY_NAMES[c] and string.format("%d %s", c, U.CATEGORY_NAMES[c]) or tostring(c) end
local cat = vw.get("items.cat", 4)           -- combo index (1-based): category 3
local add_id = vw.get("items.add_id", 3014)
local add_n = vw.get("items.add_n", 1)
local undo, status = nil, ""

-- Changing the model is the game's startEquipItem / isEndEquipItem / endEquipItem (player binding
-- 0x60f970): start = 0x5ce270(code, item id), which creates a UnitEquipExec unit (kept at
-- 0x13bda10); it has finished when its int at +0x70 is negative; end = its vtable+0xa8, then the
-- pointer is cleared. The player's code is *(0x13bda18); the heroine's is 2, Kasiwagi's 3.
-- The game's own scripts (script_cmn) do exactly start, wait (PauseFrame) until isEnd, end, and
-- touch nothing before: the slots are left for the change itself.
local EXEC, PLAYER_CODE, START = 0x13bda10, 0x13bda18, 0x5ce270
local job

-- endEquipItem on whatever change is pending (the game's binding does this without checks).
local function end_exec(after)
  local exec = vw.read_ptr(vw.va(EXEC)) or 0
  if exec == 0 then return false end
  local fn = vw.read_ptr(vw.read_ptr(exec) + 0xa8)
  if not fn then return false end
  job = { stage = "end", ticket = vw.call(fn, exec), frames = 0, after = after }
  return true
end

local function start_equip(code, id)
  if not vw.call then status = "This build cannot call the game yet" return end
  if (vw.read_ptr(vw.va(EXEC)) or 0) ~= 0 then status = "The game is already changing clothes" return end
  local ticket = vw.call(vw.va(START), code, id)
  if not ticket then status = "Call queue full" return end
  job = { stage = "start", ticket = ticket, id = id, frames = 0 }
  status = "Changing to " .. id .. "..."
end

vw.on_frame(function()
  if not job then return end
  job.frames = job.frames + 1
  if job.stage == "start" or job.stage == "apply" or job.stage == "end" then
    local r, thread = vw.call_result(job.ticket)
    if r == nil then
      if job.frames > 300 then status = "The game did not run the call"; job = nil end
      return
    end
    if r == false then status = "Call lost"; job = nil return end
    if job.stage == "apply" then
      local exec = vw.read_ptr(vw.va(EXEC)) or 0
      local fn = exec ~= 0 and vw.read_ptr(vw.read_ptr(exec) + 0xa8)
      if not fn then status = "Lost the change"; job = nil return end
      job.ticket, job.stage, job.frames = vw.call(fn, exec), "end", 0
      return
    end
    if job.stage == "start" then
      job.stage, job.thread, job.frames = "wait", thread, 0
    else
      vw.write_u64(vw.va(EXEC), 0)
      status = job.after or string.format("Wearing %d (ran on thread %s)", job.id, job.thread or "?")
      vw.log(status)
      job = nil
    end
  elseif job.stage == "wait" then
    local exec = vw.read_ptr(vw.va(EXEC)) or 0
    if exec == 0 then status = "The game did not start a change (" .. job.id .. ")"; job = nil return end
    local st = vw.read_i32(exec + 0x70) or 0
    if st < 0 then
      local fn = vw.read_ptr(vw.read_ptr(exec) + 0xa8)
      job.ticket, job.stage, job.frames = vw.call(fn, exec), "end", 0
    elseif job.frames > 600 then
      -- Seen once (6010): the change stayed at 1 and blocked every later one. Give it up.
      local id = job.id
      if not end_exec("Gave up on " .. id .. " after 10 s (try again, outside menus)") then job = nil end
    end
  end
end)

vw.panel("Items", function()
  if not vw.read_ptr(vw.va(U.ITEMS)) then ui.text_disabled("No item data yet") return end

  ui.width(150); add_id = ui.input_int("Item id", add_id); vw.put("items.add_id", add_id)
  ui.same_line(); ui.width(110); add_n = ui.input_int("Count", add_n); vw.put("items.add_n", add_n)
  ui.same_line()
  if ui.button("Set count") then
    local rec, def = U.item(add_id)
    if not rec then
      status = "No item " .. add_id
    else
      local max = vw.read_i32(def + 0x30) or 1
      local n = math.max(0, math.min(add_n, max))
      vw.write_i32(rec + 4, n)
      status = string.format("Item %d: count %d (max %d)", add_id, n, max)
    end
  end
  ui.tooltip("Same as the game's script function that gives items (0x60e970): the count is kept under the item's maximum")

  ui.separator()
  ui.width(120); cat = ui.combo("Category", cat, CATS); vw.put("items.cat", cat)
  local c = cat - 1
  local slot = U.category_slot(c)
  local worn = slot and U.equipped(slot)
  ui.same_line()
  ui.text_disabled(slot and string.format("slot %d, worn %s", slot, tostring(worn)) or "not worn")
  local n = 0
  for rec, def in U.items() do
    if vw.read_i32(def + 8) == c and (vw.read_i32(rec + 4) or 0) > 0 then
      local id = vw.read_u32(rec)
      n = n + 1
      if n % 6 ~= 1 then ui.same_line() end
      local label = string.format("%d x%d%s##w%d", id, vw.read_i32(rec + 4), id == worn and " *" or "", id)
      if ui.button(label) and slot and not job then
        undo = worn
        start_equip(vw.read_i32(vw.va(PLAYER_CODE)) or 1, id)
      end
    end
  end
  if n == 0 then ui.text_disabled("You own none") end
  if slot then ui.text_disabled("Press one to wear it now (player). * = worn.") end
  if undo and not job then
    if ui.button("Back to " .. undo) then
      local back = undo
      start_equip(vw.read_i32(vw.va(PLAYER_CODE)) or 1, back)
      undo = nil
    end
  end
  if not job and (vw.read_ptr(vw.va(EXEC)) or 0) ~= 0 then
    if ui.button("Cancel stuck change") then end_exec("Cancelled the pending change") end
    ui.tooltip("A clothes change is still pending (the game's or one from here) and blocks new ones")
  end
  if status ~= "" then ui.text(status) end
end)
