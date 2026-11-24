# Lua debug scripts (F1)

**F1** opens the Lua debug window (F1 again closes it; Insert is still the settings menu). The
game stays playable while it is open: the pad and the keyboard still go to the game (the keyboard
not while a text field of the window is being typed in); the mouse works the window.

Scripts are the `.lua` files in `scripts/` next to `vw.ini` (the `VW_SCRIPTS` variable names
another folder). They load at start; saving any of them reloads them all (or press **Reload**),
without restarting the game. An error is shown in the window and the log (and `last_run.log`,
lines starting `Lua:`); it never stops the game. A script that runs too long (an endless loop) is
stopped. Code patched with `vw.patch` goes back to the original bytes before each reload.

Scripts share one Lua 5.4 state with the standard libraries; `require "name"` loads
`scripts/name.lua`. Everything runs on the present thread, once per presented frame.

## Addresses

Addresses from the Ghidra index (`symbols.tsv`, `functions.tsv`, …) are **PS4 addresses**: use
`vw.va(x)` for where that is in this process. Pointers read out of game memory are already
real addresses (the port applied the relocations): use them as they are, without `vw.va`.

## vw

| | |
|---|---|
| `vw.va(ps4_addr)` → address | image base + PS4 address |
| `vw.rva(addr)` → PS4 address or nil | the reverse, nil outside the game image |
| `vw.image`, `vw.image_size`, `vw.scripts_dir` | |
| `vw.read_<t>(addr)` → value or nil | t = u8 i8 u16 i16 u32 i32 u64 i64 ptr f32 f64; nil when the address is not readable |
| `vw.write_<t>(addr, v)` → bool | writes code and read-only pages too. Writes bypass the GPU's page tracking: memory the GPU has cached (textures, vertex buffers) may not see the change |
| `vw.read_bytes(addr, n)`, `vw.write_bytes(addr, bytes)` | bytes: string or table of numbers |
| `vw.read_string(addr [, max=256])` | up to the first NUL |
| `vw.readable(addr [, n=1])` → bool | |
| `vw.hex("90 90")` → bytes | |
| `vw.patch(addr, bytes)` → bool | undone on reload. Mind what is already there: the code cave 0x1249f6c-0x124c000 is partly used by the port's own patches (0x1249f70-0x1249fd9, 0x124a000-0x124a0c1); overwriting those crashes the game |
| `vw.panel(name, fn)` (top level only) | fn draws a section of the F1 window (ui.*), each frame while it is open |
| `vw.on_frame(fn)` (top level only) | fn runs every frame, window open or not (keep values, watch memory); no ui.* |
| `vw.get(key [, default])`, `vw.put(key, v)` | nil/boolean/number/string kept across reloads |
| `vw.log(...)`, `print(...)` | to the window's log and last_run.log |
| `vw.time()`, `vw.frame()` | seconds since start, frame counter |
| `vw.call(addr, ...)` → ticket or nil | queues a call of a game function (an address in the game image) with up to 6 integer arguments. It runs on the game's main thread during a later frame (the pad read drains one call per read), never in the script; nil when the 8-entry queue is full |
| `vw.pad()` → buttons, lx, ly, rx, ry, l2, r2 | the host pad (or keyboard fallback) as last sampled for the game: PS4 button bits (`0x400` L1, `0x800` R1, `0x8` Options, `0x10` d-pad up …), sticks 0-255 with 128 centred, triggers 0-255 |
| `vw.pad_block(ms)` | the game gets a released pad for the next ms (0: now ends it). Renew it every frame while a script steers something with `vw.pad()`; it lapses on its own if the script stops, and a reload ends it |
| `vw.key_pressed("F9")` → bool | true once per press of a function key F1-F12 since the last call (the game still gets the key) |
| `vw.scratch()` → address | a 4 KiB buffer of host memory that game code may write, e.g. the out parameter of a function called with `vw.call`. One buffer for every script and the whole run |
| `vw.call_result(ticket)` | nil until the call has run, then its return value and the thread name (once); false for an unknown ticket. Poll it from `vw.on_frame` |

A callback that fails is not called again until the next reload (a panel shows **Retry**).
`vw.panel` and `vw.on_frame` work only while the script file itself runs, not from inside a
callback: register once and keep a flag (`if enabled then … end`) instead. `ui.*` work only inside
a `vw.panel` function; elsewhere they raise an error.

## ui (inside vw.panel)

`ui.text(...)`, `ui.text_disabled(...)`, `ui.text_color(0xRRGGBB, ...)`,
`ui.button(label)` → pressed, `ui.checkbox(label, v)` → v, `ui.slider_int(label, v, lo, hi)`,
`ui.slider_float(label, v, lo, hi [, fmt])`, `ui.input_int(label, v)`, `ui.input_float(label, v [, fmt])`,
`ui.input_hex(label, v)`, `ui.input_text(label, s)`, `ui.combo(label, index, {items})` → index (1-based),
`ui.same_line()`, `ui.separator()`, `ui.spacing()`, `ui.width(px)` (next widget),
`ui.tooltip(text)` (last widget), `ui.header(label)` → open, `ui.tree(label, fn)`, `ui.id(id, fn)`.

Widgets return the new value: `on = ui.checkbox("God mode", on)`. Use `ui.id` when the same
label repeats in a loop.

## Example

`docs/lua/example.lua`: copy it into the scripts folder to start (in a development run from this
tree, `run_kyoei/scripts/`).
