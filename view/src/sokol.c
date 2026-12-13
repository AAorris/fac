// sokol's implementations for fac-view, in one unit, on the GL core backend
// for Windows and Linux alike: one backend means one way to read pixels.
#define SOKOL_IMPL
#define SOKOL_NO_ENTRY
// sokol's Windows GL loader loads only what sokol uses; it also loads
// glReadPixels for screenshots. Elsewhere GL/gl.h declares it.
#define SG_GL_FUNCS_EXT _SG_XMACRO(glReadPixels, void, (GLint x, GLint y, GLsizei width, GLsizei height, GLenum format, GLenum type, void* data))
#include "sokol.h"

void fv_read_pixels(int width, int height, unsigned char* rgba) {
    glBindFramebuffer(0x8D40 /* GL_FRAMEBUFFER */, sglue_swapchain().gl.framebuffer);
    glReadBuffer(0x0405 /* GL_BACK */);
    glPixelStorei(0x0D05 /* GL_PACK_ALIGNMENT */, 1);
    glReadPixels(0, 0, width, height, 0x1908 /* GL_RGBA */, 0x1401 /* GL_UNSIGNED_BYTE */, rgba);
    // sokol caches GL state; it changed under it.
    sg_reset_state_cache();
}
