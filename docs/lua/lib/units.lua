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

-- Damage levels kept in the owned-item record, 4 parts each (setPlayerItemDamageLevel 0x67f1b0,
-- setHeroineItemDamageLevel 0x67f340 write these). Writing 0 to all four cleans the worn costume at once.
M.DAMAGE_PLAYER = { 0x08, 0x0c, 0x10, 0x14 }
M.DAMAGE_HEROINE = { 0x1c, 0x20, 0x24, 0x28 }
-- Seen in game on the player's costume (2026-11-22): collar, top, then two lower-body parts.
M.DAMAGE_PARTS = { "Collar", "Top", "Lower 1", "Lower 2" }

-- Owned-item record in the slot, or nil.
function M.equipped_record(slot)
  local rec = vw.read_ptr(vw.va(M.EQUIP_SLOTS) + slot * 8)
  if not rec or rec == 0 then return nil end
  return rec
end

-- Item id in the slot, or nil.
function M.equipped(slot)
  local rec = vw.read_ptr(vw.va(M.EQUIP_SLOTS) + slot * 8)
  if not rec or rec == 0 then return nil end
  return vw.read_u32(rec)
end

return M
