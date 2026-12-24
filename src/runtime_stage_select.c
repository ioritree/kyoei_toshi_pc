/* City Shrouded in Shadow: R1 + d-pad up opens the game's own developer stage select.
 *
 * The addresses are those of one eboot.bin build, so run.py sets VW_STAGE_SELECT=1 only when the
 * dump's eboot.bin has a known SHA-256 (patches.py; VW_STAGE_SELECT=0 turns the shortcut off). How the game
 * changes stage: docs/lua/lib/story.lua. The stage manager's request only queues the change; the
 * manager switches in its own update, so it is safe from the pad read (the game's main thread). */
#include "runtime.h"
#include "runtime_stage_select.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { PAD_UP=0x10, PAD_R1=0x800, CHORD=PAD_UP|PAD_R1 };
enum { STAGE_SELECT=1, STAGE_COUNT=29 };
#define MANAGER 0x1386ad0u  /* pointer to the stage manager: +0x20 requested stage, +0x28 current */
#define REQUEST 0x352e20u   /* (int *out, manager, type): *out = 1, or 0 when refused */
#define STAGES 0x13be8d0u   /* 29 pairs {i32 number, type}, filled by the game at start */

uint32_t runtime_stage_chord(StageChord *state, uint32_t buttons, int (*open)(void)) {
    const int up=(buttons & PAD_UP)!=0, pressed=up && !state->up;
    state->up=up;
    if (!state->hidden && pressed && (buttons & PAD_R1) && open()) state->hidden=1;
    if (!state->hidden) return buttons;
    /* The game must not see the chord: the stage select reads R1 and the d-pad itself. */
    if (!(buttons & CHORD)) state->hidden=0;
    return buttons & ~(uint32_t)CHORD;
}

typedef struct { int32_t number, pad; void *type; } Stage;
typedef void *(ABI *GetType)(void *);
typedef int32_t *(ABI *RequestStage)(int32_t *, void *, void *);

/* 1 when the change was requested; 0 leaves the buttons to the game (no stage yet, already in the
 * stage select, or a change is pending). */
static int open_stage_select(void) {
    const uintptr_t base=runtime_image_base();
    char *manager=*(char **)(base+MANAGER);
    if (!manager || *(void **)(manager+0x20)) return 0;
    void *current=*(void **)(manager+0x28);
    if (!current) return 0;
    const uintptr_t request=(*(uintptr_t **)manager)[0x38/8];
    if (request!=base+REQUEST) return 0;
    void *type=NULL;
    const Stage *stages=(const Stage *)(base+STAGES);
    for (int i=0; i<STAGE_COUNT; ++i) if (stages[i].number==STAGE_SELECT) type=stages[i].type;
    if (!type || ((GetType)(*(uintptr_t **)current)[0x10/8])(current)==type) return 0;
    int32_t accepted=0;
    ((RequestStage)request)(&accepted,manager,type);
    printf("Runtime: stage select (R1 + d-pad up): %s\n",accepted==1 ? "requested" : "refused by the game");
    fflush(stdout);
    return accepted==1;
}

uint32_t runtime_stage_select_buttons(uint32_t buttons) {
    static int enabled=-1;
    static StageChord state;
    if (enabled<0) {
        const char *value=getenv("VW_STAGE_SELECT");
        enabled=value && !strcmp(value,"1");
        if (enabled) puts("Runtime: R1 + d-pad up opens the game's stage select");
    }
    return enabled ? runtime_stage_chord(&state,buttons,open_stage_select) : buttons;
}
