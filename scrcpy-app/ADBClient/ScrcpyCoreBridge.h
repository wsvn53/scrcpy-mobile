//
//  ScrcpyCoreBridge.h
//  Scrcpy Remote
//
//  Thread-safe C bridge into the prebuilt libscrcpy.a control & frame layer:
//  - Injects Android hardware keycodes directly via SC_CONTROL_MSG_TYPE_INJECT_KEYCODE
//    (supporting real ACTION_DOWN + repeat + ACTION_UP timing for short & long press).
//  - Copies the latest software-decoded AVFrame into RGBA as a fallback for screenshots
//    when hardware decoding layer render is disabled.
//

#ifndef SCRCPY_CORE_BRIDGE_H
#define SCRCPY_CORE_BRIDGE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Returns true if an active scrcpy session with a live control channel is ready.
bool ScrcpyCoreIsHardwareKeyInjectionReady(void);

/// Injects an Android key event (ACTION_DOWN or ACTION_UP) directly into scrcpy's
/// native control queue (`SC_CONTROL_MSG_TYPE_INJECT_KEYCODE`).
/// Returns true if the message was enqueued, false if no active controller is ready.
bool ScrcpyCoreInjectAndroidKeycode(int32_t androidKeycode, bool isDown, uint32_t repeatCount);

/// Copies the latest software-decoded scrcpy video frame (`screen->frame`) into a
/// newly malloc'd RGBA8888 buffer (caller must `free(*outRGBA)` on success).
/// Returns true if a valid non-empty frame was copied.
bool ScrcpyCoreCopyLatestSoftwareFrameRGBA(uint8_t **outRGBA,
                                           int *outWidth,
                                           int *outHeight,
                                           int *outBytesPerRow);

#ifdef __cplusplus
}
#endif

#endif /* SCRCPY_CORE_BRIDGE_H */
