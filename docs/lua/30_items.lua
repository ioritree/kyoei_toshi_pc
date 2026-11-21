-- Items panel: give items and wear what you own, without the game's menu.
local U = require "lib.units"

local CATS = { "0", "1", "2", "3 costume", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15" }
local cat = vw.get("items.cat", 4)           -- combo index (1-based): category 3
local add_id = vw.get("items.add_id", 3014)
local add_n = vw.get("items.add_n", 1)
local undo, status = nil, ""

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
      if ui.button(label) and slot then
        local u, err = U.wear(id)
        if u then undo = u; status = "Wearing " .. id else status = err end
      end
    end
  end
  if n == 0 then ui.text_disabled("You own none") end
  if slot then ui.text_disabled("Press one to mark it worn (player; * = worn). The model only changes through the game's menu for now.") end
  if undo then
    if ui.button("Undo last wear") then undo(); undo = nil; status = "Undone" end
  end
  if status ~= "" then ui.text(status) end
end)
