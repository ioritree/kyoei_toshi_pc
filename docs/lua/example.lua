-- F1 debug window example. Copy into the scripts/ folder next to vw.ini (development runs:
-- run_kyoei/scripts/); saving reloads it.
-- PS4 addresses (from the Ghidra index) go through vw.va(); see docs/LUA_DEBUG.md.

local frozen = vw.get("example.frozen", false)
local watch = vw.get("example.watch", 0)       -- a PS4 address to watch, typed in the panel
local freeze_value = vw.get("example.value", 0)

vw.panel("Example", function()
  ui.text(string.format("image 0x%X, %d bytes, frame %d", vw.image, vw.image_size, vw.frame()))
  -- The first bytes of the eboot's code: a read that always works.
  local b = vw.read_bytes(vw.va(0x1e7410), 8)
  if b then
    ui.text("0x1e7410:", (b:gsub(".", function(c) return string.format("%02X ", c:byte()) end)))
  end
  ui.separator()
  watch = ui.input_hex("Watch (PS4 address)", watch)
  vw.put("example.watch", watch)
  if watch ~= 0 then
    local v = vw.read_i32(vw.va(watch))
    ui.text("i32:", v == nil and "unreadable" or v)
    frozen = ui.checkbox("Freeze", frozen)
    ui.same_line()
    ui.width(120)
    freeze_value = ui.input_int("value", freeze_value)
    vw.put("example.frozen", frozen)
    vw.put("example.value", freeze_value)
  end
end)

vw.on_frame(function()
  if frozen and watch ~= 0 then
    vw.write_i32(vw.va(watch), freeze_value)
  end
end)

print("example.lua loaded")
