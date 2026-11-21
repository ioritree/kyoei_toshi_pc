-- Heroine panel (the player's companion; CHAR_ID_HEROINE = 1 in the game's scripts).
local U = require "lib.units"
local OFF = U.OFF

local lock_hp = vw.get("heroine.lock_hp", false)
local lock_st = vw.get("heroine.lock_st", false)

vw.panel("Heroine", function()
  local h = U.heroine()
  if not h then
    ui.text_disabled("Not here (she is not in this scene)")
    return
  end
  local p = U.player()
  local d = p and U.distance(p, h)
  ui.text(string.format("unit 0x%X   type 0x%X   %s", h, U.type_of(h) or 0, d and string.format("%.1f m from you", d) or ""))
  ui.tooltip("Host address of her unit (use it in Cheat Engine as is)")

  ui.separator()
  lock_hp = U.stat_row("HP", h, OFF.hp, OFF.hp_max, lock_hp, "heroine_hp")
  vw.put("heroine.lock_hp", lock_hp)
  lock_st = U.stat_row("Stamina", h, OFF.st, OFF.st_max, lock_st, "heroine_st")
  vw.put("heroine.lock_st", lock_st)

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
  local ids = {}
  for s = 0, U.EQUIP_SLOT_COUNT - 1 do ids[#ids + 1] = string.format("%s: %s", U.SLOT_NAMES[s], tostring(U.equipped(s, U.CHAR_HEROINE) or "-")) end
  ui.text_disabled("Equipment  " .. table.concat(ids, "  "))
  U.damage_row(U.CHAR_HEROINE, "heroine")
end)

vw.on_frame(function()
  if not (lock_hp or lock_st) then return end
  local h = U.heroine()
  if not h then return end
  if lock_hp then U.fill(h, OFF.hp, OFF.hp_max) end
  if lock_st then U.fill(h, OFF.st, OFF.st_max) end
end)
