#undef NDEBUG
#include <assert.h>
#include "../src/runtime_stage_select.c"

uintptr_t runtime_image_base(void) { return 0; }
static int calls, answer;
static int open_test(void) { ++calls; return answer; }

int main(void) {
    StageChord s={0};
    const uint32_t cross=0x4000, left=0x80;
    answer=1;
    /* Neither button alone, nor R1 pressed after d-pad up. */
    assert(runtime_stage_chord(&s,PAD_R1,open_test)==PAD_R1);
    assert(runtime_stage_chord(&s,0,open_test)==0);
    assert(runtime_stage_chord(&s,PAD_UP,open_test)==PAD_UP);
    assert(runtime_stage_chord(&s,CHORD,open_test)==CHORD && calls==0);
    assert(runtime_stage_chord(&s,0,open_test)==0);
    /* R1 held, then up: once, hidden until both are released; other buttons pass. */
    runtime_stage_chord(&s,PAD_R1,open_test);
    assert(runtime_stage_chord(&s,CHORD|cross,open_test)==cross && calls==1);
    assert(runtime_stage_chord(&s,CHORD,open_test)==0 && calls==1);
    assert(runtime_stage_chord(&s,PAD_R1,open_test)==0);
    assert(runtime_stage_chord(&s,CHORD,open_test)==0 && calls==1);
    assert(runtime_stage_chord(&s,0,open_test)==0);
    assert(runtime_stage_chord(&s,PAD_R1|left,open_test)==(PAD_R1|left));
    /* Refused (in the stage select): the game gets the buttons. */
    answer=0;
    assert(runtime_stage_chord(&s,CHORD,open_test)==CHORD && calls==2);
    assert(runtime_stage_chord(&s,CHORD,open_test)==CHORD && calls==2);
    /* Off unless VW_STAGE_SELECT=1: nothing of the game is read. */
    assert(runtime_stage_select_buttons(CHORD)==CHORD);
    puts("PASS: stage select chord");
    return 0;
}
