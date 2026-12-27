// GLFW owns the display, event loop and wl_surface. Only bind advertised globals.
#define GLFW_INCLUDE_NONE
#include <GLFW/glfw3.h>
#include <stdlib.h>
#ifdef EMCL_BACKGROUND_EFFECT
#include "background.h"
#endif
#ifdef EMCL_TOKAMAK_DESKTOP
#include "surface.h"
#endif
#include <string.h>
#include "blur.h"
#include "contrast.h"

extern struct wl_display *glfwGetWaylandDisplay(void) __attribute__((weak));
extern struct wl_surface *glfwGetWaylandWindow(GLFWwindow *) __attribute__((weak));

struct emcl_effects {
#ifdef EMCL_BACKGROUND_EFFECT
    struct ext_background_effect_manager_v1 *background_manager;
    struct ext_background_effect_surface_v1 *background;
    uint32_t capabilities;
#endif
#ifdef EMCL_TOKAMAK_DESKTOP
    struct org_kde_plasma_surface_effects_manager_v1 *manager;
    struct org_kde_plasma_surface_effects_v1 *effects;
#endif
    struct wl_compositor *compositor;
    struct wl_registry *registry;
    struct wl_surface *legacy_surface; // Borrowed from GLFW.
    uint32_t blur_id, contrast_id;
    struct org_kde_kwin_blur_manager *bm;
    struct org_kde_kwin_contrast_manager *cm;
    struct org_kde_kwin_blur *blur;
    struct org_kde_kwin_contrast *contrast;
};
#ifdef EMCL_BACKGROUND_EFFECT
static void capabilities(void *data, struct ext_background_effect_manager_v1 *manager, uint32_t flags) {
    struct emcl_effects *e = data;
    e->capabilities = flags;
}
static const struct ext_background_effect_manager_v1_listener background_listener = { capabilities };
#endif
static void advertise(void *data, struct wl_registry *reg, uint32_t id,
                      const char *name, uint32_t version) {
    struct emcl_effects *e = data;
    if (!strcmp(name, org_kde_kwin_blur_manager_interface.name) && !e->bm) {
        e->bm = wl_registry_bind(reg, id, &org_kde_kwin_blur_manager_interface, 1);
        e->blur_id = id;
    }
    if (!strcmp(name, org_kde_kwin_contrast_manager_interface.name) && !e->cm) {
        const struct wl_interface *iface = &org_kde_kwin_contrast_manager_interface;
        e->cm = wl_registry_bind(reg, id, iface, version < iface->version ? version : iface->version);
        e->contrast_id = id;
    }
    if (e->legacy_surface) return;
    if (!strcmp(name, "wl_compositor") && !e->compositor)
        e->compositor = wl_registry_bind(reg, id, &wl_compositor_interface, 1);
#ifdef EMCL_BACKGROUND_EFFECT
    if (!strcmp(name, ext_background_effect_manager_v1_interface.name) && !e->background_manager) {
        e->background_manager = wl_registry_bind(reg, id, &ext_background_effect_manager_v1_interface, 1);
        if (e->background_manager)
            ext_background_effect_manager_v1_add_listener(e->background_manager, &background_listener, e);
    }
#endif
#ifdef EMCL_TOKAMAK_DESKTOP
    if (!strcmp(name, org_kde_plasma_surface_effects_manager_v1_interface.name) && !e->manager)
        e->manager = wl_registry_bind(reg, id, &org_kde_plasma_surface_effects_manager_v1_interface, 1);
#endif
}
static void drop_blur(struct emcl_effects *e) {
    if (e->blur) org_kde_kwin_blur_release(e->blur);
    if (e->bm) org_kde_kwin_blur_manager_destroy(e->bm);
    e->blur = NULL;
    e->bm = NULL;
}
static void drop_contrast(struct emcl_effects *e) {
    if (e->contrast) org_kde_kwin_contrast_release(e->contrast);
    if (e->cm) org_kde_kwin_contrast_manager_destroy(e->cm);
    e->contrast = NULL;
    e->cm = NULL;
}
static void removed(void *data, struct wl_registry *reg, uint32_t id) {
    struct emcl_effects *e = data;
    if (e->bm && e->blur_id == id) drop_blur(e);
    if (e->cm && e->contrast_id == id) drop_contrast(e);
}
static const struct wl_registry_listener listener = { advertise, removed };

// Older KWin versions withdraw both globals when the user disables blur.
// New surface objects need the current region even if the window didn't resize.
int emcl_refresh_effects(struct emcl_effects *e) {
    if (!e->legacy_surface || !e->bm) return 0;
    int changed = 0;
    if (!e->blur) {
        e->blur = org_kde_kwin_blur_manager_create(e->bm, e->legacy_surface);
        changed = e->blur != NULL;
    }
    if (e->blur && e->cm && !e->contrast) {
        e->contrast = org_kde_kwin_contrast_manager_create(e->cm, e->legacy_surface);
        changed |= e->contrast != NULL;
    }
    return changed;
}

void emcl_close_effects(struct emcl_effects *e) {
    if (!e) return;
    if (e->registry) wl_registry_destroy(e->registry);
#ifdef EMCL_BACKGROUND_EFFECT
    if (e->background) ext_background_effect_surface_v1_destroy(e->background);
    if (e->background_manager) ext_background_effect_manager_v1_destroy(e->background_manager);
#endif
#ifdef EMCL_TOKAMAK_DESKTOP
    if (e->effects) org_kde_plasma_surface_effects_v1_destroy(e->effects);
    if (e->manager) org_kde_plasma_surface_effects_manager_v1_destroy(e->manager);
#endif
    drop_contrast(e);
    drop_blur(e);
    if (e->compositor) wl_compositor_destroy(e->compositor);
    free(e);
}
struct emcl_effects *emcl_open_effects(GLFWwindow *window) {
    if (!glfwGetWaylandDisplay || !glfwGetWaylandWindow) return NULL;
    struct wl_display *display = glfwGetWaylandDisplay();
    if (!display) return NULL;
    struct wl_surface *surface = glfwGetWaylandWindow(window);
    if (!surface) return NULL;
    struct emcl_effects *e = calloc(1, sizeof(*e));
    if (!e) return NULL;
    e->registry = wl_display_get_registry(display);
    if (e->registry && wl_registry_add_listener(e->registry, &listener, e) == 0) {
        int ok = wl_display_roundtrip(display);
#ifdef EMCL_TOKAMAK_DESKTOP
        if (ok >= 0 && e->manager) {
            e->effects = org_kde_plasma_surface_effects_manager_v1_get_surface_effects(e->manager, surface);
            if (e->effects) {
                // 88% saturation, native-endian sRGB affine transform, no tint.
                float matrix[12] = {
                    .905512f, .085824f, .008664f, 0,
                    .025512f, .965824f, .008664f, 0,
                    .025512f, .085824f, .888664f, 0
                };
                struct wl_array color = { sizeof matrix, sizeof matrix, matrix };
                org_kde_plasma_surface_effects_v1_set_surrounding_filter(
                    e->effects, wl_fixed_from_int(72), wl_fixed_from_int(2), &color);
            }
        }
#endif
        // Bindings made in the registry callback receive their initial events
        // after the first sync. Keep the listener alive for later policy changes.
#ifdef EMCL_BACKGROUND_EFFECT
        if (ok >= 0 && e->compositor && e->background_manager) {
            ok = wl_display_roundtrip(display);
            if (ok >= 0)
                e->background = ext_background_effect_manager_v1_get_background_effect(e->background_manager, surface);
            if (e->background) {
                wl_registry_destroy(e->registry);
                e->registry = NULL;
                return e;
            }
        }
#endif
        if (ok >= 0 && e->compositor) {
            e->legacy_surface = surface;
            emcl_refresh_effects(e);
            return e;
        }
    }
    emcl_close_effects(e);
    return NULL;
}
int emcl_set_effects(struct emcl_effects *e, int width, int top_height, int bottom_y, int bottom_height, uint32_t tint) {
    struct wl_region *region = wl_compositor_create_region(e->compositor);
    if (!region) return 0;
    wl_region_add(region, 0, 0, width, top_height);
    wl_region_add(region, 0, bottom_y, width, bottom_height);
#ifdef EMCL_BACKGROUND_EFFECT
    if (e->background) ext_background_effect_surface_v1_set_blur_region(e->background, region);
#endif
    if (e->blur) {
        org_kde_kwin_blur_set_region(e->blur, region);
        org_kde_kwin_blur_commit(e->blur);
    }
    if (e->contrast) {
        org_kde_kwin_contrast_set_region(e->contrast, region);
        org_kde_kwin_contrast_set_contrast(e->contrast, wl_fixed_from_double(1.28));
        org_kde_kwin_contrast_set_saturation(e->contrast, wl_fixed_from_double(2.15));
        org_kde_kwin_contrast_set_intensity(e->contrast, wl_fixed_from_double(.96));
#ifdef ORG_KDE_KWIN_CONTRAST_SET_FROST_SINCE_VERSION
        if (org_kde_kwin_contrast_get_version(e->contrast) >= ORG_KDE_KWIN_CONTRAST_SET_FROST_SINCE_VERSION)
            org_kde_kwin_contrast_set_frost(e->contrast, (tint >> 16) & 255, (tint >> 8) & 255, tint & 255, 224);
#endif
        org_kde_kwin_contrast_commit(e->contrast);
    }
    wl_region_destroy(region);
    return 1;
}

const char *emcl_blur_protocol(const struct emcl_effects *e) {
    if (!e) return NULL;
#ifdef EMCL_BACKGROUND_EFFECT
    if (e->background && (e->capabilities & EXT_BACKGROUND_EFFECT_MANAGER_V1_CAPABILITY_BLUR))
        return "ext-background-effect-v1";
#endif
    return e->blur ? "KDE Blur v1" : NULL;
}
int emcl_has_frost(const struct emcl_effects *e) {
#ifdef ORG_KDE_KWIN_CONTRAST_SET_FROST_SINCE_VERSION
    return e && e->contrast && org_kde_kwin_contrast_get_version(e->contrast) >= ORG_KDE_KWIN_CONTRAST_SET_FROST_SINCE_VERSION;
#else
    return 0;
#endif
}
int emcl_has_surrounding_filter(const struct emcl_effects *e) {
#ifdef EMCL_TOKAMAK_DESKTOP
    return e && e->effects;
#else
    return 0;
#endif
}
