//
//  ScrcpyRuntime.m
//  Scrcpy Remote
//
//  Created by Ethan on 1/1/25.
//
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#import <SDL3/SDL.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <math.h>
#import <libavutil/frame.h>
#import "ScrcpyRuntime.h"
#import "ScrcpyCoreBridge.h"
#import "scrcpy-porting.h"
#import "app/config.h"

typedef enum : NSUInteger {
    // 0: disable hardware decoding
    ScrcpyHardwareDecodingDisabled = 0,
    // 1: enable hardware decoding with layer render
    ScrcpyHardwareDecodingLayerRender = 1,
    // 2: enable hardware decoding with sdl render
    ScrcpyHardwareDecodingSDLRender = 2,
} ScrcpyHardwareDecodingType;

static ScrcpyHardwareDecodingType bScrcpyHardwareDecodingEnabled = ScrcpyHardwareDecodingLayerRender;

// Application background state. Written from the main thread (app lifecycle),
// read from scrcpy's decoder/demuxer thread, so it is _Atomic.
static _Atomic(BOOL) bApplicationInBackground = NO;

// Follow remote orientation change feature
static BOOL bFollowRemoteOrientation = NO;
static int lastFrameWidth = 0;
static int lastFrameHeight = 0;
static BOOL lastWasLandscape = NO;

// Notification name for remote orientation change
NSString * const ScrcpyRemoteOrientationChangedNotification = @"ScrcpyRemoteOrientationChangedNotification";

// Latest hardware-decoded video frame retained for instant, overlay-free remote screenshots.
static os_unfair_lock g_latestFrameLock = OS_UNFAIR_LOCK_INIT;
static CVPixelBufferRef g_latestPixelBuffer = NULL;
static int g_consecutiveDropCount = 0;
static int g_totalDropCount = 0;

// Live stream telemetry aggregator for the default (SDL3) mirroring session.
#define kTelemetrySubmitQueueSize 16
static os_unfair_lock g_telemetryLock = OS_UNFAIR_LOCK_INIT;
static int g_telWidth = 0;
static int g_telHeight = 0;
static uint64_t g_telTotalFrames = 0;
static uint64_t g_telWindowFrames = 0;
static int64_t g_telWindowBytes = 0;
static uint64_t g_telWindowStartNs = 0;
static uint64_t g_telLastFrameNs = 0;
static double g_telFPS = 0.0;
static double g_telBitrateKbps = 0.0;
static double g_telEmaFrameIntervalMs = 0.0;
static double g_telEmaDecodeLatencyMs = 0.0;
static uint64_t g_telSubmitQueue[kTelemetrySubmitQueueSize];
static uint32_t g_telSubmitHead = 0;
static uint32_t g_telSubmitCount = 0;

static uint64_t ScrcpyTelemetryNowNs(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

void ScrcpyResetStreamTelemetry(void) {
    os_unfair_lock_lock(&g_telemetryLock);
    g_telWidth = 0;
    g_telHeight = 0;
    g_telTotalFrames = 0;
    g_telWindowFrames = 0;
    g_telWindowBytes = 0;
    g_telWindowStartNs = 0;
    g_telLastFrameNs = 0;
    g_telFPS = 0.0;
    g_telBitrateKbps = 0.0;
    g_telEmaFrameIntervalMs = 0.0;
    g_telEmaDecodeLatencyMs = 0.0;
    g_telSubmitHead = 0;
    g_telSubmitCount = 0;
    os_unfair_lock_unlock(&g_telemetryLock);
    g_totalDropCount = 0;
    g_consecutiveDropCount = 0;
}

void ScrcpyTelemetryOnVideoPacketSubmitted(int packetBytes, uint64_t submitTimeNs) {
    if (packetBytes <= 0) {
        return;
    }
    os_unfair_lock_lock(&g_telemetryLock);
    if (g_telWindowStartNs == 0) {
        g_telWindowStartNs = submitTimeNs;
    }
    g_telWindowBytes += packetBytes;
    if (g_telSubmitCount < kTelemetrySubmitQueueSize) {
        uint32_t tail = (g_telSubmitHead + g_telSubmitCount) % kTelemetrySubmitQueueSize;
        g_telSubmitQueue[tail] = submitTimeNs;
        g_telSubmitCount++;
    } else {
        g_telSubmitQueue[g_telSubmitHead] = submitTimeNs;
        g_telSubmitHead = (g_telSubmitHead + 1) % kTelemetrySubmitQueueSize;
    }
    os_unfair_lock_unlock(&g_telemetryLock);
}

void ScrcpyTelemetryOnVideoFrameDecoded(int width, int height, uint64_t decodeTimeNs) {
    os_unfair_lock_lock(&g_telemetryLock);
    if (width > 0 && height > 0) {
        g_telWidth = width;
        g_telHeight = height;
    }
    g_telTotalFrames++;
    g_telWindowFrames++;

    if (g_telLastFrameNs > 0 && decodeTimeNs > g_telLastFrameNs) {
        double intervalMs = (double)(decodeTimeNs - g_telLastFrameNs) / 1e6;
        if (intervalMs > 0.5 && intervalMs < 1000.0) {
            g_telEmaFrameIntervalMs = (g_telEmaFrameIntervalMs == 0.0)
                ? intervalMs
                : (g_telEmaFrameIntervalMs * 0.8 + intervalMs * 0.2);
        }
    }
    g_telLastFrameNs = decodeTimeNs;

    if (g_telSubmitCount > 0) {
        uint64_t submitNs = g_telSubmitQueue[g_telSubmitHead];
        g_telSubmitHead = (g_telSubmitHead + 1) % kTelemetrySubmitQueueSize;
        g_telSubmitCount--;
        if (decodeTimeNs >= submitNs) {
            double decodeMs = (double)(decodeTimeNs - submitNs) / 1e6;
            if (decodeMs >= 0.05 && decodeMs < 2000.0) {
                g_telEmaDecodeLatencyMs = (g_telEmaDecodeLatencyMs == 0.0)
                    ? decodeMs
                    : (g_telEmaDecodeLatencyMs * 0.75 + decodeMs * 0.25);
            }
        }
    }

    if (g_telWindowStartNs == 0) {
        g_telWindowStartNs = decodeTimeNs;
    } else if (decodeTimeNs > g_telWindowStartNs) {
        double elapsedSec = (double)(decodeTimeNs - g_telWindowStartNs) / 1e9;
        if (elapsedSec >= 1.0) {
            g_telFPS = (double)g_telWindowFrames / elapsedSec;
            g_telBitrateKbps = ((double)g_telWindowBytes * 8.0) / elapsedSec / 1000.0;
            g_telWindowFrames = 0;
            g_telWindowBytes = 0;
            g_telWindowStartNs = decodeTimeNs;
        }
    }
    os_unfair_lock_unlock(&g_telemetryLock);
}

// Preferred target UIWindowScene for multi-window iPadOS sessions
static __weak UIWindowScene *g_preferredWindowScene = nil;
static AVSampleBufferDisplayLayer *g_sharedDisplayLayer = nil;
static _Atomic(BOOL) g_hasNotifiedFirstFrameAppeared = NO;

void ScrcpySetPreferredWindowScene(UIWindowScene * _Nullable scene) {
    if ([NSThread isMainThread]) {
        g_preferredWindowScene = scene;
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            g_preferredWindowScene = scene;
        });
    }
}

UIWindowScene * _Nullable ScrcpyGetPreferredWindowScene(void) {
    UIWindowScene *scene = g_preferredWindowScene;
    if (scene && scene.activationState != UISceneActivationStateUnattached) {
        return scene;
    }
    return GetCurrentWindowScene();
}

UIWindow * _Nullable ScrcpyResolveSDLUIWindow(void) {
    // 1. Authoritative pointer directly from scrcpy's live sc_screen->window
    void *coreWindowPtr = ScrcpyCoreGetSDLUIWindow();
    if (coreWindowPtr != NULL) {
        UIWindow *win = (__bridge UIWindow *)coreWindowPtr;
        if ([win isKindOfClass:[UIWindow class]]) {
            return win;
        }
    }

    // 2. Fallback to SDL focused window properties
    SDL_Window *sdlWin = SDL_GetMouseFocus();
    if (!sdlWin) {
        sdlWin = SDL_GetKeyboardFocus();
    }
    if (sdlWin) {
        SDL_PropertiesID props = SDL_GetWindowProperties(sdlWin);
        if (props) {
            void *ptr = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_UIKIT_WINDOW_POINTER, NULL);
            if (ptr != NULL) {
                UIWindow *win = (__bridge UIWindow *)ptr;
                if ([win isKindOfClass:[UIWindow class]]) {
                    return win;
                }
            }
        }
    }

    // 3. Fallback: find a window whose rootViewController is SDL_uikitviewcontroller
    Class sdlVCClass = NSClassFromString(@"SDL_uikitviewcontroller");
    if (sdlVCClass) {
        UIWindowScene *preferred = ScrcpyGetPreferredWindowScene();
        if (preferred) {
            for (UIWindow *win in preferred.windows) {
                if ([win.rootViewController isKindOfClass:sdlVCClass]) {
                    return win;
                }
            }
        }
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                if ([win.rootViewController isKindOfClass:sdlVCClass]) {
                    return win;
                }
            }
        }
    }

    return nil;
}

void ScrcpyResetDisplayLayer(void) {
    g_hasNotifiedFirstFrameAppeared = NO;
    dispatch_block_t cleanup = ^{
        if (g_sharedDisplayLayer) {
            [g_sharedDisplayLayer flushAndRemoveImage];
            [g_sharedDisplayLayer removeFromSuperlayer];
            g_sharedDisplayLayer = nil;
        }
    };
    if ([NSThread isMainThread]) {
        cleanup();
    } else {
        dispatch_async(dispatch_get_main_queue(), cleanup);
    }
}

void ScrcpySyncDisplayLayerFrame(CGRect targetBounds) {
    if (targetBounds.size.width <= 0 || targetBounds.size.height <= 0) {
        return;
    }
    dispatch_block_t applyBlock = ^{
        if (!g_sharedDisplayLayer) {
            return;
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        g_sharedDisplayLayer.frame = targetBounds;
        g_sharedDisplayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        g_sharedDisplayLayer.backgroundColor = UIColor.blackColor.CGColor;
        [CATransaction commit];
    };
    if ([NSThread isMainThread]) {
        applyBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), applyBlock);
    }
}

void ScrcpyClearLatestVideoFrame(void) {
    CVPixelBufferRef oldBuffer = NULL;
    os_unfair_lock_lock(&g_latestFrameLock);
    oldBuffer = g_latestPixelBuffer;
    g_latestPixelBuffer = NULL;
    os_unfair_lock_unlock(&g_latestFrameLock);
    if (oldBuffer != NULL) {
        CVPixelBufferRelease(oldBuffer);
    }
}

static void ScrcpyStoreLatestPixelBuffer(CVPixelBufferRef pixelBuffer) {
    if (pixelBuffer == NULL) {
        return;
    }
    CVPixelBufferRetain(pixelBuffer);
    CVPixelBufferRef oldBuffer = NULL;
    os_unfair_lock_lock(&g_latestFrameLock);
    oldBuffer = g_latestPixelBuffer;
    g_latestPixelBuffer = pixelBuffer;
    os_unfair_lock_unlock(&g_latestFrameLock);
    if (oldBuffer != NULL) {
        CVPixelBufferRelease(oldBuffer);
    }
}

static CIContext *ScrcpySharedScreenshotCIContext(void) {
    static CIContext *context = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        context = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @NO
        }];
    });
    return context;
}

UIImage * _Nullable ScrcpyCaptureLatestADBFrameImage(void) {
    @autoreleasepool {
        // Path A: Hardware-decoded CVPixelBuffer (zero network latency, full native resolution, zero iOS overlays)
        CVPixelBufferRef pixelBuffer = NULL;
        os_unfair_lock_lock(&g_latestFrameLock);
        if (g_latestPixelBuffer != NULL) {
            pixelBuffer = CVPixelBufferRetain(g_latestPixelBuffer);
        }
        os_unfair_lock_unlock(&g_latestFrameLock);

        if (pixelBuffer != NULL) {
            size_t width = CVPixelBufferGetWidth(pixelBuffer);
            size_t height = CVPixelBufferGetHeight(pixelBuffer);
            if (width > 0 && height > 0) {
                CIImage *ciImage = [CIImage imageWithCVPixelBuffer:pixelBuffer];
                CGRect extent = CGRectMake(0, 0, (CGFloat)width, (CGFloat)height);
                CGImageRef cgImage = [ScrcpySharedScreenshotCIContext() createCGImage:ciImage fromRect:extent];
                CVPixelBufferRelease(pixelBuffer);
                if (cgImage != NULL) {
                    UIImage *image = [UIImage imageWithCGImage:cgImage scale:1.0 orientation:UIImageOrientationUp];
                    CGImageRelease(cgImage);
                    return image;
                }
            } else {
                CVPixelBufferRelease(pixelBuffer);
            }
        }

        // Path B: Software-decoded AVFrame fallback (when hardware decoding is disabled)
        uint8_t *rgbaBuffer = NULL;
        int width = 0;
        int height = 0;
        int bytesPerRow = 0;
        if (!ScrcpyCoreCopyLatestSoftwareFrameRGBA(&rgbaBuffer, &width, &height, &bytesPerRow) ||
            rgbaBuffer == NULL || width <= 0 || height <= 0) {
            return nil;
        }

        size_t totalBytes = (size_t)bytesPerRow * (size_t)height;
        NSData *pixelData = [NSData dataWithBytesNoCopy:rgbaBuffer length:totalBytes freeWhenDone:YES];
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixelData);
        if (!provider) {
            return nil;
        }

        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        CGBitmapInfo bitmapInfo = kCGBitmapByteOrder32Big | kCGImageAlphaNoneSkipLast;
        CGImageRef cgImage = CGImageCreate((size_t)width,
                                           (size_t)height,
                                           8,
                                           32,
                                           (size_t)bytesPerRow,
                                           colorSpace,
                                           bitmapInfo,
                                           provider,
                                           NULL,
                                           false,
                                           kCGRenderingIntentDefault);
        CGColorSpaceRelease(colorSpace);
        CGDataProviderRelease(provider);

        if (!cgImage) {
            return nil;
        }
        UIImage *image = [UIImage imageWithCGImage:cgImage scale:1.0 orientation:UIImageOrientationUp];
        CGImageRelease(cgImage);
        return image;
    }
}

// Render recovery statistics
//
// A full AVSampleBufferDisplayLayer queue is normal back-pressure, not a
// failure: a high-contrast scene change (or any hard cut) produces a burst of
// large frames, and the layer briefly reports !isReadyForMoreMediaData while it
// drains. Dropping those frames is the correct response and the picture keeps
// moving.
//
// Escalating that to [flush] + reset-video is not: flush empties the queue
// (instant black) and reset-video restarts the *server-side encoder*, so
// nothing can be shown until a fresh IDR arrives. If the post-restart keyframe
// burst fills the queue again the cycle repeats, and once ScrcpyTryResetVideo()
// hits its rate limit the picture stays black until the limiter's window
// expires — the reported "black for ~5s, then slowly brightens".
//
// So only escalate on a *sustained* stall: the queue must stay full
// continuously for kStallBeforeRecoverySeconds. A counter of consecutive drops
// cannot express that, because its meaning depends on frame rate (5 frames is
// ~83ms at 60fps but ~200ms at 25fps). Time is the honest unit here.
// moved g_consecutiveDropCount / g_totalDropCount above telemetry reset helper
static CFAbsoluteTime g_lastRecoveryTime = 0;
// Throttle for the display-layer-failed log below. The failure status is sticky
// until the layer is flushed and a frame is accepted again, so without this the
// message prints once per decoded frame — tens of lines a second, straight into
// the redirected log file.
static CFAbsoluteTime g_lastLayerFailLogTime = 0;
static int g_layerFailCountSinceLog = 0;
static const CFAbsoluteTime kLayerFailLogIntervalSeconds = 5.0;
static CFAbsoluteTime g_stallStartTime = 0;  // when the queue first went full (0 = not stalled)
// Start of the current black-picture episode, kept across the flush+reset that
// g_stallStartTime is rebased by, so the recovery log can report the total time
// the user actually spent looking at a black screen.
static CFAbsoluteTime g_episodeStartTime = 0;
static int g_episodeDropCount = 0;   // frames dropped during this episode
static int g_episodeResetCount = 0;  // resets attempted during this episode
// Sustained stall required before restarting the encoder. Comfortably longer
// than the transient bursts a scene change produces, short enough that a real
// decode stall still recovers quickly.
static const CFAbsoluteTime kStallBeforeRecoverySeconds = 2.0;
static const CFAbsoluteTime kRecoveryCooldownSeconds = 1.0;  // Minimum time between recovery attempts

const char *ScrcpyCoreVersion(void)
{
    return SCRCPY_VERSION;
}

float ScrcpyRenderScreenScale(void)
{
    return [UIScreen mainScreen].nativeScale;
}

void SetScrcpyHardwareDecodingEnabled(BOOL enabled) {
    bScrcpyHardwareDecodingEnabled = enabled ? ScrcpyHardwareDecodingLayerRender : ScrcpyHardwareDecodingDisabled;
}

void SetApplicationBackgroundState(BOOL inBackground) {
    bApplicationInBackground = inBackground;
    NSLog(@"[ScrcpyRuntime] SetApplicationBackgroundState → %@", inBackground ? @"background" : @"foreground");
}

// Read the cached background flag. When `update` is true, refresh it from the
// live UIApplication state first (safe to call from any thread). Used by
// decoder-porting.c to decide whether a decode error is an iOS-induced
// VideoToolbox session loss (background) rather than a real stream failure.
bool GetUpdateApplicationBackgroundState(bool update) {
    if (update) {
        bApplicationInBackground =
            (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground);
    }
    return bApplicationInBackground ? true : false;
}

void SetScrcpyFollowRemoteOrientation(BOOL enabled) {
    bFollowRemoteOrientation = enabled;
    // Reset tracking state when setting changes
    lastFrameWidth = 0;
    lastFrameHeight = 0;
    lastWasLandscape = NO;
    NSLog(@"📱 [ScrcpyRuntime] Follow remote orientation: %@", enabled ? @"YES" : @"NO");
}

void ResetScrcpyOrientationTracking(void) {
    // Reset orientation tracking state (called when disconnecting)
    lastFrameWidth = 0;
    lastFrameHeight = 0;
    lastWasLandscape = NO;
    ScrcpyClearLatestVideoFrame();
    ScrcpyResetStreamTelemetry();
    ScrcpyResetDisplayLayer();
    NSLog(@"📱 [ScrcpyRuntime] Orientation tracking state reset");
}

BOOL ScrcpyGetLiveStreamTelemetry(int * _Nullable outWidth,
                                  int * _Nullable outHeight,
                                  double * _Nullable outFPS,
                                  double * _Nullable outBitrateKbps,
                                  double * _Nullable outFrameIntervalMs,
                                  double * _Nullable outDecodeLatencyMs,
                                  int * _Nullable outDroppedFrames,
                                  uint64_t * _Nullable outFrameCount) {
    uint64_t nowNs = ScrcpyTelemetryNowNs();
    os_unfair_lock_lock(&g_telemetryLock);
    BOOL hasFrames = (g_telTotalFrames > 0);
    int w = g_telWidth;
    int h = g_telHeight;
    double fps = g_telFPS;
    double kbps = g_telBitrateKbps;
    double frameMs = g_telEmaFrameIntervalMs;
    double decodeMs = g_telEmaDecodeLatencyMs;
    uint64_t frames = g_telTotalFrames;
    if (g_telLastFrameNs > 0 && nowNs > g_telLastFrameNs && (nowNs - g_telLastFrameNs) > 2500000000ULL) {
        // Stream idle (e.g., static screen or paused): report zero rate cleanly.
        fps = 0.0;
        kbps = 0.0;
    }
    os_unfair_lock_unlock(&g_telemetryLock);

    if (outWidth) *outWidth = w;
    if (outHeight) *outHeight = h;
    if (outFPS) *outFPS = fps;
    if (outBitrateKbps) *outBitrateKbps = kbps;
    if (outFrameIntervalMs) *outFrameIntervalMs = frameMs;
    if (outDecodeLatencyMs) *outDecodeLatencyMs = decodeMs;
    if (outDroppedFrames) *outDroppedFrames = g_totalDropCount;
    if (outFrameCount) *outFrameCount = frames;
    return hasFrames;
}

BOOL IsRemoteOrientationKnown(void) {
    return (lastFrameWidth > 0 && lastFrameHeight > 0);
}

BOOL GetCurrentRemoteOrientation(int *outWidth, int *outHeight) {
    if (outWidth) *outWidth = lastFrameWidth;
    if (outHeight) *outHeight = lastFrameHeight;

    // Return YES if landscape (width > height), NO otherwise
    if (lastFrameWidth > 0 && lastFrameHeight > 0) {
        return (lastFrameWidth > lastFrameHeight);
    }
    return NO; // Unknown, default to portrait
}

static void CheckAndNotifyOrientationChange(int width, int height) {
    if (!bFollowRemoteOrientation) {
        return;
    }

    // Skip if dimensions are invalid
    if (width <= 0 || height <= 0) {
        return;
    }

    // Determine if current frame is landscape (width > height)
    BOOL isLandscape = (width > height);

    // Check if this is the first frame or if orientation changed
    BOOL isFirstFrame = (lastFrameWidth == 0 && lastFrameHeight == 0);
    BOOL orientationChanged = (!isFirstFrame && isLandscape != lastWasLandscape);

    // Update tracking state
    lastFrameWidth = width;
    lastFrameHeight = height;
    lastWasLandscape = isLandscape;

    // Notify on first frame OR when orientation changed
    // First frame notification ensures we set correct initial orientation
    if (isFirstFrame || orientationChanged) {
        NSLog(@"📱 [ScrcpyRuntime] Remote orientation %@: %@ (%dx%d)",
              isFirstFrame ? @"initial" : @"changed",
              isLandscape ? @"Landscape" : @"Portrait", width, height);

        dispatch_async(dispatch_get_main_queue(), ^{
            NSDictionary *userInfo = @{
                @"isLandscape": @(isLandscape),
                @"width": @(width),
                @"height": @(height),
                @"isFirstFrame": @(isFirstFrame)
            };
            [[NSNotificationCenter defaultCenter] postNotificationName:ScrcpyRemoteOrientationChangedNotification
                                                                object:nil
                                                              userInfo:userInfo];
        });
    }
}

int ScrcpyEnableHardwareDecoding(void)
{
    // To enable hardware decoding if target not simulator
#if TARGET_OS_SIMULATOR
    return ScrcpyHardwareDecodingDisabled;
#else
    return (int)bScrcpyHardwareDecodingEnabled;
#endif
}

float ScrcpyAudioVolumeScale(float update_scale)
{
    static float volume_scale = 1.0f;
    volume_scale = update_scale > 0 ? update_scale : volume_scale;
    return volume_scale;
}

AVSampleBufferDisplayLayer *GetSampleBufferDisplayLayer(void)
{
    @autoreleasepool {
        if (g_sharedDisplayLayer != nil && g_sharedDisplayLayer.superlayer != nil) {
            return g_sharedDisplayLayer;
        }

        dispatch_block_t setupBlock = ^{
            @autoreleasepool {
                UIWindow *sdlWindow = ScrcpyResolveSDLUIWindow();
                if (sdlWindow == nil || sdlWindow.rootViewController.view == nil) {
                    return;
                }

                // Enforce full-scene opaque black bounds on the SDL UIWindow & root view
                // so iPadOS windowed mode never reveals underlying SwiftUI views.
                UIWindowScene *scene = sdlWindow.windowScene ?: ScrcpyGetPreferredWindowScene();
                if (scene) {
                    CGRect sceneBounds = scene.coordinateSpace.bounds;
                    if (sceneBounds.size.width > 0 && sceneBounds.size.height > 0 &&
                        !CGRectEqualToRect(sdlWindow.frame, sceneBounds)) {
                        sdlWindow.frame = sceneBounds;
                    }
                }
                sdlWindow.backgroundColor = UIColor.blackColor;
                sdlWindow.opaque = YES;
                sdlWindow.clipsToBounds = YES;

                UIView *rootView = sdlWindow.rootViewController.view;
                rootView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                if (!CGRectEqualToRect(rootView.frame, sdlWindow.bounds)) {
                    rootView.frame = sdlWindow.bounds;
                }
                rootView.backgroundColor = UIColor.blackColor;
                rootView.opaque = YES;
                rootView.clipsToBounds = YES;

                [g_sharedDisplayLayer removeFromSuperlayer];
                g_sharedDisplayLayer = [AVSampleBufferDisplayLayer layer];

                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                g_sharedDisplayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
                g_sharedDisplayLayer.backgroundColor = UIColor.blackColor.CGColor;
                g_sharedDisplayLayer.frame = rootView.bounds;
                // Insert at index 0 so floating menus / overlays stay above the video layer
                [rootView.layer insertSublayer:g_sharedDisplayLayer atIndex:0];
                [CATransaction commit];
            }
        };

        if ([NSThread isMainThread]) {
            setupBlock();
        } else {
            dispatch_sync(dispatch_get_main_queue(), setupBlock);
        }

        return g_sharedDisplayLayer;
    }
}

void RenderPixelBufferFrame(CVPixelBufferRef pixelBuffer) {
    @autoreleasepool {
        if (pixelBuffer == NULL) { return; }

        // Retain latest frame reference for instant overlay-free remote screenshots
        ScrcpyStoreLatestPixelBuffer(pixelBuffer);

        // Check for orientation change based on frame dimensions
        int frameWidth = (int)CVPixelBufferGetWidth(pixelBuffer);
        int frameHeight = (int)CVPixelBufferGetHeight(pixelBuffer);
        CheckAndNotifyOrientationChange(frameWidth, frameHeight);

        // Get rendering layer first to check its status
        AVSampleBufferDisplayLayer *displayLayer = GetSampleBufferDisplayLayer();
        if (!displayLayer) {
            return;
        }

        // Check 1: Handle render failure status
        AVQueuedSampleBufferRenderingStatus status = displayLayer.status;
        if (status == AVQueuedSampleBufferRenderingStatusFailed) {
            NSError *error = displayLayer.error;

            // Log at most once per kLayerFailLogIntervalSeconds, carrying the
            // number of occurrences suppressed since the last line so a
            // persistent failure is still obvious from its rate.
            CFAbsoluteTime nowFail = CFAbsoluteTimeGetCurrent();
            g_layerFailCountSinceLog++;
            if (nowFail - g_lastLayerFailLogTime >= kLayerFailLogIntervalSeconds) {
                if (g_layerFailCountSinceLog > 1) {
                    NSLog(@"⚠️ [Render] Display layer failed: %@ (x%d in the last %.0fs)",
                          error.localizedDescription, g_layerFailCountSinceLog,
                          kLayerFailLogIntervalSeconds);
                } else {
                    NSLog(@"⚠️ [Render] Display layer failed: %@",
                          error.localizedDescription);
                }
                g_lastLayerFailLogTime = nowFail;
                g_layerFailCountSinceLog = 0;
            }

            [displayLayer flush];

            // The queue was just emptied, so any stall in progress is over.
            // Clearing this matters because g_stallStartTime is process-global
            // and survives both this failure and a later reconnect: left set, a
            // stale start time would make the next full-queue frame look like a
            // multi-second stall and trigger an immediate spurious reset.
            g_consecutiveDropCount = 0;
            g_stallStartTime = 0;
            g_episodeStartTime = 0;
            g_episodeDropCount = 0;
            g_episodeResetCount = 0;

            // Request video reset with cooldown to avoid spam
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (now - g_lastRecoveryTime > kRecoveryCooldownSeconds) {
                NSLog(@"🔄 [Render] Requesting video reset after failure");
                ScrcpyTryResetVideo();
                g_lastRecoveryTime = now;
            }
            return;  // Skip this frame, wait for recovery
        }

        // Check 2: Handle buffer full (decoder overload in high-contrast scenes)
        //
        // Tier 1 (the common case): just drop this frame. A scene change fills
        // the queue for a few frames; skipping them lets it drain with no
        // visible interruption.
        //
        // Tier 2 (rare): if the queue has stayed full continuously for
        // kStallBeforeRecoverySeconds, decoding really is stuck and only an
        // encoder restart will recover it.
        if (!displayLayer.isReadyForMoreMediaData) {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

            g_consecutiveDropCount++;
            g_totalDropCount++;

            // Mark the start of this stall. Cleared as soon as a frame is
            // accepted, so the duration below always measures one uninterrupted
            // stall rather than an accumulation of unrelated bursts.
            if (g_stallStartTime == 0) {
                g_stallStartTime = now;
            }
            // An episode spans the whole black period including any resets, so
            // it starts with the first stall and is only cleared on recovery.
            if (g_episodeStartTime == 0) {
                g_episodeStartTime = now;
                g_episodeDropCount = 0;
                g_episodeResetCount = 0;
            }
            g_episodeDropCount++;
            CFAbsoluteTime stalledFor = now - g_stallStartTime;

            // Tier 1 diagnostics. Throttled to every 10th consecutive drop:
            // this runs on the decode thread at frame rate, so an unthrottled
            // NSLog here would both flood the log and cost real time in the
            // frame path. The first drop is always logged so the start of an
            // episode is visible.
            if (g_consecutiveDropCount == 1 || g_consecutiveDropCount % 10 == 0) {
                NSLog(@"⚠️ [StallRecovery] Tier1 drop: consecutive=%d episode=%d "
                      @"total=%d stalled=%.2fs (threshold %.1fs)",
                      g_consecutiveDropCount, g_episodeDropCount, g_totalDropCount,
                      stalledFor, kStallBeforeRecoverySeconds);
            }

            // Only a sustained stall justifies restarting the encoder.
            if (stalledFor >= kStallBeforeRecoverySeconds &&
                now - g_lastRecoveryTime > kRecoveryCooldownSeconds) {
                // Ask the limiter up-front whether this reset can actually go
                // through, so a refusal is visible instead of silent. This only
                // reads the limiter state; ScrcpyTryResetVideo() below still
                // makes the real decision.
                const char *blockReason = "ready";
                NSTimeInterval blockedFor = ScrcpyResetVideoBlockedFor(&blockReason);

                g_episodeResetCount++;
                NSLog(@"🔄 [StallRecovery] Tier2 escalate: stalled=%.2fs "
                      @"episode=%.2fs drops=%d resets=%d -> flush + reset",
                      stalledFor, now - g_episodeStartTime, g_episodeDropCount,
                      g_episodeResetCount);

                // If the limiter will refuse this reset, say so and say for how
                // long: that wait is exactly how much longer the picture stays
                // black, which is the number to compare against the reported
                // "~5 seconds".
                if (blockedFor > 0) {
                    NSLog(@"⏳ [StallRecovery] Reset blocked by %s, ~%.1fs to wait "
                          @"— picture stays black until then",
                          blockReason, blockedFor);
                }

                [displayLayer flush];
                ScrcpyTryResetVideo();
                g_lastRecoveryTime = now;
                g_consecutiveDropCount = 0;
                // Restart the stall clock so the next escalation is judged from
                // this recovery, not from the original stall — otherwise every
                // later frame would still read as "stalled >= threshold" and
                // fire a reset on each cooldown expiry.
                g_stallStartTime = now;
            }
            return;  // Skip this frame
        }

        // The queue accepted a frame: this stall (if any) is over.
        if (g_episodeStartTime != 0) {
            NSLog(@"✅ [StallRecovery] recovered after %.2fs "
                  @"(dropped %d frames, %d reset(s))",
                  CFAbsoluteTimeGetCurrent() - g_episodeStartTime,
                  g_episodeDropCount, g_episodeResetCount);
            g_episodeStartTime = 0;
            g_episodeDropCount = 0;
            g_episodeResetCount = 0;
        }
        g_consecutiveDropCount = 0;
        g_stallStartTime = 0;

        // Create sample buffer for rendering
        CMSampleTimingInfo timing = {kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid};
        CMVideoFormatDescriptionRef videoInfo = NULL;
        OSStatus result = CMVideoFormatDescriptionCreateForImageBuffer(NULL, pixelBuffer, &videoInfo);

        if (result != noErr || videoInfo == NULL) {
            NSLog(@"❌ [Render] Failed to create video format description: %d", (int)result);
            return;
        }

        CMSampleBufferRef sampleBuffer = NULL;
        result = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, pixelBuffer, true, NULL, NULL, videoInfo, &timing, &sampleBuffer);

        if (sampleBuffer == NULL) {
            CFRelease(videoInfo);
            return;
        }

        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, YES);
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);

        // Render the sample buffer
        if (@available(iOS 17.0, *)) {
            [displayLayer.sampleBufferRenderer enqueueSampleBuffer:sampleBuffer];
        } else {
            [displayLayer enqueueSampleBuffer:sampleBuffer];
        }

        // Post-render check: handle any failure that occurred during enqueue
        if (displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            NSLog(@"⚠️ [Render] Render failed after enqueue, flushing");
            [displayLayer flush];
        } else if (!atomic_exchange(&g_hasNotifiedFirstFrameAppeared, YES)) {
            // Notify the SwiftUI host as soon as the first real remote video frame is rendered
            // so the underlying ConnectionStatusView dismisses immediately.
            ScrcpyUpdateStatus(ScrcpyStatusSDLWindowAppeared, "First frame rendered");
        }

        CFRelease(videoInfo);
        CFRelease(sampleBuffer);
    }
}

AVFrame * ScrcpyHandleFrame(AVFrame *frame) {
    if (!frame) {
        return frame;
    }
    
    // Get CVImageBufferRef
    CVPixelBufferRef pixelBuffer = (CVPixelBufferRef)frame->data[3];
    if (!pixelBuffer) {
        return frame;
    }
   
    if (ScrcpyEnableHardwareDecoding() == ScrcpyHardwareDecodingLayerRender) {
        RenderPixelBufferFrame(pixelBuffer);
        return frame;
    }
    
    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

    // Set frame format to YUV420P
    frame->format = AV_PIX_FMT_YUV420P;
    
    uint8_t* y_plane = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
    int y_stride = (int)CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
    
    uint8_t* uv_plane = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
    int uv_stride = (int)CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    
    static uint8_t* u_plane = NULL;
    if (!u_plane) u_plane = (uint8_t*)malloc((frame->width * frame->height) / 4);
    static uint8_t* v_plane = NULL;
    if (!v_plane) v_plane = (uint8_t*)malloc((frame->width * frame->height) / 4);

    if (!u_plane || !v_plane) {
        if (u_plane) free(u_plane);
        if (v_plane) free(v_plane);
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        return frame;
    }
    
    for (int i = 0; i < frame->height/2; i++) {
        for (int j = 0; j < frame->width/2; j++) {
            u_plane[i * (frame->width/2) + j] = uv_plane[i * uv_stride + j * 2];
            v_plane[i * (frame->width/2) + j] = uv_plane[i * uv_stride + j * 2 + 1];
        }
    }

    // Update to frame
    frame->data[0] = y_plane;
    frame->data[1] = u_plane;
    frame->data[2] = v_plane;
    frame->linesize[0] = y_stride;
    frame->linesize[1] = frame->width / 2;
    frame->linesize[2] = frame->width / 2;
    
    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

    // Release frame->data[3] to prevent memory leak
    frame->data[3] = NULL;

    return frame;
}
