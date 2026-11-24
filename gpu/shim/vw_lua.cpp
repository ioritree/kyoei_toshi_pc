// SPDX-License-Identifier: GPL-2.0-or-later
#include "vw_lua.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <filesystem>
#include <map>
#include <string>
#include <variant>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#else
#include <fcntl.h>
#include <unistd.h>
#endif

// Lua is compiled as C++ (CMakeLists.txt): no extern "C", and lua_error throws.
#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"

#include "imgui.h"
#include "imgui_internal.h" // ErrorRecoveryStoreState / TryToRecoverState

extern "C" {
uintptr_t runtime_image_base(void); // src/probe.c
uint64_t runtime_image_size(void);
int runtime_guest_call_submit(uint64_t fn, const uint64_t args[6]); // src/runtime_thread.c
int runtime_guest_call_poll(int ticket, uint64_t* result, char* thread, size_t size);
void runtime_pad_peek(uint32_t* buttons, uint8_t axes[6]); // src/runtime_pad.c
void runtime_pad_block(int ms);
}

namespace VwLua {

namespace {

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

// ---- Memory: never faults. A bad address makes the call fail (nil / false). ----

bool ReadMemory(uintptr_t address, void* out, size_t size) {
#ifdef _WIN32
    SIZE_T done = 0;
    return ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<LPCVOID>(address), out, size, &done) &&
           done == size;
#else
    static const int fd = open("/proc/self/mem", O_RDWR | O_CLOEXEC);
    return fd >= 0 && pread(fd, out, size, off_t(address)) == ssize_t(size);
#endif
}

// Also writes read-only and code pages; the instruction cache is flushed for code.
bool WriteMemory(uintptr_t address, const void* data, size_t size) {
#ifdef _WIN32
    SIZE_T done = 0;
    const bool ok = WriteProcessMemory(GetCurrentProcess(), reinterpret_cast<LPVOID>(address), data, size, &done) &&
                    done == size;
    if (ok) {
        FlushInstructionCache(GetCurrentProcess(), reinterpret_cast<LPCVOID>(address), size);
    }
    return ok;
#else
    static const int fd = open("/proc/self/mem", O_RDWR | O_CLOEXEC);
    return fd >= 0 && pwrite(fd, data, size, off_t(address)) == ssize_t(size);
#endif
}

// ---- State ----

struct Callback {
    std::string script, name;
    int ref = LUA_NOREF;
    std::string error; // set after a failure: not called again until the next reload
};

struct Script {
    std::string name;
    fs::file_time_type mtime;
    std::string error;
};

struct Patch {
    uintptr_t address;
    std::string original;
};

using Value = std::variant<bool, lua_Integer, lua_Number, std::string>;

lua_State* L = nullptr;
std::vector<Script> scripts;
std::vector<Callback> panels, frame_callbacks;
std::vector<Patch> patches;
std::map<std::string, Value> kept; // vw.get / vw.put: survives reloads
std::deque<std::string> log_lines;
std::string loading_script; // set while a script file runs: the only time vw.panel / vw.on_frame work
bool in_panel = false;      // ui.* only work inside a vw.panel callback (an ImGui frame is open)
std::string scripts_dir;
bool reload_requested = true, auto_reload = true;
Clock::time_point deadline;
uint64_t frame_count = 0;
const Clock::time_point start_time = Clock::now();

void Log(const char* format, ...) {
    char text[1024];
    va_list args;
    va_start(args, format);
    std::vsnprintf(text, sizeof(text), format, args);
    va_end(args);
    std::printf("Lua: %s\n", text);
    log_lines.emplace_back(text);
    while (log_lines.size() > 300) {
        log_lines.pop_front();
    }
}

std::string ScriptsDir() {
    if (const char* env = std::getenv("VW_SCRIPTS"); env && env[0]) {
        return env;
    }
    const char* config = std::getenv("VW_CONFIG");
    fs::path base = config && config[0] ? fs::path(config).parent_path() : fs::path{};
    return (base / "scripts").string();
}

// A script that runs too long (an endless loop) is stopped instead of hanging the frame.
void TimeoutHook(lua_State* state, lua_Debug*) {
    if (Clock::now() > deadline) {
        luaL_error(state, "script took too long (endless loop?): stopped");
    }
}

int Traceback(lua_State* state) {
    luaL_traceback(state, state, lua_tostring(state, 1), 1);
    return 1;
}

// Calls the function on the top of the stack (no arguments, no results). Error text or empty.
std::string Protected(int budget_ms) {
    deadline = Clock::now() + std::chrono::milliseconds(budget_ms);
    lua_pushcfunction(L, Traceback);
    lua_insert(L, -2);
    const int status = lua_pcall(L, 0, 0, -2);
    std::string error;
    if (status != LUA_OK) {
        const char* text = lua_tostring(L, -1);
        error = text ? text : "error";
        lua_pop(L, 1);
    }
    lua_pop(L, 1); // traceback
    return error;
}

// ---- vw.* ----

uintptr_t CheckAddress(lua_State* state, int index) {
    return uintptr_t(luaL_checkinteger(state, index));
}

enum class Type { U8, I8, U16, I16, U32, I32, U64, I64, F32, F64 };
struct TypeInfo {
    const char* name;
    Type type;
    size_t size;
};
constexpr TypeInfo Types[] = {
    {"u8", Type::U8, 1},   {"i8", Type::I8, 1},   {"u16", Type::U16, 2}, {"i16", Type::I16, 2},
    {"u32", Type::U32, 4}, {"i32", Type::I32, 4}, {"u64", Type::U64, 8}, {"i64", Type::I64, 8},
    {"ptr", Type::U64, 8}, {"f32", Type::F32, 4}, {"f64", Type::F64, 8},
};

int Read(lua_State* state) {
    const TypeInfo& t = Types[lua_tointeger(state, lua_upvalueindex(1))];
    uint8_t raw[8] = {};
    if (!ReadMemory(CheckAddress(state, 1), raw, t.size)) {
        lua_pushnil(state);
        return 1;
    }
    switch (t.type) {
    case Type::U8: lua_pushinteger(state, raw[0]); break;
    case Type::I8: lua_pushinteger(state, int8_t(raw[0])); break;
    case Type::U16: { uint16_t v; std::memcpy(&v, raw, 2); lua_pushinteger(state, v); break; }
    case Type::I16: { int16_t v; std::memcpy(&v, raw, 2); lua_pushinteger(state, v); break; }
    case Type::U32: { uint32_t v; std::memcpy(&v, raw, 4); lua_pushinteger(state, v); break; }
    case Type::I32: { int32_t v; std::memcpy(&v, raw, 4); lua_pushinteger(state, v); break; }
    case Type::U64:
    case Type::I64: { int64_t v; std::memcpy(&v, raw, 8); lua_pushinteger(state, v); break; }
    case Type::F32: { float v; std::memcpy(&v, raw, 4); lua_pushnumber(state, v); break; }
    case Type::F64: { double v; std::memcpy(&v, raw, 8); lua_pushnumber(state, v); break; }
    }
    return 1;
}

int Write(lua_State* state) {
    const TypeInfo& t = Types[lua_tointeger(state, lua_upvalueindex(1))];
    const uintptr_t address = CheckAddress(state, 1);
    uint8_t raw[8] = {};
    if (t.type == Type::F32) {
        const float v = float(luaL_checknumber(state, 2));
        std::memcpy(raw, &v, 4);
    } else if (t.type == Type::F64) {
        const double v = luaL_checknumber(state, 2);
        std::memcpy(raw, &v, 8);
    } else {
        const int64_t v = luaL_checkinteger(state, 2);
        std::memcpy(raw, &v, t.size); // little-endian: the low bytes
    }
    lua_pushboolean(state, WriteMemory(address, raw, t.size));
    return 1;
}

int ReadBytes(lua_State* state) {
    const uintptr_t address = CheckAddress(state, 1);
    const lua_Integer size = luaL_checkinteger(state, 2);
    luaL_argcheck(state, size >= 0 && size <= (1 << 20), 2, "0 to 1 MiB");
    std::string data(size_t(size), '\0');
    if (!ReadMemory(address, data.data(), data.size())) {
        lua_pushnil(state);
    } else {
        lua_pushlstring(state, data.data(), data.size());
    }
    return 1;
}

// Bytes from a string, or from a table of numbers {0x90, 0x90}.
std::string CheckBytes(lua_State* state, int index) {
    if (lua_istable(state, index)) {
        std::string out;
        const lua_Integer n = luaL_len(state, index);
        for (lua_Integer i = 1; i <= n; ++i) {
            lua_geti(state, index, i);
            out.push_back(char(luaL_checkinteger(state, -1) & 0xff));
            lua_pop(state, 1);
        }
        return out;
    }
    size_t size = 0;
    const char* data = luaL_checklstring(state, index, &size);
    return std::string(data, size);
}

int WriteBytes(lua_State* state) {
    const uintptr_t address = CheckAddress(state, 1);
    const std::string data = CheckBytes(state, 2);
    lua_pushboolean(state, WriteMemory(address, data.data(), data.size()));
    return 1;
}

int ReadString(lua_State* state) {
    uintptr_t address = CheckAddress(state, 1);
    const lua_Integer max = luaL_optinteger(state, 2, 256);
    std::string out;
    char c;
    while (lua_Integer(out.size()) < max && ReadMemory(address++, &c, 1) && c) {
        out.push_back(c);
    }
    lua_pushlstring(state, out.data(), out.size());
    return 1;
}

int Readable(lua_State* state) {
    const uintptr_t address = CheckAddress(state, 1);
    const lua_Integer size = luaL_optinteger(state, 2, 1);
    char probe;
    lua_pushboolean(state, size > 0 && ReadMemory(address, &probe, 1) &&
                               ReadMemory(address + uintptr_t(size) - 1, &probe, 1));
    return 1;
}

// "90 90 e8" -> bytes
int Hex(lua_State* state) {
    const char* text = luaL_checkstring(state, 1);
    std::string out;
    int nibble = -1;
    for (const char* p = text; *p; ++p) {
        int v;
        if (*p >= '0' && *p <= '9') v = *p - '0';
        else if (*p >= 'a' && *p <= 'f') v = *p - 'a' + 10;
        else if (*p >= 'A' && *p <= 'F') v = *p - 'A' + 10;
        else continue;
        if (nibble < 0) {
            nibble = v;
        } else {
            out.push_back(char(nibble << 4 | v));
            nibble = -1;
        }
    }
    luaL_argcheck(state, nibble < 0, 1, "odd number of hex digits");
    lua_pushlstring(state, out.data(), out.size());
    return 1;
}

// Patched bytes go back to the original on reload: a script can patch again without stacking.
int DoPatch(lua_State* state) {
    const uintptr_t address = CheckAddress(state, 1);
    const std::string data = CheckBytes(state, 2);
    std::string original(data.size(), '\0');
    if (data.empty() || !ReadMemory(address, original.data(), original.size()) ||
        !WriteMemory(address, data.data(), data.size())) {
        lua_pushboolean(state, false);
        return 1;
    }
    patches.push_back({address, std::move(original)});
    lua_pushboolean(state, true);
    return 1;
}

void UndoPatches() {
    for (auto it = patches.rbegin(); it != patches.rend(); ++it) {
        if (!WriteMemory(it->address, it->original.data(), it->original.size())) {
            Log("could not restore %zu bytes at 0x%llx", it->original.size(), (unsigned long long)it->address);
        }
    }
    if (!patches.empty()) {
        Log("%zu patches restored", patches.size());
    }
    patches.clear();
}

int Va(lua_State* state) {
    lua_pushinteger(state, lua_Integer(runtime_image_base() + uintptr_t(luaL_checkinteger(state, 1))));
    return 1;
}

int Rva(lua_State* state) {
    const uintptr_t address = CheckAddress(state, 1), base = runtime_image_base();
    if (address < base || address - base >= runtime_image_size()) {
        lua_pushnil(state);
    } else {
        lua_pushinteger(state, lua_Integer(address - base));
    }
    return 1;
}

// vw.call(address, ...): queues a call of game code at address (a function in the game image) with
// up to 6 integer arguments. It runs on a game thread during a later frame, never here: returns a
// ticket for vw.call_result, or nil when the queue is full.
int Call(lua_State* state) {
    const uintptr_t address = CheckAddress(state, 1), base = runtime_image_base();
    luaL_argcheck(state, address >= base && address - base < runtime_image_size(), 1,
                  "not an address in the game image");
    const int count = lua_gettop(state) - 1;
    luaL_argcheck(state, count <= 6, 8, "at most 6 arguments");
    uint64_t args[6] = {};
    for (int i = 0; i < count; i++) {
        args[i] = lua_isboolean(state, i + 2) ? uint64_t(lua_toboolean(state, i + 2))
                                               : uint64_t(luaL_checkinteger(state, i + 2));
    }
    const int ticket = runtime_guest_call_submit(address, args);
    if (ticket < 0) {
        lua_pushnil(state);
    } else {
        lua_pushinteger(state, ticket);
    }
    return 1;
}

// vw.scratch(): the address of a 4 KiB buffer of host memory that game code may write, such as an
// out parameter of a function called with vw.call. It is the same buffer for every script and for
// the whole run.
alignas(64) uint8_t scratch[4096];
// vw.pad() -> buttons, left x, left y, right x, right y, L2, R2 (sticks 0-255, 128 centre).
int Pad(lua_State* state) {
    uint32_t buttons = 0;
    uint8_t axes[6] = {128, 128, 128, 128, 0, 0};
    runtime_pad_peek(&buttons, axes);
    lua_pushinteger(state, lua_Integer(buttons));
    for (uint8_t a : axes) lua_pushinteger(state, lua_Integer(a));
    return 7;
}

// vw.pad_block(ms): the game sees a released pad for ms more (0 ends it now).
int PadBlock(lua_State* state) {
    runtime_pad_block(int(luaL_checkinteger(state, 1)));
    return 0;
}

// Presses of F1-F12 since the scripts last asked (VwLua::KeyDown, from the overlay's events).
std::atomic<int> function_keys[13];

// vw.key_pressed("F9" or 9): true once per press of that function key (the game still gets it).
int KeyPressed(lua_State* state) {
    int n = 0;
    if (lua_type(state, 1) == LUA_TSTRING) {
        const char* name = lua_tostring(state, 1);
        if (name[0] == 'F' || name[0] == 'f') n = std::atoi(name + 1);
    } else {
        n = int(luaL_checkinteger(state, 1));
    }
    if (n < 1 || n > 12) return luaL_error(state, "vw.key_pressed: F1-F12 only");
    lua_pushboolean(state, function_keys[n].exchange(0) > 0);
    return 1;
}

int Scratch(lua_State* state) {
    lua_pushinteger(state, lua_Integer(reinterpret_cast<uintptr_t>(scratch)));
    return 1;
}

// vw.call_result(ticket): nil while the call has not run; then its return value (rax) and the
// name of the thread it ran on, once (the ticket is used up); false for an unknown ticket.
int CallResult(lua_State* state) {
    uint64_t result = 0;
    char thread[32] = {};
    const int done = runtime_guest_call_poll(int(luaL_checkinteger(state, 1)), &result, thread, sizeof(thread));
    if (done < 0) {
        lua_pushboolean(state, false);
        return 1;
    }
    if (done == 0) {
        lua_pushnil(state);
        return 1;
    }
    lua_pushinteger(state, lua_Integer(result));
    lua_pushstring(state, thread);
    return 2;
}

int Register(lua_State* state, std::vector<Callback>& list, bool named) {
    if (loading_script.empty()) {
        // Callbacks run from these lists: adding to them now would move the entry being run.
        return luaL_error(state, "vw.panel / vw.on_frame only at the top level of a script");
    }
    Callback c;
    c.script = loading_script;
    if (named) {
        c.name = luaL_checkstring(state, 1);
    }
    luaL_checktype(state, named ? 2 : 1, LUA_TFUNCTION);
    lua_pushvalue(state, named ? 2 : 1);
    c.ref = luaL_ref(state, LUA_REGISTRYINDEX);
    list.push_back(std::move(c));
    return 0;
}
int Panel(lua_State* state) { return Register(state, panels, true); }
int OnFrame(lua_State* state) { return Register(state, frame_callbacks, false); }

int Get(lua_State* state) {
    const auto it = kept.find(luaL_checkstring(state, 1));
    if (it == kept.end()) {
        lua_settop(state, 2);
        return 1;
    }
    std::visit([state](const auto& v) {
        using T = std::decay_t<decltype(v)>;
        if constexpr (std::is_same_v<T, bool>) lua_pushboolean(state, v);
        else if constexpr (std::is_same_v<T, lua_Integer>) lua_pushinteger(state, v);
        else if constexpr (std::is_same_v<T, lua_Number>) lua_pushnumber(state, v);
        else lua_pushlstring(state, v.data(), v.size());
    }, it->second);
    return 1;
}

int Put(lua_State* state) {
    const std::string key = luaL_checkstring(state, 1);
    switch (lua_type(state, 2)) {
    case LUA_TNIL: kept.erase(key); break;
    case LUA_TBOOLEAN: kept[key] = bool(lua_toboolean(state, 2)); break;
    case LUA_TNUMBER:
        if (lua_isinteger(state, 2)) kept[key] = lua_tointeger(state, 2);
        else kept[key] = lua_tonumber(state, 2);
        break;
    case LUA_TSTRING: kept[key] = std::string(lua_tostring(state, 2)); break;
    default: return luaL_argerror(state, 2, "nil, boolean, number or string");
    }
    return 0;
}

std::string Joined(lua_State* state, int first) {
    std::string text;
    for (int i = first, n = lua_gettop(state); i <= n; ++i) {
        if (i > first) text += ' ';
        text += luaL_tolstring(state, i, nullptr);
        lua_pop(state, 1);
    }
    return text;
}

int LuaLog(lua_State* state) {
    Log("%s", Joined(state, 1).c_str());
    return 0;
}

int Time(lua_State* state) {
    lua_pushnumber(state, std::chrono::duration<double>(Clock::now() - start_time).count());
    return 1;
}

int Frame(lua_State* state) {
    lua_pushinteger(state, lua_Integer(frame_count));
    return 1;
}

// ---- ui.* (inside vw.panel callbacks only) ----

// Outside a panel there is no ImGui frame (and no imgui_mutex): calling ImGui would crash.
void CheckPanel(lua_State* state) {
    if (!in_panel) {
        luaL_error(state, "ui.* only inside a vw.panel function");
    }
}

int UiText(lua_State* state) {
    CheckPanel(state);
    const std::string text = Joined(state, 1);
    ImGui::TextUnformatted(text.c_str());
    return 0;
}

int UiTextDisabled(lua_State* state) {
    CheckPanel(state);
    const std::string text = Joined(state, 1);
    ImGui::TextDisabled("%s", text.c_str());
    return 0;
}

// ui.text_color(0xRRGGBB, ...)
int UiTextColor(lua_State* state) {
    CheckPanel(state);
    const uint32_t rgb = uint32_t(luaL_checkinteger(state, 1));
    const std::string text = Joined(state, 2);
    ImGui::TextColored(ImVec4(float(rgb >> 16 & 0xff) / 255, float(rgb >> 8 & 0xff) / 255, float(rgb & 0xff) / 255, 1),
                       "%s", text.c_str());
    return 0;
}

int UiButton(lua_State* state) {
    CheckPanel(state);
    lua_pushboolean(state, ImGui::Button(luaL_checkstring(state, 1)));
    return 1;
}

int UiCheckbox(lua_State* state) {
    CheckPanel(state);
    bool v = lua_toboolean(state, 2);
    ImGui::Checkbox(luaL_checkstring(state, 1), &v);
    lua_pushboolean(state, v);
    return 1;
}

int UiSliderInt(lua_State* state) {
    CheckPanel(state);
    int v = int(luaL_checkinteger(state, 2));
    ImGui::SliderInt(luaL_checkstring(state, 1), &v, int(luaL_checkinteger(state, 3)), int(luaL_checkinteger(state, 4)));
    lua_pushinteger(state, v);
    return 1;
}

int UiSliderFloat(lua_State* state) {
    CheckPanel(state);
    float v = float(luaL_checknumber(state, 2));
    ImGui::SliderFloat(luaL_checkstring(state, 1), &v, float(luaL_checknumber(state, 3)),
                       float(luaL_checknumber(state, 4)), luaL_optstring(state, 5, "%.3f"));
    lua_pushnumber(state, v);
    return 1;
}

int UiInputInt(lua_State* state) {
    CheckPanel(state);
    int v = int(luaL_checkinteger(state, 2));
    ImGui::InputInt(luaL_checkstring(state, 1), &v);
    lua_pushinteger(state, v);
    return 1;
}

int UiInputFloat(lua_State* state) {
    CheckPanel(state);
    float v = float(luaL_checknumber(state, 2));
    ImGui::InputFloat(luaL_checkstring(state, 1), &v, 0.0f, 0.0f, luaL_optstring(state, 3, "%.3f"));
    lua_pushnumber(state, v);
    return 1;
}

int UiInputHex(lua_State* state) {
    CheckPanel(state);
    uint64_t v = uint64_t(luaL_checkinteger(state, 2));
    ImGui::InputScalar(luaL_checkstring(state, 1), ImGuiDataType_U64, &v, nullptr, nullptr, "%llX",
                       ImGuiInputTextFlags_CharsHexadecimal);
    lua_pushinteger(state, lua_Integer(v));
    return 1;
}

int UiInputText(lua_State* state) {
    CheckPanel(state);
    char buffer[512];
    std::snprintf(buffer, sizeof(buffer), "%s", luaL_optstring(state, 2, ""));
    ImGui::InputText(luaL_checkstring(state, 1), buffer, sizeof(buffer));
    lua_pushstring(state, buffer);
    return 1;
}

// ui.combo(label, index (1-based), {"a", "b"}) -> index
int UiCombo(lua_State* state) {
    CheckPanel(state);
    const char* label = luaL_checkstring(state, 1);
    int index = int(luaL_checkinteger(state, 2));
    luaL_checktype(state, 3, LUA_TTABLE);
    const int n = int(luaL_len(state, 3));
    lua_geti(state, 3, index);
    const char* preview = lua_isstring(state, -1) ? lua_tostring(state, -1) : "";
    if (ImGui::BeginCombo(label, preview)) {
        for (int i = 1; i <= n; ++i) {
            lua_geti(state, 3, i);
            if (ImGui::Selectable(luaL_tolstring(state, -1, nullptr), i == index)) {
                index = i;
            }
            lua_pop(state, 2);
        }
        ImGui::EndCombo();
    }
    lua_pop(state, 1);
    lua_pushinteger(state, index);
    return 1;
}

int UiSameLine(lua_State* state) { CheckPanel(state); ImGui::SameLine(); return 0; }
int UiSeparator(lua_State* state) { CheckPanel(state); ImGui::Separator(); return 0; }
int UiSpacing(lua_State* state) { CheckPanel(state); ImGui::Spacing(); return 0; }
int UiWidth(lua_State* state) { CheckPanel(state); ImGui::SetNextItemWidth(float(luaL_checknumber(state, 1))); return 0; }

int UiTooltip(lua_State* state) {
    CheckPanel(state);
    if (ImGui::IsItemHovered()) {
        ImGui::SetTooltip("%s", luaL_checkstring(state, 1));
    }
    return 0;
}

int UiHeader(lua_State* state) {
    CheckPanel(state);
    lua_pushboolean(state, ImGui::CollapsingHeader(luaL_checkstring(state, 1)));
    return 1;
}

// ui.tree(label, fn): fn runs while the node is open. The pop happens even if fn fails
// (a Lua error is a C++ exception here).
int UiTree(lua_State* state) {
    CheckPanel(state);
    const char* label = luaL_checkstring(state, 1);
    luaL_checktype(state, 2, LUA_TFUNCTION);
    if (ImGui::TreeNode(label)) {
        struct Pop { ~Pop() { ImGui::TreePop(); } } pop;
        lua_pushvalue(state, 2);
        lua_call(state, 0, 0);
    }
    return 0;
}

// ui.id(id, fn): widgets in fn get their own ID scope (same labels in a loop).
int UiId(lua_State* state) {
    CheckPanel(state);
    luaL_checktype(state, 2, LUA_TFUNCTION);
    ImGui::PushID(luaL_tolstring(state, 1, nullptr));
    lua_pop(state, 1);
    struct Pop { ~Pop() { ImGui::PopID(); } } pop;
    lua_pushvalue(state, 2);
    lua_call(state, 0, 0);
    return 0;
}

constexpr luaL_Reg VwFunctions[] = {
    {"va", Va}, {"rva", Rva}, {"read_bytes", ReadBytes}, {"write_bytes", WriteBytes},
    {"read_string", ReadString}, {"readable", Readable}, {"hex", Hex}, {"patch", DoPatch},
    {"panel", Panel}, {"on_frame", OnFrame}, {"get", Get}, {"put", Put}, {"log", LuaLog},
    {"time", Time}, {"frame", Frame}, {"call", Call}, {"call_result", CallResult}, {"scratch", Scratch},
    {"pad", Pad}, {"pad_block", PadBlock}, {"key_pressed", KeyPressed},
    {nullptr, nullptr},
};

constexpr luaL_Reg UiFunctions[] = {
    {"text", UiText}, {"text_disabled", UiTextDisabled}, {"text_color", UiTextColor},
    {"button", UiButton}, {"checkbox", UiCheckbox}, {"slider_int", UiSliderInt},
    {"slider_float", UiSliderFloat}, {"input_int", UiInputInt}, {"input_float", UiInputFloat},
    {"input_hex", UiInputHex}, {"input_text", UiInputText}, {"combo", UiCombo},
    {"same_line", UiSameLine}, {"separator", UiSeparator}, {"spacing", UiSpacing},
    {"width", UiWidth}, {"tooltip", UiTooltip}, {"header", UiHeader}, {"tree", UiTree}, {"id", UiId},
    {nullptr, nullptr},
};

int LuaPrint(lua_State* state) { return LuaLog(state); }

// ---- Loading ----

std::vector<std::pair<std::string, fs::file_time_type>> ListScripts() {
    std::vector<std::pair<std::string, fs::file_time_type>> found;
    std::error_code ec;
    for (const auto& entry : fs::directory_iterator(scripts_dir, ec)) {
        if (entry.is_regular_file(ec) && entry.path().extension() == ".lua") {
            found.emplace_back(entry.path().filename().string(), entry.last_write_time(ec));
        }
    }
    std::sort(found.begin(), found.end());
    return found;
}

void Unload() {
    for (auto& k : function_keys) k = 0; // a press is for the scripts loaded then
    UndoPatches();
    runtime_pad_block(0);
    panels.clear();
    frame_callbacks.clear();
    scripts.clear();
    if (L) {
        lua_close(L);
        L = nullptr;
    }
}

void Load() {
    Unload();
    scripts_dir = ScriptsDir();
    std::error_code ec;
    fs::create_directories(scripts_dir, ec);
    L = luaL_newstate();
    luaL_openlibs(L);
    lua_sethook(L, TimeoutHook, LUA_MASKCOUNT, 20000);
    lua_register(L, "print", LuaPrint);

    luaL_newlib(L, VwFunctions);
    for (size_t i = 0; i < std::size(Types); ++i) {
        for (const bool write : {false, true}) {
            lua_pushinteger(L, lua_Integer(i));
            lua_pushcclosure(L, write ? Write : Read, 1);
            lua_setfield(L, -2, (std::string(write ? "write_" : "read_") + Types[i].name).c_str());
        }
    }
    lua_pushinteger(L, lua_Integer(runtime_image_base()));
    lua_setfield(L, -2, "image");
    lua_pushinteger(L, lua_Integer(runtime_image_size()));
    lua_setfield(L, -2, "image_size");
    lua_pushstring(L, scripts_dir.c_str());
    lua_setfield(L, -2, "scripts_dir");
    lua_setglobal(L, "vw");
    luaL_newlib(L, UiFunctions);
    lua_setglobal(L, "ui");
    // require "name" finds scripts/name.lua (shared helpers).
    lua_getglobal(L, "package");
    lua_pushstring(L, (scripts_dir + "/?.lua").c_str());
    lua_setfield(L, -2, "path");
    lua_pop(L, 1);

    int errors = 0;
    for (const auto& [name, mtime] : ListScripts()) {
        Script script{name, mtime, {}};
        loading_script = name;
        const std::string path = scripts_dir + "/" + name;
        if (luaL_loadfile(L, path.c_str()) != LUA_OK) {
            script.error = lua_tostring(L, -1);
            lua_pop(L, 1);
        } else {
            script.error = Protected(2000);
        }
        if (!script.error.empty()) {
            ++errors;
            Log("%s: %s", name.c_str(), script.error.c_str());
        }
        scripts.push_back(std::move(script));
    }
    loading_script.clear();
    Log("%zu scripts loaded from %s, %d errors, %zu panels", scripts.size(), scripts_dir.c_str(), errors,
        panels.size());
}

bool ScriptsChanged() {
    const auto found = ListScripts();
    if (found.size() != scripts.size()) {
        return true;
    }
    for (size_t i = 0; i < found.size(); ++i) {
        if (found[i].first != scripts[i].name || found[i].second != scripts[i].mtime) {
            return true;
        }
    }
    return false;
}

std::string Call(Callback& c, int budget_ms) {
    lua_rawgeti(L, LUA_REGISTRYINDEX, c.ref);
    return Protected(budget_ms);
}

} // namespace

void KeyDown(int n) {
    if (n >= 1 && n <= 12) function_keys[n].fetch_add(1);
}

void Tick() {
    ++frame_count;
    if (auto_reload && frame_count % 30 == 0 && L && ScriptsChanged()) {
        reload_requested = true;
    }
    if (reload_requested) {
        reload_requested = false;
        Load();
    }
    for (Callback& c : frame_callbacks) {
        if (c.error.empty()) {
            c.error = Call(c, 20);
            if (!c.error.empty()) {
                Log("%s on_frame: %s", c.script.c_str(), c.error.c_str());
            }
        }
    }
}

bool Draw() {
    const ImGuiViewport* viewport = ImGui::GetMainViewport();
    ImGui::SetNextWindowPos(ImVec2(viewport->WorkPos.x + 40, viewport->WorkPos.y + 40), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowSize(ImVec2(620, 720), ImGuiCond_FirstUseEver);
    bool keep_open = true;
    if (!ImGui::Begin("Lua debug  (F1)", &keep_open)) {
        ImGui::End();
        return keep_open;
    }
    if (ImGui::Button("Reload")) {
        reload_requested = true;
    }
    ImGui::SameLine();
    ImGui::Checkbox("Reload on save", &auto_reload);
    ImGui::SameLine();
    ImGui::TextDisabled("%s", scripts_dir.c_str());
    for (const Script& s : scripts) {
        if (s.error.empty()) {
            ImGui::TextDisabled("%s", s.name.c_str());
        } else {
            ImGui::TextColored(ImVec4(1, 0.4f, 0.4f, 1), "%s: %s", s.name.c_str(), s.error.c_str());
        }
    }
    if (scripts.empty()) {
        ImGui::TextWrapped("No scripts. Put .lua files in the folder above; they load when saved.");
    }
    ImGui::Separator();

    ImGuiIO& io = ImGui::GetIO();
    for (size_t i = 0; i < panels.size(); ++i) {
        Callback& p = panels[i];
        ImGui::PushID(int(i));
        if (ImGui::CollapsingHeader((p.name + "##" + p.script).c_str(), ImGuiTreeNodeFlags_DefaultOpen)) {
            if (!p.error.empty()) {
                ImGui::TextColored(ImVec4(1, 0.4f, 0.4f, 1), "%s", p.error.c_str());
                if (ImGui::SmallButton("Retry")) {
                    p.error.clear();
                }
            } else {
                // An error between a Begin and its End leaves ImGui's stacks unbalanced: put them back.
                ImGuiErrorRecoveryState saved;
                ImGui::ErrorRecoveryStoreState(&saved);
                in_panel = true;
                p.error = Call(p, 50);
                in_panel = false;
                if (!p.error.empty()) {
                    const bool asserts = io.ConfigErrorRecoveryEnableAssert;
                    io.ConfigErrorRecoveryEnableAssert = false;
                    ImGui::ErrorRecoveryTryToRecoverState(&saved);
                    io.ConfigErrorRecoveryEnableAssert = asserts;
                    Log("%s panel %s: %s", p.script.c_str(), p.name.c_str(), p.error.c_str());
                }
            }
        }
        ImGui::PopID();
    }

    ImGui::Separator();
    ImGui::TextDisabled("Log");
    ImGui::SameLine();
    if (ImGui::SmallButton("Clear")) {
        log_lines.clear();
    }
    if (ImGui::BeginChild("log", ImVec2(0, 160), ImGuiChildFlags_Borders)) {
        for (const std::string& line : log_lines) {
            ImGui::TextWrapped("%s", line.c_str());
        }
        if (ImGui::GetScrollY() >= ImGui::GetScrollMaxY()) {
            ImGui::SetScrollHereY(1.0f);
        }
    }
    ImGui::EndChild();
    ImGui::End();
    return keep_open;
}

} // namespace VwLua
