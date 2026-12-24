/* Windows: the size of a file seen through links, as the mods overlay makes them. */
#undef NDEBUG /* the checks are asserts; release builds define NDEBUG */
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <assert.h>
#include <stdio.h>
#include "compat_win.h"

static char root[MAX_PATH];
static const char *at(const char *name) {
    static char paths[4][MAX_PATH * 2];
    static int next;
    char *path = paths[next++ % 4];
    snprintf(path, sizeof(paths[0]), "%s\\%s", root, name);
    return path;
}
static void make(const char *name, const char *text) {
    FILE *f = fopen(at(name), "wb");
    assert(f && fputs(text, f) >= 0 && !fclose(f));
}
int main(void) {
    char temp[MAX_PATH];
    assert(GetTempPathA(sizeof(temp), temp));
    snprintf(root, sizeof(root), "%svw-stat-%lu", temp, GetCurrentProcessId());
    assert(CreateDirectoryA(root, NULL));
    make("file", "modded");
    make("empty", "");
    struct _stat64 s;
    assert(!compat_stat64(at("file"), &s) && s.st_size == 6);
    assert(!compat_stat64(at("empty"), &s) && s.st_size == 0);
    assert(!compat_stat64(root, &s) && S_ISDIR(s.st_mode));
    assert(compat_stat64(at("missing"), &s) && errno == ENOENT);
    assert(CreateHardLinkA(at("hard"), at("file"), NULL));
    assert(!compat_stat64(at("hard"), &s) && s.st_size == 6);
    int linked = CreateSymbolicLinkA(at("link"), at("file"), 2 /* allow unprivileged create */);
    if (linked) {
        assert(!compat_stat64(at("link"), &s) && s.st_size == 6 && S_ISREG(s.st_mode));
        assert(CreateSymbolicLinkA(at("nothing"), at("empty"), 2));
        assert(!compat_stat64(at("nothing"), &s) && s.st_size == 0);
        assert(CreateSymbolicLinkA(at("folder"), root, 2 | SYMBOLIC_LINK_FLAG_DIRECTORY));
        assert(!compat_stat64(at("folder"), &s) && S_ISDIR(s.st_mode));
    }
    assert(!compat_remove_tree(root));
    puts(linked ? "File sizes through hard and symbolic links PASS"
                : "File sizes PASS (symbolic links skipped: no privilege)");
}
