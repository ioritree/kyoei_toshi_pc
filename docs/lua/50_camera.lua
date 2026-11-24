-- Camera panel: shows the camera the game uses; switches to the game's own free camera
-- (GxUnitCameraFreeView). How it works is in lib/freecam.lua.
local C = require "lib.freecam"
local U = require "lib.units"
local O = C.OFF

local function slider(label, cam, off, lo, hi)
  local v = vw.read_f32(cam + off)
  if not v then return end
  ui.width(160)
  local nv = ui.slider_float(label, v, lo, hi)
  if nv ~= v then vw.write_f32(cam + off, nv) end
end

vw.panel("Camera", function()
  local root, ctl, cam = C.chain()
  ui.text_disabled(string.format("root 0x%X  ctl 0x%X  cam 0x%X", root or 0, ctl or 0, cam or 0))
  local cur = C.active()
  if not cur then ui.text_disabled("No camera yet") return end
  local ty = U.type_of(cur) or 0
  ui.text(string.format("In use 0x%X  %s", cur, C.CAMERA_TYPES[ty] or string.format("type 0x%X%s", ty, C.is_camera(ty) and " (a camera)" or " (not a camera?)")))
  ui.text(string.format("Eye  %.2f %.2f %.2f", vw.read_f32(cur + 0x80) or 0, vw.read_f32(cur + 0x84) or 0, vw.read_f32(cur + 0x88) or 0))
  ui.text(string.format("Look %.2f %.2f %.2f", vw.read_f32(cur + 0x260) or 0, vw.read_f32(cur + 0x264) or 0, vw.read_f32(cur + 0x268) or 0))
  if C.status ~= "" then ui.text(C.status) end
  ui.separator()
  if C.can_steer() then
    C.pad_control = ui.checkbox("Pad steers the free camera", C.pad_control); vw.put("freecam.pad", C.pad_control)
    ui.tooltip("Left stick: move  Right stick: look  L2/R2: down/up  R1: fast  L1: slow  D-pad up/down: zoom  Options: back. The player stands still meanwhile.")
    ui.width(160); C.speed = ui.slider_float("Move speed##pad", C.speed, 0.02, 2); vw.put("freecam.speed", C.speed)
    ui.width(160); C.turn = ui.slider_float("Turn speed##pad", C.turn, 0.5, 8); vw.put("freecam.turn", C.turn)
  else
    ui.text_disabled("The pad moves the camera and the player at once (restart with the new vwport.exe to steer it alone).")
  end
  if C.on() then
    if ui.button("Back to the game camera") then C.disable() end
    local f = C.free
    ui.same_line(); if ui.button("To the player") then C.to_player(f) end
    ui.text(string.format("Target %.1f %.1f %.1f  pitch %.0f  yaw %.0f", vw.read_f32(f + O.target) or 0,
      vw.read_f32(f + O.target + 4) or 0, vw.read_f32(f + O.target + 8) or 0, vw.read_f32(f + O.pitch) or 0, vw.read_f32(f + O.yaw) or 0))
    local nf = ui.checkbox("Hold the camera still", C.hold)
    ui.tooltip("The pad goes back to the game (e.g. to walk the player into view)")
    if nf ~= C.hold then C.hold = nf; vw.write_i32(f + O.frozen, nf and 1 or 0) end
    slider("Distance", f, O.distance, 1, 50)
    slider("Field of view", f, O.fov, 5, 100)
    if not (C.pad_control and C.can_steer()) then
      slider("Move speed", f, O.move, 0.1, 10)
      slider("Up/down speed", f, O.move_y, 0.05, 5)
      slider("Turn speed", f, O.turn_x, 0.5, 10)
      ui.same_line(); if ui.button("Same##turn") then vw.write_f32(f + O.turn_y, vw.read_f32(f + O.turn_x) or 4) end
      ui.tooltip("Use the same speed for up/down turning")
    end
  elseif ui.button("Free camera") then
    C.enable()
  end
  ui.tooltip("F9 also turns the free camera on and off")
end)

-- F9 turns the free camera on and off (vw.key_pressed: vwport.exe of 2026-11-24 on).
vw.on_frame(function()
  if vw.key_pressed and vw.key_pressed("F9") then
    if C.on() then C.disable() else C.enable() end
  end
  C.tick()
end)
