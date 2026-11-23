-- Story: chapters (stages), their save points and the event flags. Addresses are PS4 addresses
-- (vw.va). What the game does, from its code and scripts:
--   Stage manager *(0x1386ad0): +0x20 the requested next stage (0: none), +0x28 the current one.
--   Its vtable+0x38 (0x352e20)(out, mgr, type) only queues a request: *out = 1, or 0 while another
--   request is pending. The manager switches stages in its update (0x352cf0).
--   Before a request the chapter select (0x6c7eb0) and the title (0x6caa00) set the entry gate:
--   *(0x148d5cc) = gate, *(0x148d5c8) = 0, *(0x148d5d0) = -1. Player.setNextStage (0x607d00) is
--   no model: its own list of stages stops at 213 and sends 214-218 to the chapter select.
--   Stage number <-> type: 29 pairs {i32 number, ptr type} at 0x13be8d0 (lookups 0x5cf6f0 and
--   0x5cf8d0): 201-218, 2102 and 2103 (210_2, 210_3), 0 the title, 1 the chapter select, 900-905 and
--   10206 test stages.
--   Chapter order: the chapter select lists 19 stage numbers at 0x10d8250 (216 before 215, no 217).
--   Save points: 80 records of 0x30 bytes at 0x126c720: i32 id +0, stage +0x10, gate +0x14. Gate 10
--   starts a stage, the others are checkpoints inside it.
--   Event flags: bit n of the u32 array at *(0x13361f0)+0x734 (EventFlag.Check 0x673870); the game
--   writes one with 0x31fae0(array, n, &value). The same block holds the stage and gate of the save
--   (+0x3188, +0x3190), so saving keeps changed flags.
local U = require "lib.units"
local M = {}

local MGR, REQUEST, GOTO_TITLE = 0x1386ad0, 0x352e20, 0x608040
local GATE, GATE_B, GATE_C = 0x148d5cc, 0x148d5c8, 0x148d5d0
local STAGES, STAGE_COUNT = 0x13be8d0, 29
local ORDER, ORDER_COUNT = 0x10d8250, 19
local SAVE_POINTS, SAVE_POINT_COUNT = 0x126c720, 80
local GAME_DATA, FLAGS, SET_FLAG = 0x13361f0, 0x734, 0x31fae0
M.FLAG_COUNT = 2705
M.TITLE, M.CHAPTER_SELECT, M.START_GATE = 0, 1, 10

-- Names come from the game's lua/Flag (kyoei_re/tools/flag_names.py); without them flags show numbers.
local ok, names = pcall(require, "lib.flag_names")
M.FLAG_NAMES = ok and type(names) == "table" and names or {}

function M.stage_label(no)
  if no == 2102 then return "210-2" elseif no == 2103 then return "210-3" end
  if no == M.TITLE then return "title" elseif no == M.CHAPTER_SELECT then return "chapter select" end
  return tostring(no)
end

-- The name the game's stage select gives a stage: episodes 1-17, episode 10 in three parts
-- (210, 2102, 2103). nil for stages not in the chapter list.
function M.episode_label(no)
  local list, ep = M.chapters(), 0
  for _, n in ipairs(list) do
    if n == 2102 then
      if no == n then return "Episode 10 part 2a" end
    elseif n == 2103 then
      if no == n then return "Episode 10 part 2b" end
    else
      ep = ep + 1
      if no == n then return n == 210 and "Episode 10 part 1" or ("Episode " .. ep) end
    end
  end
end

-- number -> type address and type (PS4 address) -> number, from the game's table, which it fills
-- at start.
local by_no, by_type
local function stage_table()
  if by_no then return by_no, by_type end
  local t, r = {}, {}
  for i = 0, STAGE_COUNT - 1 do
    local e = vw.va(STAGES) + i * 0x10
    local no, ty = vw.read_i32(e), vw.read_ptr(e + 8)
    if not no or not ty or ty == 0 then return {}, {} end
    t[no] = ty
    r[vw.rva(ty) or ty] = no
  end
  by_no, by_type = t, r
  return t, r
end

function M.manager()
  local m = vw.read_ptr(vw.va(MGR))
  if m and m ~= 0 then return m end
end

-- Current stage number (nil when not known), the gate it was entered by, and whether a change is
-- pending.
function M.current()
  local m = M.manager()
  if not m then return nil end
  local _, rev = stage_table()
  local cur = vw.read_ptr(m + 0x28)
  local no = cur and cur ~= 0 and rev[U.type_of(cur) or 0] or nil
  return no, vw.read_i32(vw.va(GATE)), (vw.read_ptr(m + 0x20) or 0) ~= 0
end

-- Stage numbers in story order, as the chapter select lists them.
local chapters
function M.chapters()
  if chapters then return chapters end
  local t = {}
  for i = 0, ORDER_COUNT - 1 do
    local no = vw.read_i32(vw.va(ORDER) + i * 4)
    if not no then return {} end
    t[#t + 1] = no
  end
  chapters = t
  return t
end

-- Save points of one stage, {id, gate} by gate (one per gate).
function M.save_points(stage)
  local list, seen = {}, {}
  for i = 0, SAVE_POINT_COUNT - 1 do
    local e = vw.va(SAVE_POINTS) + i * 0x30
    local gate = vw.read_i32(e + 0x14)
    if vw.read_i32(e + 0x10) == stage and gate and not seen[gate] then
      seen[gate] = true
      list[#list + 1] = { id = vw.read_i32(e), gate = gate }
    end
  end
  table.sort(list, function(a, b) return a.gate < b.gate end)
  return list
end

-- ---- Changing stage: one request at a time, sent on the game thread ----

M.status = ""
local job, last_tick
function M.busy() return job ~= nil end

local function send(ticket, label, out)
  if not ticket then M.status = "The call queue is full, try again" return false end
  job = { ticket = ticket, label = label, out = out, frames = 0 }
  M.status = "Sending: " .. label
  return true
end

local function request(no, gate, label)
  if job then M.status = "Still sending: " .. job.label return false end
  local m = M.manager()
  if not m then M.status = "No stage manager yet" return false end
  if (vw.read_ptr(m + 0x20) or 0) ~= 0 then M.status = "The game is already changing stage" return false end
  if vw.read_ptr((vw.read_ptr(m) or 0) + 0x38) ~= vw.va(REQUEST) then
    M.status = "The stage manager is not the expected one: nothing sent"
    return false
  end
  local ty = stage_table()[no]
  if not ty then M.status = "Unknown stage " .. tostring(no) return false end
  if gate then
    vw.write_i32(vw.va(GATE), gate)
    vw.write_i32(vw.va(GATE_B), 0)
    vw.write_i32(vw.va(GATE_C), -1)
  end
  local out = vw.scratch()
  vw.write_i32(out, -1)
  return send(vw.call(vw.va(REQUEST), out, m, ty), label, out)
end

-- Stage no (201 ... 218, 2102, 2103) entered by gate (10: its start; or a save point's gate).
function M.goto_stage(no, gate)
  return request(no, gate, string.format("stage %s gate %d", M.stage_label(no), gate))
end
function M.chapter_select() return request(M.CHAPTER_SELECT, nil, "chapter select") end
function M.title()
  if job then M.status = "Still sending: " .. job.label return false end
  return send(vw.call(vw.va(GOTO_TITLE)), "title screen")
end

-- Call from vw.on_frame.
function M.tick()
  local f = vw.frame()
  if not job or f == last_tick then return end
  last_tick = f
  job.frames = job.frames + 1
  local r = vw.call_result(job.ticket)
  if r == nil then
    if job.frames > 600 then
      M.status = "No answer from the game for " .. job.label
      job = nil
    end
    return
  end
  if r == false then
    M.status = "Lost the call for " .. job.label
  elseif job.out and vw.read_i32(job.out) ~= 1 then
    M.status = "The game refused " .. job.label .. " (another change pending?)"
  else
    M.status = "Requested " .. job.label .. ": the game changes stage now"
  end
  job = nil
end

-- ---- Event flags ----

function M.flag_base()
  local d = vw.read_ptr(vw.va(GAME_DATA))
  if d and d ~= 0 then return d + FLAGS end
end

function M.flag(n)
  local b = M.flag_base()
  local w = b and vw.read_u32(b + (n >> 5) * 4)
  if not w then return nil end
  return (w >> (n & 31)) & 1 == 1
end

-- Written on the game thread by the game's own function, so it cannot race its scripts. Unlike
-- EventFlag.Set it does not answer mails waiting on the flag.
function M.set_flag(n, on)
  local b = M.flag_base()
  if not b then return false end
  local v = vw.scratch() + 0x100
  vw.write_i32(v, 1)
  vw.write_i32(v + 4, 0)
  return vw.call(vw.va(SET_FLAG), b, n, on and v or v + 4) ~= nil
end

function M.flag_name(n) return M.FLAG_NAMES[n] or "" end

-- Groups: the part of the name before the first "_" (201 ... 218, 210A, 2102, CMN, TREASURE ...);
-- all flags in one group when there are no names.
local groups, members
function M.flag_groups()
  if groups then return groups, members end
  groups, members = {}, {}
  for n = 0, M.FLAG_COUNT - 1 do
    local g = M.FLAG_NAMES[n] and M.FLAG_NAMES[n]:match("^([^_]+)") or "all"
    if not members[g] then members[g] = {}; groups[#groups + 1] = g end
    table.insert(members[g], n)
  end
  local function key(g)  -- 2102 (210_2) right after 210
    local n = tonumber(g:match("^%d+"))
    return n and n > 1000 and n / 10 or n
  end
  table.sort(groups, function(a, b)
    local x, y = key(a), key(b)
    if x and y and x ~= y then return x < y end
    if (x ~= nil) ~= (y ~= nil) then return x ~= nil end
    return a < b
  end)
  return groups, members
end

return M
