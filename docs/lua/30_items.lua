-- Items panel: give items that are not worn, for now consumables (category 9) and collection items
-- (10). Worn items are picked in the Equipment combos of the Player and Heroine panels.
local U = require "lib.units"

local CATS = { "9 Consumable", "10 Collection" }
local CAT_OF = { 9, 10 }
U.CATEGORY_NAMES[9], U.CATEGORY_NAMES[10] = "Consumable", "Collection"
local cat = vw.get("items.give_cat", 1)
local add_id = vw.get("items.add_id", 9005)
local add_n = vw.get("items.add_n", 1)
local filter, status = "", ""

local function give(rec, def, n)
  local max = vw.read_i32(def + 0x30) or 1
  local count = math.max(0, math.min(n, max))
  vw.write_i32(rec + 4, count)
  status = string.format("Item %d %s: count %d (max %d)", vw.read_u32(rec), U.ITEM_NAMES[vw.read_u32(rec)] or "", count, max)
end

vw.panel("Items", function()
  if not vw.read_ptr(vw.va(U.ITEMS)) then ui.text_disabled("No item data yet") return end

  ui.width(140); cat = ui.combo("Category", cat, CATS); vw.put("items.give_cat", cat)
  ui.same_line(); ui.width(200); filter = ui.input_text("Filter##items", filter)
  ui.tooltip("Part of the name or id, e.g. WATER, PHOTO")
  if status ~= "" then ui.text(status) end
  local c, f, n = CAT_OF[cat], filter:upper(), 0
  for rec, def in U.items() do
    if vw.read_i32(def + 8) == c then
      local id = vw.read_u32(rec)
      local name = U.ITEM_NAMES[id] or ""
      if f == "" or name:find(f, 1, true) or tostring(id):find(f, 1, true) then
        n = n + 1
        if n % 3 ~= 1 then ui.same_line() end
        local have = vw.read_i32(rec + 4) or 0
        if ui.button(string.format("%d %s x%d##g%d", id, name, have, id)) then give(rec, def, have + 1) end
      end
    end
  end
  if n == 0 then ui.text_disabled("Nothing matches") end
  ui.text_disabled("Press one to add 1 (up to the item's maximum).")

  ui.separator()
  if ui.header("Give item by id") then
    ui.width(150); add_id = ui.input_int("Item id", add_id); vw.put("items.add_id", add_id)
    ui.same_line(); ui.width(110); add_n = ui.input_int("Count", add_n); vw.put("items.add_n", add_n)
    ui.same_line()
    if ui.button("Set count") then
      local rec, def = U.item(add_id)
      if rec then give(rec, def, add_n) else status = "No item " .. add_id end
    end
    ui.tooltip("Any item. Same as the game's script function that gives items (0x60e970)")
  end
end)
