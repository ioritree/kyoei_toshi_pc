// SPDX-License-Identifier: GPL-2.0-or-later
// vw: Lua debug scripts (F1 window). Scripts are <dir of vw.ini>/scripts/*.lua (VW_SCRIPTS
// overrides the folder); saving a file reloads them all, without restarting the game. The Lua
// state lives on the present thread only: Tick and Draw are called from VwOverlay::Render.
// API: docs/LUA_DEBUG.md.

#pragma once

namespace VwLua {

/// Present thread, every presented frame (also while the window is closed): loads or reloads
/// the scripts when needed, then runs their vw.on_frame callbacks.
void Tick();

/// Present thread, inside an ImGui frame (imgui_mutex held): the debug window. False when the
/// user closed it.
bool Draw();

/// Event thread: function key Fn (1-12) went down; vw.key_pressed reads it.
void KeyDown(int n);

} // namespace VwLua
