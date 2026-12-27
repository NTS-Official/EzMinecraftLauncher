#define GLFW_INCLUDE_NONE
#include <stdint.h>
#include <GLFW/glfw3.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include <fontconfig/fontconfig.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include <hb.h>
#include <hb-ft.h>
struct emcl_effects;
struct emcl_effects *emcl_open_effects(GLFWwindow *window);
int emcl_refresh_effects(struct emcl_effects *);
int emcl_set_effects(struct emcl_effects *, int width, int top_height, int bottom_y, int bottom_height, uint32_t tint);
void emcl_close_effects(struct emcl_effects *);
const char *emcl_blur_protocol(const struct emcl_effects *);
int emcl_has_frost(const struct emcl_effects *);
int emcl_has_surrounding_filter(const struct emcl_effects *);
