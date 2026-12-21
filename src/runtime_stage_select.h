#ifndef VW_RUNTIME_STAGE_SELECT_H
#define VW_RUNTIME_STAGE_SELECT_H
#include <stdint.h>
uintptr_t runtime_image_base(void); /* probe.c */
/* The chord's state; hidden: it opened the stage select and is kept from the game until released. */
typedef struct { int up, hidden; } StageChord;
/* The buttons the game gets. open() is called once per press of d-pad up with R1 held. */
uint32_t runtime_stage_chord(StageChord *state, uint32_t buttons, int (*open)(void));
/* Call on the game's main thread for every pad read. */
uint32_t runtime_stage_select_buttons(uint32_t buttons);
#endif
