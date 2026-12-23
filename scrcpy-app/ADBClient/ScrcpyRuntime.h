//
//  ScrcpyRuntime.h
//  Scrcpy Remote
//
//  Created by Ethan on 1/1/25.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <stdint.h>
#import "ScrcpyClientWrapper.h"

// Notification posted when remote device orientation changes
// userInfo contains: @"isLandscape": @(BOOL), @"width": @(int), @"height": @(int)
extern NSString * const ScrcpyRemoteOrientationChangedNotification;

float ScrcpyAudioVolumeScale(float update_scale);
const char *ScrcpyCoreVersion(void);
void SetScrcpyHardwareDecodingEnabled(BOOL enabled);
void SetScrcpyFollowRemoteOrientation(BOOL enabled);
void ResetScrcpyOrientationTracking(void);

// Get current remote orientation state (returns YES if landscape, NO if portrait or unknown)
// Also returns frame dimensions via out parameters (pass NULL if not needed)
BOOL GetCurrentRemoteOrientation(int *outWidth, int *outHeight);
BOOL IsRemoteOrientationKnown(void);

// Request video reset (sends Ctrl+Shift+R to scrcpy to request a new keyframe)
// Used for recovering from render failures or decoder overload
void ScrcpyTryResetVideo(void);

// Diagnostics: seconds until ScrcpyTryResetVideo() would actually reset (0 if it
// would go through now), with a short human-readable reason. Does not mutate the
// rate-limiter state.
NSTimeInterval ScrcpyResetVideoBlockedFor(const char **reason);

// Application background-state flag shared with the C porting layer.
//   - SetApplicationBackgroundState(YES/NO): called from app lifecycle.
//   - GetUpdateApplicationBackgroundState(update): reads the flag; when
//     `update` is true it also re-reads UIApplication.applicationState.
// decoder-porting.c uses this to know when iOS has likely invalidated the
// VideoToolbox decode session, so a decode error can be swallowed instead of
// tearing the whole connection down.
void SetApplicationBackgroundState(BOOL inBackground);
bool GetUpdateApplicationBackgroundState(bool update);

// Remote screen frame capture (ADB / scrcpy mode, remote display only — never includes iOS overlays).
UIImage * _Nullable ScrcpyCaptureLatestADBFrameImage(void);
void ScrcpyClearLatestVideoFrame(void);

// Multi-window scene & SDL UIWindow resolution helpers
void ScrcpySetPreferredWindowScene(UIWindowScene * _Nullable scene);
UIWindowScene * _Nullable ScrcpyGetPreferredWindowScene(void);
UIWindow * _Nullable ScrcpyResolveSDLUIWindow(void);
void ScrcpyResetDisplayLayer(void);
void ScrcpySyncDisplayLayerFrame(CGRect targetBounds);

// Live stream telemetry for the default (SDL3) mirroring session.
void ScrcpyResetStreamTelemetry(void);
BOOL ScrcpyGetLiveStreamTelemetry(int * _Nullable outWidth,
                                  int * _Nullable outHeight,
                                  double * _Nullable outFPS,
                                  double * _Nullable outBitrateKbps,
                                  double * _Nullable outFrameIntervalMs,
                                  double * _Nullable outDecodeLatencyMs,
                                  int * _Nullable outDroppedFrames,
                                  uint64_t * _Nullable outFrameCount);

// Remote screen frame capture (VNC mode, remote framebuffer only — never includes iOS overlays).
UIImage * _Nullable VNCRuntimeCaptureLatestFrameImage(void);
