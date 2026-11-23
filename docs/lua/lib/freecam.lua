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
  M.steer_tick()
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

-- ---- Steering with the pad (vw.pad / vw.pad_block, from vwport.exe of 2026-11-24 on) ----
-- While on, the game gets a released pad (the player stands still) and the script moves the
-- camera; the camera's own update still turns target, pitch, yaw and distance into the eye.
M.pad_control = vw.get("freecam.pad", true)
M.hold = false                                -- "hold the camera still": the pad goes to the game
M.speed = vw.get("freecam.speed", 0.25)       -- metres per frame at full stick
M.turn = vw.get("freecam.turn", 2.5)          -- degrees per frame at full stick
local B = { L1 = 0x400, R1 = 0x800, UP = 0x10, DOWN = 0x40, OPTIONS = 0x8 }
local last_buttons = 0

local function stick(v)
  local x = ((v or 128) - 128) / 127
  if math.abs(x) < 0.15 then return 0 end
  return x
end

function M.can_steer() return vw.pad ~= nil and vw.pad_block ~= nil end

local function steer()
  local f = M.free
  local buttons, lx, ly, rx, ry, l2, r2 = vw.pad()
  if not buttons then return end
  vw.pad_block(250)
  local pressed = buttons & ~last_buttons
  last_buttons = buttons
  if pressed & B.OPTIONS ~= 0 then M.disable() return end
  local mul = (buttons & B.R1 ~= 0 and 4 or 1) * (buttons & B.L1 ~= 0 and 0.25 or 1)
  -- turn (the game's own directions: yaw and pitch go down for right / down on the stick)
  local yaw = (vw.read_f32(f + M.OFF.yaw) or 0) - stick(rx) * M.turn * math.min(mul, 2)
  local pitch = (vw.read_f32(f + M.OFF.pitch) or 0) - stick(ry) * M.turn * math.min(mul, 2)
  vw.write_f32(f + M.OFF.yaw, yaw)
  vw.write_f32(f + M.OFF.pitch, math.max(-89, math.min(89, pitch)))
  -- move along the view (+0x690: unit vector from the eye to the target, set by the game)
  local fx, fz = vw.read_f32(f + 0x690) or 0, vw.read_f32(f + 0x698) or 0
  local len = math.sqrt(fx * fx + fz * fz)
  if len > 0.001 then fx, fz = fx / len, fz / len end
  local fwd, side = -stick(ly), stick(lx)
  local up = ((r2 or 0) - (l2 or 0)) / 255
  local s = M.speed * mul
  local t = f + M.OFF.target
  local x, y, z = vw.read_f32(t), vw.read_f32(t + 4), vw.read_f32(t + 8)
  if not (x and y and z) then return end
  vw.write_f32(t, x + (fx * fwd - fz * side) * s)
  vw.write_f32(t + 4, y + up * s)
  vw.write_f32(t + 8, z + (fz * fwd + fx * side) * s)
  -- field of view on the d-pad
  local fov = vw.read_f32(f + M.OFF.fov) or 45
  if buttons & B.UP ~= 0 then fov = fov - 0.5 elseif buttons & B.DOWN ~= 0 then fov = fov + 0.5 end
  vw.write_f32(f + M.OFF.fov, math.max(5, math.min(100, fov)))
end

local steering = false
function M.steer_tick()
  if M.pad_control and M.can_steer() and M.on() and not job and not M.hold then
    if not steering then last_buttons = vw.pad() or 0; steering = true end
    steer()
  elseif steering then
    vw.pad_block(0)
    steering = false
  end
end

return M
