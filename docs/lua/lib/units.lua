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
local last_list = {}
local function find_companion(types)
  local function scan(i)
    for unit in M.units(i) do
      if types[M.type_of(unit) or 0] and alive(unit, function(k) return k == 1 end) then return unit end
    end
  end
  local first = last_list[types] or 2
  local u = scan(first)
  if u then return u end
  for i = 0, 15 do
    if i ~= first then
      u = scan(i)
      if u then last_list[types] = i; return u end
    end
  end
end
function M.heroine() return find_companion(M.HEROINE_TYPES) end

-- Kasiwagi (getter 0x61ad50): same search with her three types.
M.KASIWAGI_TYPES = { [0x14d6990] = true, [0x14d6e60] = true, [0x14d7270] = true }
function M.kasiwagi() return find_companion(M.KASIWAGI_TYPES) end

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
-- What each slot is, seen in game (2026-11-22). Slots 9 and 10 take item categories 11 and 12.
-- Shoes come with the costume and cannot be changed alone; faces from 12008 (NPC faces) do not
-- change.
M.SLOT_NAMES = { [0] = "Hat", "Glasses", "Face acc.", "Costume", "Gloves", "Hand item", "Earrings", "Bracelet", "Shoes", "Hair", "Face" }
M.CATEGORY_NAMES = { [0] = "Hat", "Glasses", "Face acc.", "Costume", "Gloves", "Hand item", "Earrings", "Bracelet", "Shoes", [11] = "Hair", [12] = "Face" }

-- Characters share the slot array, 11 slots each: player 0-10, heroine 11-21, Kasiwagi 22-32
-- (CHAR_ID_PLAYER/HEROINE/KASIWAGI = 0/1/2).
M.CHAR_PLAYER, M.CHAR_HEROINE, M.CHAR_KASIWAGI = 0, 1, 2

-- Battle damage: kept in the owned-item record of the worn costume, 4 ints per character at
-- +0x08 + 0x14*char (setPlayerItemDamageLevel 0x67f1b0, setHeroineItemDamageLevel 0x67f340, setKasiwagiItemDamageLevel 0x67f4d0 at +0x30).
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


-- ---- Changing clothes (verified 2026-11-22) ----
-- As the game's scripts do it (script_cmn): startEquipItem = 0x5ce270(code, item id), which makes a
-- UnitEquipExec unit kept at 0x13bda10; wait until its int at +0x70 is negative; endEquipItem =
-- its vtable+0xa8, then clear the pointer. The game updates the equipment slots itself; writing
-- them first makes the change a no-op. Codes: player *(0x13bda18), heroine 2, Kasiwagi 3.
-- A change that never finishes asks for a model file the game does not have ("not found" in the
-- log; faces from 12008, 6010): it is given up after 10 s, else it would block every later one.
local EXEC, PLAYER_CODE, START = 0x13bda10, 0x13bda18, 0x5ce270
local job, last_tick = nil, -1
M.equip_status = ""

-- Player sex: *(0x13bda18), 0 male, 1 female (isMale 0x60c740). It is also the player's code for
-- startEquipItem. Each sex keeps an outfit in slots 33-43 (male) and 44-54 (female).
M.SEX = 0x13bda18
function M.sex() return vw.read_i32(vw.va(M.SEX)) end
function M.sex_outfit(sex, slot) return M.equipped(slot, 3 + sex) end

function M.char_code(char)
  if char == M.CHAR_HEROINE then return 2 elseif char == M.CHAR_KASIWAGI then return 3 end
  return vw.read_i32(vw.va(PLAYER_CODE)) or 1
end

function M.equip_busy() return job ~= nil end
function M.equip_pending() return job == nil and (vw.read_ptr(vw.va(EXEC)) or 0) ~= 0 end

local function end_exec(after)
  local exec = vw.read_ptr(vw.va(EXEC)) or 0
  local fn = exec ~= 0 and vw.read_ptr(vw.read_ptr(exec) + 0xa8)
  if not fn then return false end
  job = { stage = "end", ticket = vw.call(fn, exec), frames = 0, after = after }
  return true
end
function M.cancel_equip() return end_exec("Cancelled the pending change") end

-- Puts item id on character char (default the player); gives one first if not owned.
function M.equip(id, char)
  if job then M.equip_status = "Busy" return false end
  if (vw.read_ptr(vw.va(EXEC)) or 0) ~= 0 then M.equip_status = "A change is still pending" return false end
  local rec = M.item(id)
  if not rec then M.equip_status = "No item " .. id return false end
  if (vw.read_i32(rec + 4) or 0) <= 0 then vw.write_i32(rec + 4, 1) end
  local ticket = vw.call(vw.va(START), M.char_code(char), id)
  if not ticket then M.equip_status = "Call queue full" return false end
  job = { stage = "start", ticket = ticket, id = id, frames = 0 }
  M.equip_status = "Changing to " .. id .. "..."
  return true
end

-- Several changes one after another: M.equip_list({id, ...}, char).
local queue = {}
function M.equip_list(ids, char)
  for _, id in ipairs(ids) do queue[#queue + 1] = { id = id, char = char } end
end

-- Call from vw.on_frame (several scripts may; it runs once a frame).
function M.equip_tick()
  local f = vw.frame()
  if f == last_tick then return end
  if not job and #queue > 0 and (vw.read_ptr(vw.va(EXEC)) or 0) == 0 then
    local q = table.remove(queue, 1)
    M.equip(q.id, q.char)
  end
  if not job then return end
  last_tick = f
  job.frames = job.frames + 1
  if job.stage == "start" or job.stage == "end" then
    local r = vw.call_result(job.ticket)
    if r == nil then
      if job.frames > 300 then M.equip_status = "The game did not run the call"; job = nil end
      return
    end
    if r == false then M.equip_status = "Call lost"; job = nil return end
    if job.stage == "start" then
      job.stage, job.frames = "wait", 0
    else
      vw.write_u64(vw.va(EXEC), 0)
      M.equip_status = job.after or ("Wearing " .. job.id)
      job = nil
    end
  else
    local exec = vw.read_ptr(vw.va(EXEC)) or 0
    if exec == 0 then M.equip_status = "The game did not start a change (" .. job.id .. ")"; job = nil return end
    if (vw.read_i32(exec + 0x70) or 0) < 0 then
      local id = job.id
      if not end_exec("Wearing " .. id) then job = nil end
    elseif job.frames > 600 then
      local id = job.id
      if not end_exec("Gave up on " .. id .. ": its model is probably missing (\"not found\" in the log)") then job = nil end
    end
  end
end

-- ---- Keeping an outfit ----
-- A stage change (and some story events) puts the game's own clothes back on. With the lock on,
-- the outfit remembered here goes back on once she has been in the new stage for 2 s, then again
-- whenever something changes it (at most twice per slot and stage, so a change that cannot work
-- is not retried forever). Kept across reloads and restarts with vw.put ("outfit.<char>.*").
local STAGE_MGR = 0x1386ad0
local function stage_now()
  local m = vw.read_ptr(vw.va(STAGE_MGR))
  return m and m ~= 0 and vw.read_ptr(m + 0x28) or 0
end
-- Costume first: it brings the shoes (slot 8, never changed alone).
local OUTFIT_ORDER = { 3, 0, 1, 2, 4, 5, 6, 7, 9, 10 }
local outfits = {}
local function outfit(char)
  local o = outfits[char]
  if o then return o end
  o = { on = vw.get("outfit." .. char .. ".on", false), ids = {}, stage = 0, seen = 0, tries = {} }
  for slot, id in vw.get("outfit." .. char .. ".ids", ""):gmatch("(%d+)=(%d+)") do o.ids[tonumber(slot)] = tonumber(id) end
  outfits[char] = o
  return o
end
local function save_outfit(char, o)
  local parts = {}
  for slot, id in pairs(o.ids) do parts[#parts + 1] = slot .. "=" .. id end
  vw.put("outfit." .. char .. ".ids", table.concat(parts, ","))
  vw.put("outfit." .. char .. ".on", o.on)
end
function M.remember_outfit(char)
  local o = outfit(char)
  o.ids = {}
  for _, s in ipairs(OUTFIT_ORDER) do o.ids[s] = M.equipped(s, char) end
  save_outfit(char, o)
end
-- A pick in the panel while the lock is on becomes part of the kept outfit.
function M.outfit_picked(char, slot, id)
  local o = outfit(char)
  if o.on then o.ids[slot] = id; save_outfit(char, o) end
end

-- Call from vw.on_frame with the character's unit (nil when not in the scene).
function M.outfit_tick(char, unit)
  local o = outfit(char)
  if not o.on then return end
  local st = stage_now()
  if st ~= o.stage then o.stage, o.seen, o.tries = st, 0, {} end
  if not unit then o.seen = 0 return end
  o.seen = o.seen + 1
  if o.seen < 120 or o.seen % 30 ~= 0 then return end
  if job or #queue > 0 or (vw.read_ptr(vw.va(EXEC)) or 0) ~= 0 then return end
  local list = {}
  for _, s in ipairs(OUTFIT_ORDER) do
    local want = o.ids[s]
    if want and M.equipped(s, char) ~= want and (o.tries[s] or 0) < 2 then
      o.tries[s] = (o.tries[s] or 0) + 1
      list[#list + 1] = want
    end
  end
  if #list > 0 then
    vw.log(string.format("Outfit lock: putting back %d item(s) on character %d", #list, char))
    M.equip_list(list, char)
  end
end

-- "[x] Keep this outfit  [Remember current]" for a character.
function M.outfit_lock_row(char, id)
  local o = outfit(char)
  local on = ui.checkbox("Keep this outfit##" .. id, o.on)
  ui.tooltip("After a stage change or a story event puts other clothes on, the outfit remembered here goes back on (2 s after she appears).")
  if on ~= o.on then
    o.on = on
    if on then M.remember_outfit(char) else save_outfit(char, o) end
  end
  if o.on then
    ui.same_line()
    if ui.button("Remember current##" .. id) then M.remember_outfit(char) end
    ui.tooltip("Keep what she wears now (e.g. after changing clothes in the game's own menu)")
  end
end

-- Item ids of a category, and "id NAME" labels for a combo (names from lib/item_names.lua,
-- game data made by kyoei_re/tools/item_names.py; ids only without it).
local ok_names, NAMES = pcall(require, "lib.item_names")
M.ITEM_NAMES = ok_names and NAMES or {}
local category_cache = {}
function M.category_items(cat)
  local c = category_cache[cat]
  if c then return c.ids, c.labels end
  local ids, labels = {}, {}
  for rec, def in M.items() do
    if vw.read_i32(def + 8) == cat then
      local id = vw.read_u32(rec)
      ids[#ids + 1] = id
      labels[#labels + 1] = string.format("%d %s", id, M.ITEM_NAMES[id] or "")
    end
  end
  if #ids > 0 then category_cache[cat] = { ids = ids, labels = labels } end
  return ids, labels
end

-- Item category of each slot (slots 9 and 10 take categories 11 and 12).
M.SLOT_CATEGORY = { [0] = 0, 1, 2, 3, 4, 5, 6, 7, 8, 11, 12 }

-- One combo per slot for character char: picking an item puts it on.
function M.equipment_combos(char, id)
  for s = 0, M.EQUIP_SLOT_COUNT - 1 do
    local ids, labels = M.category_items(M.SLOT_CATEGORY[s])
    local worn = M.equipped(s, char)
    local cur = 0 -- shows nothing if the worn item is not in the list
    for i, v in ipairs(ids) do if v == worn then cur = i break end end
    ui.width(260)
    local pick = ui.combo(string.format("%s##eq%s%d", M.SLOT_NAMES[s], id, s), cur, labels)
    if pick ~= cur and ids[pick] and not job and M.equip(ids[pick], char) then M.outfit_picked(char, s, ids[pick]) end
  end
  if M.equip_pending() then
    if ui.button("Cancel stuck change##" .. id) then M.cancel_equip() end
  end
  if M.equip_status ~= "" then ui.text_disabled(M.equip_status) end
end

return M
