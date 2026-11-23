-- Free camera: the game's own GxUnitCameraFreeView (a debug camera left in the retail game, never
-- created by it). Addresses are PS4 addresses (vw.va). From the game's code:
--   Camera controller *(*(0x1340800)+0x48): +0x18 the camera in use. 0x34b1b0(ctl, cam, &a, &b)
--   switches it (a: copy the draw list to the new camera; b: also detach the old one).
--   Units are made with 0x355db0(*(0x1336200), list, order, type); cameras live in list 7.
--   GxUnitCameraFreeView (type 0x133d1f0, update 0x21cea0) reads pad +0x554 (0) itself: left stick
--   moves the look-at point +0x670, right stick turns (pitch +0x5a0, yaw +0x5a4), L1/R1-like
--   buttons change the distance +0x640, the analog triggers move up/down; +0x550 non-zero stops
--   all of it. Every camera keeps its look-at point at +0x260 and its eye at +0x80.
local M = {}

local CONTROLLER, UNIT_MANAGER, CREATE, SWITCH = 0x1340800, 0x1336200, 0x355db0, 0x34b1b0
M.FREE_VIEW = 0x133d1f0
-- Camera types seen in the code (GxUnitCamera, GxUnitCameraMotion, GxUnitCameraBase, free view).
M.CAMERA_TYPES = { [0x13351f0] = "GxUnitCamera", [0x1335640] = "GxUnitCameraMotion",
  [0x137d650] = "GxUnitCameraBase", [0x133d1f0] = "GxUnitCameraFreeView",
  [0x1496d08] = "UnitCameraCharTps" }

-- A type object keeps its parent type at +0x10 (seen in game): a camera is any type that has
-- GxUnitCameraBase (0x137d650) among its parents.
function M.is_camera(ty)
  for _ = 1, 16 do
    if not ty or ty == 0 then return false end
    if ty == 0x137d650 then return true end
    local p = vw.read_ptr(vw.va(ty) + 0x10)
    ty = p and vw.rva(p)
  end
  return false
end
M.OFF = { target = 0x670, eye = 0x680, pitch = 0x5a0, yaw = 0x5a4, distance = 0x640, fov = 0x284,
  move = 0x580, move_y = 0x584, turn_x = 0x5d0, turn_y = 0x5d4, frozen = 0x550 }

local U = require "lib.units"

function M.chain()
  local root = vw.read_ptr(vw.va(CONTROLLER))
  local ctl = root and root ~= 0 and vw.read_ptr(root + 0x48)
  local cam = ctl and ctl ~= 0 and vw.read_ptr(ctl + 0x18)
  return root, ctl, cam
end

function M.controller()
  local root = vw.read_ptr(vw.va(CONTROLLER))
  local ctl = root and root ~= 0 and vw.read_ptr(root + 0x48)
  if ctl and ctl ~= 0 then return ctl end
end

function M.active()
  local ctl = M.controller()
  local cam = ctl and vw.read_ptr(ctl + 0x18)
  if cam and cam ~= 0 then return cam end
end

local function stage()
  local m = vw.read_ptr(vw.va(0x1386ad0))
  return m and m ~= 0 and vw.read_ptr(m + 0x28) or nil
end

M.status = ""
local function say(s) if s ~= M.status then vw.log("freecam: " .. s) end M.status = s end
M.free, M.old, M.stage = nil, nil, nil   -- the free camera, the camera it replaced, the stage then
local job

function M.on() return M.free ~= nil and M.active() == M.free end

local function call(fn, ...)
  local t = vw.call(vw.va(fn), ...)
  if not t then say("The call queue is full, try again") end
  return t
end

-- Switches to the free camera (made once per stage), starting at the game camera's look-at point.
function M.enable()
  vw.log("freecam: Free camera pressed")
  if job then say("Busy: " .. job.step) return end
  local ctl, cur = M.controller(), M.active()
  if not ctl or not cur then say("No camera yet") return end
  if not M.is_camera(U.type_of(cur)) then
    say(string.format("The camera in use has an unknown type 0x%X: nothing done", U.type_of(cur) or 0))
    return
  end
  if M.stage ~= stage() then M.free, M.old = nil, nil end
  if cur == M.free then say("Free camera on") return end
  M.old, M.stage = cur, stage()
  if M.free then
    M.place(M.free, cur)
    job = { step = "switch", frames = 0 }
  else
    local mgr = vw.read_ptr(vw.va(UNIT_MANAGER))
    local t = mgr and call(CREATE, mgr, 7, 0, vw.va(M.FREE_VIEW))
    if not t then return end
    job = { step = "create", ticket = t, frames = 0 }
    say("Making the free camera...")
  end
end

function M.disable()
  if job or not M.on() then return end
  job = { step = "restore", frames = 0 }
end

-- copy = 1: 0x3268c0 gives the new camera the old one's list of things to draw (+0x228; the game
-- camera has about 24, a new free camera none, which draws only particles: a black screen).
-- Going back needs no copy: the game camera keeps its list.
local function switch_to(cam, copy)
  local flags = vw.scratch() + 0x200
  vw.write_i32(flags, copy and 1 or 0); vw.write_i32(flags + 4, 0)
  return call(SWITCH, M.controller(), cam, flags, flags + 4)
end

-- Look-at point and distance from the camera it replaces.
function M.place(free, from)
  local tx, ty, tz = vw.read_f32(from + 0x260), vw.read_f32(from + 0x264), vw.read_f32(from + 0x268)
  local ex, ey, ez = vw.read_f32(from + 0x80), vw.read_f32(from + 0x84), vw.read_f32(from + 0x88)
  if not (tx and ex) then return end
  vw.write_f32(free + M.OFF.target, tx); vw.write_f32(free + M.OFF.target + 4, ty); vw.write_f32(free + M.OFF.target + 8, tz)
  local d = math.sqrt((ex - tx) ^ 2 + (ey - ty) ^ 2 + (ez - tz) ^ 2)
  vw.write_f32(free + M.OFF.distance, (d > 1 and d < 100) and d or 5)
  vw.write_f32(free + M.OFF.pitch, 10)
end

-- Look at the player from 5 m.
function M.to_player(free)
  local p = U.player()
  if not p then return end
  local x, y, z = U.pos(p)
  if not (x and y and z) then return end
  vw.write_f32(free + M.OFF.target, x); vw.write_f32(free + M.OFF.target + 4, y + 1.5); vw.write_f32(free + M.OFF.target + 8, z)
  vw.write_f32(free + M.OFF.distance, 5)
  vw.write_f32(free + M.OFF.pitch, 10)
end

-- After a reload the free camera may still be in use: the pointers are kept with vw.put.
local function remember()
  vw.put("freecam.free", M.free or 0); vw.put("freecam.old", M.old or 0); vw.put("freecam.stage", M.stage or 0)
end
local function adopt()
  if M.free then return end
  local f = vw.get("freecam.free", 0)
  if f == 0 then return end
  if M.active() == f and stage() == vw.get("freecam.stage", 0) then
    M.free, M.old, M.stage = f, vw.get("freecam.old", 0), stage()
    say("Free camera still on (after a reload)")
  else
    vw.put("freecam.free", 0)
  end
end

-- Call from vw.on_frame.
function M.tick()
  if not job then adopt() end
  if M.free and M.stage ~= stage() then
    M.free, M.old = nil, nil
    if not job then say("New stage: the free camera is gone") end
  end
  if not job then return end
  job.frames = job.frames + 1
  if job.step == "create" then
    local r = vw.call_result(job.ticket)
    if r == nil then
      if job.frames > 300 then say("The game did not run the call"); job = nil end
      return
    end
    vw.log(string.format("freecam: made 0x%X type 0x%X", r or 0, r and r ~= 0 and U.type_of(r) or 0))
    if not r or r == 0 or U.type_of(r) ~= M.FREE_VIEW then
      say("The game did not make the free camera"); job = nil return
    end
    M.free = r
    M.place(r, M.old)
    job = { step = "switch", frames = 0 }
  elseif job.step == "switch" or job.step == "restore" then
    if M.stage ~= stage() then job = nil return end
    local to = job.step == "switch" and M.free or M.old
    if job.step == "switch" and M.active() ~= M.old then job = nil say("The game changed camera: try again") return end
    local t = switch_to(to, job.step == "switch")
    if not t then job = nil return end
    job = { step = job.step .. "ing", ticket = t, frames = 0 }
  else
    local r = vw.call_result(job.ticket)
    if r == nil then
      if job.frames > 300 then say("The game did not run the call"); job = nil end
      return
    end
    say(job.step == "switching" and "Free camera on" or "Game camera back")
    remember()
    job = nil
  end
end

function M.busy() return job ~= nil end

return M
