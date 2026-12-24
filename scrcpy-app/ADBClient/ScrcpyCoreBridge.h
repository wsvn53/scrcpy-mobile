//
//  ScrcpyCoreBridge.h
//  Scrcpy Remote
//
//  Thread-safe C bridge into the prebuilt libscrcpy.a control & frame layer:
//  - Injects Android hardware keycodes directly via SC_CONTROL_MSG_TYPE_INJECT_KEYCODE
//    (supporting real ACTION_DOWN + repeat + ACTION_UP timing for short & long press).
//  - Sends native scrcpy v4.0 control messages: ROTATE_DEVICE, START_APP, RESIZE_DISPLAY.
//  - Reads live sc_screen frame geometry & SDL UIWindow pointer without breaking ABI.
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

/// Sends `SC_CONTROL_MSG_TYPE_ROTATE_DEVICE` to rotate the active Android display
/// (equivalent to desktop scrcpy MOD+r).
bool ScrcpyCoreRotateDevice(void);

/// Sends `SC_CONTROL_MSG_TYPE_START_APP` to launch an Android app on the active display
/// (including virtual displays created via `--new-display`).
/// Prefix with '+' (e.g. "+com.android.chrome") to force-stop before launching.
bool ScrcpyCoreStartApp(const char *packageOrName);

/// Sends `SC_CONTROL_MSG_TYPE_RESIZE_DISPLAY` to dynamically resize an active
/// `--new-display --flex-display` virtual display without disconnecting or losing app state.
bool ScrcpyCoreResizeVirtualDisplay(uint16_t width, uint16_t height);

/// Enables or disables client-side automatic `sc_screen_request_resize_display` in
/// `screen.c` (which otherwise sends logical iOS points on every SDL window resize).
/// Disabling it keeps server-side `flex_display` active while letting our iOS adapter
/// send Retina-scaled, 16px-aligned pixel dimensions via `ScrcpyCoreResizeVirtualDisplay`.
void ScrcpyCoreSetClientAutoFlexResizeEnabled(bool enabled);

/// Returns true if the live `sc_screen` has valid frame dimensions and writes them to out parameters.
bool ScrcpyCoreGetCurrentFrameSize(int *outWidth, int *outHeight);

/// Returns the active SDL `UIWindow *` pointer (bridged as `void *`) owned by `sc_screen`,
/// or NULL if no SDL window is active.
void *ScrcpyCoreGetSDLUIWindow(void);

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
