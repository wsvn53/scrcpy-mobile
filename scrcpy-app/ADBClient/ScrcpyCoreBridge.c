//
//  ScrcpyCoreBridge.c
//  Scrcpy Remote
//
//  Direct bridge into prebuilt libscrcpy.a:
//  - libscrcpy.a is compiled with `-include porting.h` (which defines NDEBUG=1
//    and OpenGLES types). Including porting.h first guarantees identical ABI
//    layout for struct sc_screen, enforced at compile time via _Static_assert.
//

#include "porting.h"
#include "ScrcpyCoreBridge.h"

#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include <libswscale/swscale.h>
#include <libavutil/imgutils.h>

#include "screen.h"
#include "control_msg.h"
#include "controller.h"

// Exported by porting/src/screen-porting.c inside libscrcpy.a
extern struct sc_screen *sc_screen_current_screen(struct sc_screen *screen);

// Compile-time ABI verification against prebuilt arm64 libscrcpy.a
_Static_assert(offsetof(struct sc_screen, flex_display) == 0xb,
               "sc_screen->flex_display offset mismatch with libscrcpy.a");
_Static_assert(offsetof(struct sc_screen, controller) == 0x10,
               "sc_screen->controller offset mismatch with libscrcpy.a");
_Static_assert(offsetof(struct sc_screen, im) + offsetof(struct sc_input_manager, controller) == 0x80,
               "sc_screen->im.controller offset mismatch with libscrcpy.a");
_Static_assert(offsetof(struct sc_screen, frame_size) == 0x184,
               "sc_screen->frame_size offset mismatch with libscrcpy.a");
_Static_assert(offsetof(struct sc_screen, content_size) == 0x188,
               "sc_screen->content_size offset mismatch with libscrcpy.a");
_Static_assert(offsetof(struct sc_screen, frame) == 0x1b8,
               "sc_screen->frame offset mismatch with libscrcpy.a");

static struct sc_controller *scrcpy_active_controller(void) {
    struct sc_screen *screen = sc_screen_current_screen(NULL);
    if (!screen) {
        return NULL;
    }
    if (!screen->window || screen->disconnected || screen->disconnect_started) {
        return NULL;
    }
    struct sc_controller *controller = screen->im.controller;
    if (!controller) {
        controller = screen->controller;
    }
    return controller;
}

bool ScrcpyCoreIsHardwareKeyInjectionReady(void) {
    return scrcpy_active_controller() != NULL;
}

bool ScrcpyCoreInjectAndroidKeycode(int32_t androidKeycode, bool isDown, uint32_t repeatCount) {
    struct sc_controller *controller = scrcpy_active_controller();
    if (!controller) {
        return false;
    }

    struct sc_control_msg msg;
    memset(&msg, 0, sizeof(msg));
    msg.type = SC_CONTROL_MSG_TYPE_INJECT_KEYCODE;
    msg.inject_keycode.action = isDown ? AKEY_EVENT_ACTION_DOWN : AKEY_EVENT_ACTION_UP;
    msg.inject_keycode.keycode = (enum android_keycode)androidKeycode;
    msg.inject_keycode.repeat = repeatCount;
    msg.inject_keycode.metastate = AMETA_NONE;

    return sc_controller_push_msg(controller, &msg);
}

bool ScrcpyCoreRotateDevice(void) {
    struct sc_controller *controller = scrcpy_active_controller();
    if (!controller) {
        return false;
    }

    struct sc_control_msg msg;
    memset(&msg, 0, sizeof(msg));
    msg.type = SC_CONTROL_MSG_TYPE_ROTATE_DEVICE;
    return sc_controller_push_msg(controller, &msg);
}

bool ScrcpyCoreStartApp(const char *packageOrName) {
    if (!packageOrName || packageOrName[0] == '\0') {
        return false;
    }
    struct sc_controller *controller = scrcpy_active_controller();
    if (!controller) {
        return false;
    }

    char *nameDup = strdup(packageOrName);
    if (!nameDup) {
        return false;
    }

    struct sc_control_msg msg;
    memset(&msg, 0, sizeof(msg));
    msg.type = SC_CONTROL_MSG_TYPE_START_APP;
    msg.start_app.name = nameDup;

    if (!sc_controller_push_msg(controller, &msg)) {
        free(nameDup);
        return false;
    }
    return true;
}

bool ScrcpyCoreResizeVirtualDisplay(uint16_t width, uint16_t height) {
    if (width < 128 || height < 128) {
        return false;
    }
    struct sc_controller *controller = scrcpy_active_controller();
    if (!controller) {
        return false;
    }

    struct sc_control_msg msg;
    memset(&msg, 0, sizeof(msg));
    msg.type = SC_CONTROL_MSG_TYPE_RESIZE_DISPLAY;
    msg.resize_display.width = width;
    msg.resize_display.height = height;
    return sc_controller_push_msg(controller, &msg);
}

void ScrcpyCoreSetClientAutoFlexResizeEnabled(bool enabled) {
    struct sc_screen *screen = sc_screen_current_screen(NULL);
    if (!screen || screen->disconnected) {
        return;
    }
    screen->flex_display = enabled;
}

bool ScrcpyCoreGetCurrentFrameSize(int *outWidth, int *outHeight) {
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;

    struct sc_screen *screen = sc_screen_current_screen(NULL);
    if (!screen || !screen->window || screen->disconnected) {
        return false;
    }

    uint16_t w = screen->content_size.width > 0 ? screen->content_size.width : screen->frame_size.width;
    uint16_t h = screen->content_size.height > 0 ? screen->content_size.height : screen->frame_size.height;
    if (w == 0 || h == 0) {
        return false;
    }
    if (outWidth) *outWidth = (int)w;
    if (outHeight) *outHeight = (int)h;
    return true;
}

void *ScrcpyCoreGetSDLUIWindow(void) {
    struct sc_screen *screen = sc_screen_current_screen(NULL);
    if (!screen || !screen->window || screen->disconnected) {
        return NULL;
    }
    SDL_PropertiesID props = SDL_GetWindowProperties(screen->window);
    if (!props) {
        return NULL;
    }
    return SDL_GetPointerProperty(props, SDL_PROP_WINDOW_UIKIT_WINDOW_POINTER, NULL);
}

bool ScrcpyCoreCopyLatestSoftwareFrameRGBA(uint8_t **outRGBA,
                                           int *outWidth,
                                           int *outHeight,
                                           int *outBytesPerRow) {
    if (!outRGBA || !outWidth || !outHeight || !outBytesPerRow) {
        return false;
    }
    *outRGBA = NULL;
    *outWidth = 0;
    *outHeight = 0;
    *outBytesPerRow = 0;

    struct sc_screen *screen = sc_screen_current_screen(NULL);
    if (!screen || !screen->window || screen->disconnected || !screen->mutex.mutex) {
        return false;
    }

    sc_mutex_lock(&screen->mutex);
    AVFrame *srcFrame = screen->frame;
    AVFrame *clonedFrame = NULL;
    if (srcFrame && srcFrame->width > 0 && srcFrame->height > 0 && srcFrame->data[0] != NULL) {
        clonedFrame = av_frame_clone(srcFrame);
    }
    sc_mutex_unlock(&screen->mutex);

    if (!clonedFrame) {
        return false;
    }

    int width = clonedFrame->width;
    int height = clonedFrame->height;
    enum AVPixelFormat srcFmt = (enum AVPixelFormat)clonedFrame->format;

    struct SwsContext *swsCtx = sws_getContext(width, height, srcFmt,
                                               width, height, AV_PIX_FMT_RGBA,
                                               SWS_BILINEAR, NULL, NULL, NULL);
    if (!swsCtx) {
        av_frame_free(&clonedFrame);
        return false;
    }

    int bytesPerRow = width * 4;
    size_t bufferSize = (size_t)bytesPerRow * (size_t)height;
    uint8_t *rgba = (uint8_t *)malloc(bufferSize);
    if (!rgba) {
        sws_freeContext(swsCtx);
        av_frame_free(&clonedFrame);
        return false;
    }

    uint8_t *dstData[4] = { rgba, NULL, NULL, NULL };
    int dstLinesize[4] = { bytesPerRow, 0, 0, 0 };

    int scaledHeight = sws_scale(swsCtx,
                                 (const uint8_t * const *)clonedFrame->data,
                                 clonedFrame->linesize,
                                 0,
                                 height,
                                 dstData,
                                 dstLinesize);

    sws_freeContext(swsCtx);
    av_frame_free(&clonedFrame);

    if (scaledHeight <= 0) {
        free(rgba);
        return false;
    }

    *outRGBA = rgba;
    *outWidth = width;
    *outHeight = height;
    *outBytesPerRow = bytesPerRow;
    return true;
}
