-- Shared lookups for the F1 scripts: require "lib.units".
-- Same searches as the game's own code; offsets in Obsidian 遊戲修改/巨影都市/memory_map.md.
-- Note: saving this file does not reload the scripts by itself (only scripts/*.lua are watched):
-- press Reload, or save a script that requires it.

local M = {}

M.UNIT_MANAGER = 0x1336200
M.OFF = {
  pos = 0x80, rot = 0x90,           -- float x,y,z / quaternion x,y,z,w
  kind = 0x1c, gone = 0xa28,
  hp_max = 0x774, hp = 0x778,       -- float; vtable+0x530 / +0x548
  st = 0x1f2c, st_max = 0x1f30,     -- float; vtable+0x580 reads st
}
-- Character type objects (what vtable+0x10 returns). The player's, and the five the game's
-- heroine getter (0x61aaf0) accepts; the heroine seen in game was 0x14d71c0.
M.PLAYER_TYPE = 0x14d7378
M.HEROINE_TYPES = { [0x14d68e0] = true, [0x14d6af0] = true, [0x14d6c50] = true, [0x14d6db0] = true, [0x14d71c0] = true }

local function list_head(i)
  local mgr = vw.read_ptr(vw.va(M.UNIT_MANAGER))
  if not mgr or mgr == 0 then return nil end
  local list = vw.read_ptr(mgr + 0x30 + i * 8)
  if not list or list == 0 then return nil end
  return vw.read_ptr(list + 8)
end

-- for unit in M.units(i) do ... end
function M.units(i)
  local node = list_head(i)
  local n = 0
  return function()
    while node and node ~= 0 and n < 4096 do
      local unit = vw.read_ptr(node + 8)
      node = vw.read_ptr(node + 0x20)
      n = n + 1
      if unit and unit ~= 0 then return unit end
      return nil
    end
  end
end

-- vtable+0x10 is "lea rax,[type]; ret" (optionally after push rbp; mov rbp,rsp): read the type
-- out of the code instead of calling it. PS4 address of the type object, or nil.
local type_cache = {}
function M.type_of(unit)
  local vt = vw.read_ptr(unit)
  if not vt then return nil end
  local cached = type_cache[vt]
  if cached ~= nil then return cached or nil end
  local fn = vw.read_ptr(vt + 0x10)
  local b = fn and vw.read_bytes(fn, 16)
  local t = false
  if b then
    local i = b:byte(1) == 0x55 and 5 or 1
    if b:byte(i) == 0x48 and b:byte(i + 1) == 0x8d and b:byte(i + 2) == 0x05 then
      t = vw.rva(fn + (i - 1) + 7 + string.unpack("<i4", b, i + 3)) or false
    end
  end
  type_cache[vt] = t
  return t or nil
end

local function alive(unit, kind_ok)
  return vw.read_u8(unit + M.OFF.gone) == 0 and kind_ok(vw.read_u32(unit + M.OFF.kind) or -1)
end

-- The game's search (getHp at 0x60df60): list 1, first live unit of kind 0 or 1.
function M.player()
  for unit in M.units(1) do
    if alive(unit, function(k) return (k | 1) == 1 end) then return unit end
  end
end

-- The heroine (getter 0x61aaf0): a live kind-1 unit of one of her types. Seen in list 2; the
-- list the game picks is computed (0x6f3e40), so the last hit is remembered and the rest searched.
local heroine_list = 2
function M.heroine()
  local function scan(i)
    for unit in M.units(i) do
      if M.HEROINE_TYPES[M.type_of(unit) or 0] and alive(unit, function(k) return k == 1 end) then return unit end
    end
  end
  local u = scan(heroine_list)
  if u then return u end
  for i = 0, 15 do
    if i ~= heroine_list then
      u = scan(i)
      if u then heroine_list = i; return u end
    end
  end
end

function M.pos(unit)
  return vw.read_f32(unit + M.OFF.pos), vw.read_f32(unit + M.OFF.pos + 4), vw.read_f32(unit + M.OFF.pos + 8)
end

function M.set_pos(unit, x, y, z)
  vw.write_f32(unit + M.OFF.pos, x); vw.write_f32(unit + M.OFF.pos + 4, y); vw.write_f32(unit + M.OFF.pos + 8, z)
end

function M.distance(a, b)
  local ax, ay, az = M.pos(a)
  local bx, by, bz = M.pos(b)
  if not (ax and bx) then return nil end
  return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2 + (az - bz) ^ 2)
end

-- "HP  102.0 / 102.0  [ ] Lock" on one line; returns the new lock state.
function M.stat_row(label, unit, off, off_max, lock, id)
  local v, m = vw.read_f32(unit + off), vw.read_f32(unit + off_max)
  ui.text(string.format("%-8s %6.1f / %6.1f", label, v or 0, m or 0))
  ui.same_line()
  lock = ui.checkbox("Lock##" .. id, lock)
  ui.tooltip("Keep " .. label .. " at max")
  return lock
end

function M.fill(unit, off, off_max)
  local m = vw.read_f32(unit + off_max)
  if m and m > 0 then vw.write_f32(unit + off, m) end
end

-- Equipment: not in the unit. VA 0x13bdac0 + slot*8 points at an owned-item record
-- (array at *(0x13bdab8), 0x58 bytes each: +0 item id, +4 count, +0x18 equipped).
-- The first digit(s) of an id above 1000 are its category (3xxx = costume, slot 3).
M.EQUIP_SLOTS = 0x13bdac0
M.EQUIP_SLOT_COUNT = 11

-- Characters share the slot array, 11 slots each: player 0-10, heroine 11-21, Kasiwagi 22-32
-- (CHAR_ID_PLAYER/HEROINE/KASIWAGI = 0/1/2).
M.CHAR_PLAYER, M.CHAR_HEROINE, M.CHAR_KASIWAGI = 0, 1, 2

-- Battle damage: kept in the owned-item record of the worn costume, 4 ints per character at
-- +0x08 + 0x14*char (setPlayerItemDamageLevel 0x67f1b0, setHeroineItemDamageLevel 0x67f340).
-- The game checks each pair as a*4 + b <= 7 (0x8d5580: "アイテムのダメージ状態が不正です" every frame
-- otherwise), so the first of a pair is 0-1 and the second 0-3. Seen on the player: collar, top,
-- then two lower-body parts.
M.DAMAGE_PARTS = { "Collar", "Top", "Lower 1", "Lower 2" }
M.DAMAGE_MAX = { 1, 3, 1, 3 }
function M.damage_offset(char, part) return 0x08 + 0x14 * char + 4 * (part - 1) end
M.COSTUME_SLOT = 3

-- Owned-item record in the slot (of character char, default the player), or nil.
function M.equipped_record(slot, char)
  local rec = vw.read_ptr(vw.va(M.EQUIP_SLOTS) + (slot + 11 * (char or 0)) * 8)
  if not rec or rec == 0 then return nil end
  return rec
end

-- Item id in the slot, or nil.
function M.equipped(slot, char)
  local rec = M.equipped_record(slot, char)
  return rec and vw.read_u32(rec)
end

-- "Costume damage  Collar [ ] Top [ ] Lower 1 [ ] Lower 2 [ ]  [Clean]" for a character.
function M.damage_row(char, id)
  local rec = M.equipped_record(M.COSTUME_SLOT, char)
  if not rec then return end
  ui.text(string.format("Costume %d damage", vw.read_u32(rec) or 0))
  for i = 1, 4 do
    local off = M.damage_offset(char, i)
    local v = vw.read_i32(rec + off) or 0
    ui.same_line()
    ui.width(50)
    local nv = ui.slider_int(M.DAMAGE_PARTS[i] .. "##" .. id .. i, math.min(math.max(v, 0), M.DAMAGE_MAX[i]), 0, M.DAMAGE_MAX[i])
    if nv ~= v then vw.write_i32(rec + off, nv) end
  end
  ui.same_line()
  if ui.button("Clean##" .. id) then
    for i = 1, 4 do vw.write_i32(rec + M.damage_offset(char, i), 0) end
  end
  ui.tooltip("Battle damage of the worn costume (0 = none). Kept with the item, so it stays after saving.")
end

-- Owned items: one record per item in the game (1314), same index as the item database
-- (definitions at *(0x13b33d8), 0x1458 each: +0 id, +8 category, +0x30 max count).
M.ITEMS = 0x13bdab8
M.ITEM_DEFS = 0x13b33d8
M.ITEM_COUNT = 1314

-- Owned-item record and definition of an item id, or nil.
function M.item(id)
  local inv, defs = vw.read_ptr(vw.va(M.ITEMS)), vw.read_ptr(vw.va(M.ITEM_DEFS))
  if not inv or inv == 0 then return nil end
  for i = 0, M.ITEM_COUNT - 1 do
    if vw.read_u32(inv + i * 0x58) == id then return inv + i * 0x58, defs + i * 0x1458 end
  end
end

-- for rec, def in M.items() do ... end
function M.items()
  local inv, defs = vw.read_ptr(vw.va(M.ITEMS)), vw.read_ptr(vw.va(M.ITEM_DEFS))
  local i = -1
  return function()
    i = i + 1
    if inv and inv ~= 0 and i < M.ITEM_COUNT then return inv + i * 0x58, defs + i * 0x1458 end
  end
end

-- Slot of an item category for the player (int table 0x10d5a70); nil for the categories the
-- equip function skips (9, 10, 13, 14, 15).
function M.category_slot(cat)
  if cat < 0 or cat > 15 or ((0xe600 >> cat) & 1) == 1 then return nil end
  return vw.read_i32(vw.va(0x10d5a70) + cat * 4)
end

-- What the game's equip function (0x60fc00) does for the player: point the slot at the item and
-- set the equipped flag (+0x18) on it and clear it on the other items of that slot. Returns an
-- undo function, or nil and why not.
function M.wear(id)
  local rec, def = M.item(id)
  if not rec then return nil, "no such item" end
  local cat = vw.read_i32(def + 8)
  local slot = M.category_slot(cat)
  if not slot then return nil, "category " .. tostring(cat) .. " is not worn" end
  local slot_addr = vw.va(M.EQUIP_SLOTS) + slot * 8
  local undo = { slot_addr = slot_addr, ptr = vw.read_ptr(slot_addr), flags = {} }
  vw.write_u64(slot_addr, rec)
  for r, d in M.items() do
    local rid = vw.read_u32(r)
    local same = rid == id or M.category_slot(vw.read_i32(d + 8) or -1) == slot
    if same then
      undo.flags[r] = vw.read_u32(r + 0x18)
      vw.write_u32(r + 0x18, rid == id and 1 or 0)
    end
  end
  return function()
    vw.write_u64(undo.slot_addr, undo.ptr)
    for r, v in pairs(undo.flags) do vw.write_u32(r + 0x18, v) end
  end
end

return M
