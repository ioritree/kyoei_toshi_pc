-- Kasiwagi panel (the other companion; CHAR_ID_KASIWAGI = 2 in the game's scripts). Same as the
-- Heroine panel.
local U = require "lib.units"
local OFF = U.OFF

local lock_hp = vw.get("kasiwagi.lock_hp", false)
local lock_st = vw.get("kasiwagi.lock_st", false)

vw.panel("Kasiwagi", function()
  local h = U.kasiwagi()
  if not h then
    ui.text_disabled("Not here (she is not in this scene)")
    return
  end
  local p = U.player()
  local d = p and U.distance(p, h)
  ui.text(string.format("unit 0x%X   type 0x%X   %s", h, U.type_of(h) or 0, d and string.format("%.1f m from you", d) or ""))
  ui.tooltip("Host address of her unit (use it in Cheat Engine as is)")

  ui.separator()
  lock_hp = U.stat_row("HP", h, OFF.hp, OFF.hp_max, lock_hp, "kasiwagi_hp")
  vw.put("kasiwagi.lock_hp", lock_hp)
  lock_st = U.stat_row("Stamina", h, OFF.st, OFF.st_max, lock_st, "kasiwagi_st")
  vw.put("kasiwagi.lock_st", lock_st)

  ui.separator()
  local x, y, z = U.pos(h)
  ui.text(string.format("Pos  %.2f  %.2f  %.2f", x or 0, y or 0, z or 0))
  if p then
    if ui.button("Bring her to me") then
      local px, py, pz = U.pos(p)
      U.set_pos(h, px, py, pz)
    end
    ui.same_line()
    if ui.button("Go to her") then
      U.set_pos(p, x, y, z)
    end
  end

  ui.separator()
  if ui.header("Equipment##kasiwagi") then
    U.equipment_combos(U.CHAR_KASIWAGI, "kasiwagi")
    U.outfit_lock_row(U.CHAR_KASIWAGI, "kasiwagi")
    U.damage_row(U.CHAR_KASIWAGI, "kasiwagi")
  end
end)

vw.on_frame(function()
  U.equip_tick()
  U.outfit_tick(U.CHAR_KASIWAGI, U.kasiwagi())
  if not (lock_hp or lock_st) then return end
  local h = U.kasiwagi()
  if not h then return end
  if lock_hp then U.fill(h, OFF.hp, OFF.hp_max) end
  if lock_st then U.fill(h, OFF.st, OFF.st_max) end
end)
