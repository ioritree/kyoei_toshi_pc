-- Player panel (first in the F1 window: files load in name order).
local U = require "lib.units"
local OFF = U.OFF

local lock_hp = vw.get("player.lock_hp", false)
local lock_st = vw.get("player.lock_st", false)
local saved = { vw.get("player.sx"), vw.get("player.sy"), vw.get("player.sz") }

vw.panel("Player", function()
  local p = U.player()
  if not p then
    ui.text_disabled("No player unit (loading, menu or cutscene?)")
    return
  end
  ui.text(string.format("unit 0x%X", p))
  ui.tooltip("Host address of the player unit (use it in Cheat Engine as is)")

  ui.separator()
  lock_hp = U.stat_row("HP", p, OFF.hp, OFF.hp_max, lock_hp, "player_hp")
  vw.put("player.lock_hp", lock_hp)
  lock_st = U.stat_row("Stamina", p, OFF.st, OFF.st_max, lock_st, "player_st")
  vw.put("player.lock_st", lock_st)

  ui.separator()
  local x, y, z = U.pos(p)
  ui.text(string.format("Pos  %.2f  %.2f  %.2f", x or 0, y or 0, z or 0))
  local r = OFF.rot
  ui.text(string.format("Rot  %.3f  %.3f  %.3f  %.3f", vw.read_f32(p + r) or 0, vw.read_f32(p + r + 4) or 0,
    vw.read_f32(p + r + 8) or 0, vw.read_f32(p + r + 12) or 0))
  if ui.button("Save position") then
    saved = { x, y, z }
    vw.put("player.sx", x); vw.put("player.sy", y); vw.put("player.sz", z)
  end
  if saved[1] then
    ui.same_line()
    if ui.button(string.format("Teleport to %.1f %.1f %.1f", saved[1], saved[2], saved[3])) then
      U.set_pos(p, saved[1], saved[2], saved[3])
    end
  end

  if ui.header("Equipment") then
    local ids = {}
    for s = 0, U.EQUIP_SLOT_COUNT - 1 do ids[#ids + 1] = string.format("%d: %s", s, tostring(U.equipped(s) or "-")) end
    ui.text(table.concat(ids, "   ", 1, 6))
    ui.text(table.concat(ids, "   ", 7))
    ui.text_disabled("Costume = slot 3. Change it in the game's menu (writing it here would not rebuild the model).")
    local rec = U.equipped_record(3)
    if rec then
      ui.text("Costume damage")
      for i, off in ipairs(U.DAMAGE_PLAYER) do
        ui.same_line()
        ui.width(60)
        local v = vw.read_i32(rec + off) or 0
        local nv = ui.slider_int(U.DAMAGE_PARTS[i] .. "##dmg" .. i, v, 0, 3)
        if nv ~= v then vw.write_i32(rec + off, nv) end
      end
      ui.same_line()
      if ui.button("Clean") then
        for _, off in ipairs(U.DAMAGE_PLAYER) do vw.write_i32(rec + off, 0) end
      end
      ui.tooltip("Battle damage of the worn costume: collar, top, lower body 1 and 2 (0 = none). Kept with the item, so it stays after saving.")
    end
  end
end)

vw.on_frame(function()
  if not (lock_hp or lock_st) then return end
  local p = U.player()
  if not p then return end
  if lock_hp then U.fill(p, OFF.hp, OFF.hp_max) end
  if lock_st then U.fill(p, OFF.st, OFF.st_max) end
end)
