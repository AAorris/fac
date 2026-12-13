// What fac-view calls in C: sokol's declarations, and one helper of its own.
#include "sokol_app.h"
#include "sokol_gfx.h"
#include "sokol_log.h"
#include "sokol_glue.h"
#include "util/sokol_gl.h"
#include "util/sokol_debugtext.h"

// Reads the frame just drawn into `rgba`, `width` x `height` x 4 bytes,
// bottom row first, as OpenGL gives it. Call after drawing, before
// sg_commit.
void fv_read_pixels(int width, int height, unsigned char* rgba);
