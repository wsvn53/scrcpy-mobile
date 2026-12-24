//
//  ScrcpyMenuView.m
//  Scrcpy Remote
//
//  Core implementation of ScrcpyMenuView
//

#import "ScrcpyMenuView.h"
#import "ScrcpyMenuView+Private.h"
#import "ScrcpyMenuView+VNCGestures.h"
#import "ScrcpyMenuView+Actions.h"
#import "ScrcpyMenuView+FileTransfer.h"
#import "Scrcpy_Remote-Swift.h"
#import "ScrcpyMenuMaskView.h"
#import "ScrcpyConstants.h"
#import <SDL3/SDL_system.h>
#import <SDL3/SDL_mouse.h>
#import "ScrcpyADBClient.h"
#import "ScrcpyVNCClient.h"
#import "ScrcpyRuntime.h"

// Capsule View Constants
static const CGFloat kCapsuleWidth = 55.0f;
static const CGFloat kCapsuleHeight = 26.0f;
static const CGFloat kCapsuleCornerRadius = 13.0f;
static const CGFloat kCapsuleHandleIconWidth = 31.0f;
static const CGFloat kCapsuleHandleIconHeight = 20.0f;
static const CGFloat kCapsuleHandleIconX = 12.0f;
static const CGFloat kCapsuleHandleIconY = 3.0f;

// Capsule Alpha Values
static const CGFloat kCapsuleAlphaIdle = 0.3f;
static const CGFloat kCapsuleAlphaNormal = 0.8f;
static const CGFloat kCapsuleAlphaExpanded = 0.8f;

// Menu View Constants
static const CGFloat kMenuHeight = 60.0f;
static const CGFloat kMenuCornerRadius = 30.0f;
static const CGFloat kMenuHorizontalPadding = 5.0f;
static const CGFloat kMenuVerticalSpacing = 10.0f;

// Button Constants
static const CGFloat kButtonWidth = 60.0f;
static const CGFloat kButtonHeight = 60.0f;
static const CGFloat kButtonSpacing = 0.0f;

// Animation Constants
static const CGFloat kAnimationDuration = 0.15f;
static const CGFloat kMenuAnimationDuration = 0.25f;
static const CGFloat kMenuAnimationDelay = 0.0f;
static const CGFloat kMenuAnimationSpringDamping = 0.6f;
static const CGFloat kMenuAnimationSpringVelocity = 0.5f;
static const CGFloat kFadeTimerInterval = 3.0f;

// Position Constants
static const CGFloat kDefaultPositionRatioX = 0.8f;
static const CGFloat kDefaultPositionRatioY = 0.8f;

// Dynamic Island avoidance constants
static const CGFloat kDynamicIslandWidth = 100.0f;

@interface ScrcpyMenuView () <ScrcpyMenuMaskViewDelegate, ScrcpyMenuViewDelegate>

@property (nonatomic, strong) ScrcpyMenuMaskView *maskView;

@end

@implementation ScrcpyMenuView

#pragma mark - Initialization

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _isExpanded = NO;
        _currentDeviceType = ScrcpyDeviceTypeADB;
        _currentZoomScale = 1.0;
        _gestureStartZoomScale = 1.0;
        _dragStartLocation = CGPointZero;
        _currentDragOffset = CGPointZero;
        _totalDragOffset = CGPointZero;

        LOG_POSITION(@"Initializing menu view with frame: (%.1f, %.1f, %.1f, %.1f)",
                     frame.origin.x, frame.origin.y, frame.size.width, frame.size.height);

        self.userInteractionEnabled = YES;

        // Load saved position ratio or use default
        _positionRatio = [self loadPositionRatio];
        LOG_POSITION(@"Loaded position ratio: (%.3f, %.3f)", _positionRatio.x, _positionRatio.y);

        [self setupViews];
        [self setupGestures];
        [self startFadeTimer];

        // Set initial frame size based on capsule dimensions
        self.frame = CGRectMake(0, 0, kCapsuleWidth, kCapsuleHeight);

        // Initialize gesture states
        self.isDragging = NO;
        self.isScrolling = NO;
        self.currentZoomScale = 1.0;
        self.currentDragOffset = CGPointZero;
        self.totalDragOffset = CGPointZero;

        // Register for orientation change notifications
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(orientationDidChange:)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleRemoteCameraStateChanged:)
                                                     name:kNotificationRemoteCameraStateChanged
                                                   object:nil];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleNavBarStyleChanged:)
                                                     name:kNotificationNavBarStyleChanged
                                                   object:nil];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleLiveTelemetryPreferenceChanged:)
                                                     name:@"ScrcpyLiveTelemetryPreferenceChangedNotification"
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopTelemetryMonitoring];
    [self.telemetryHeaderView removeFromSuperview];

    // Clean up gestures
    [self removePinchGesture];
    [self removeDragGesture];
    [self removeTapGesture];
}

- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    if (!newSuperview) {
        [self stopTelemetryMonitoring];
        [self.telemetryHeaderView removeFromSuperview];
    }
}

- (void)orientationDidChange:(NSNotification *)notification {
    LOG_POSITION(@"Device orientation changed, updating layout");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self updateLayout];
    });
}

#pragma mark - Position Management

- (CGPoint)loadPositionRatio {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    CGFloat savedRatioX = [defaults floatForKey:kUserDefaultsPositionRatioX];
    CGFloat savedRatioY = [defaults floatForKey:kUserDefaultsPositionRatioY];

    if (savedRatioX >= -1 && savedRatioX <= 1 && savedRatioY >= -1 && savedRatioY <= 1) {
        if (savedRatioX == 0 && savedRatioY == 0) {
            LOG_POSITION(@"No saved position, using default (%.3f, %.3f)", kDefaultPositionRatioX, kDefaultPositionRatioY);
            return CGPointMake(kDefaultPositionRatioX, kDefaultPositionRatioY);
        }
        LOG_POSITION(@"Using saved position ratio");
        return CGPointMake(savedRatioX, savedRatioY);
    } else {
        LOG_POSITION(@"Invalid saved position, using default (%.3f, %.3f)", kDefaultPositionRatioX, kDefaultPositionRatioY);
        return CGPointMake(kDefaultPositionRatioX, kDefaultPositionRatioY);
    }
}

- (void)savePositionRatio:(CGPoint)ratio {
    LOG_POSITION(@"Saving position ratio: (%.3f, %.3f)", ratio.x, ratio.y);
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setFloat:ratio.x forKey:kUserDefaultsPositionRatioX];
    [defaults setFloat:ratio.y forKey:kUserDefaultsPositionRatioY];
    [defaults synchronize];
}

- (void)updatePositionFromRatio {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    LOG_POSITION(@"updatePositionFromRatio called - Current ratio: (%.3f, %.3f)",
                 self.positionRatio.x, self.positionRatio.y);

    CGRect screenBounds = window.bounds;
    CGFloat screenWidth = screenBounds.size.width;
    CGFloat screenHeight = screenBounds.size.height;

    LOG_POSITION(@"Screen size: %.1f x %.1f", screenWidth, screenHeight);

    // Calculate screen center
    CGFloat screenCenterX = screenWidth / 2.0;
    CGFloat screenCenterY = screenHeight / 2.0;

    // Calculate reachable boundaries
    CGFloat minFrameX = 0;
    CGFloat maxFrameX = screenWidth - self.frame.size.width;
    CGFloat minFrameY = 0;
    CGFloat maxFrameY = screenHeight - self.frame.size.height;

    // Calculate the reachable center positions
    CGFloat minCenterX = minFrameX + self.frame.size.width / 2.0;
    CGFloat maxCenterX = maxFrameX + self.frame.size.width / 2.0;
    CGFloat minCenterY = minFrameY + self.frame.size.height / 2.0;
    CGFloat maxCenterY = maxFrameY + self.frame.size.height / 2.0;

    // Calculate maximum offsets from center
    CGFloat maxOffsetX = MAX(fabs(minCenterX - screenCenterX), fabs(maxCenterX - screenCenterX));
    CGFloat maxOffsetY = MAX(fabs(minCenterY - screenCenterY), fabs(maxCenterY - screenCenterY));

    LOG_POSITION(@"Screen center: (%.1f, %.1f), Max offsets: (%.1f, %.1f)",
                 screenCenterX, screenCenterY, maxOffsetX, maxOffsetY);

    // Calculate capsule center position using center-relative ratio
    CGFloat capsuleCenterX = screenCenterX + (maxOffsetX * self.positionRatio.x);
    CGFloat capsuleCenterY = screenCenterY + (maxOffsetY * self.positionRatio.y);

    LOG_POSITION(@"Target capsule center: (%.1f, %.1f)", capsuleCenterX, capsuleCenterY);

    // Convert center position to top-left corner position
    CGFloat x = capsuleCenterX - self.frame.size.width / 2.0;
    CGFloat y = capsuleCenterY - self.frame.size.height / 2.0;

    // Ensure position is within safe area bounds (supports iPhone Dynamic Island & iPad Split View / Stage Manager)
    UIEdgeInsets safeInsets = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safeInsets = window.safeAreaInsets;
    }
    CGRect proposedCapsuleFrame = CGRectMake(x, y, self.frame.size.width, self.frame.size.height);
    CGRect clampedCapsuleFrame = [ScrcpyIPadLayoutBridge clampedRect:proposedCapsuleFrame
                                                        withinBounds:screenBounds
                                                      safeAreaInsets:safeInsets
                                                              margin:6.0f];

    // Update frame
    self.frame = clampedCapsuleFrame;

    // Check for Dynamic Island overlap and adjust if necessary
    if ([self doesCapsuleOverlapDynamicIsland:window]) {
        LOG_POSITION(@"Position overlaps with Dynamic Island, adjusting...");
        CGPoint adjustedPosition = [self adjustPositionToAvoidDynamicIsland:window];
        self.frame = CGRectMake(adjustedPosition.x, adjustedPosition.y, self.frame.size.width, self.frame.size.height);
        LOG_POSITION(@"Position adjusted to: (%.1f, %.1f)", adjustedPosition.x, adjustedPosition.y);
    }
}

- (void)updateRatioFromPosition {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    LOG_POSITION(@"updateRatioFromPosition called - Current frame: (%.1f, %.1f, %.1f, %.1f)",
                 self.frame.origin.x, self.frame.origin.y, self.frame.size.width, self.frame.size.height);

    CGRect screenBounds = window.bounds;
    CGFloat screenWidth = screenBounds.size.width;
    CGFloat screenHeight = screenBounds.size.height;

    // Calculate screen center
    CGFloat screenCenterX = screenWidth / 2.0;
    CGFloat screenCenterY = screenHeight / 2.0;

    // Calculate current capsule center
    CGFloat capsuleCenterX = self.frame.origin.x + self.frame.size.width / 2.0;
    CGFloat capsuleCenterY = self.frame.origin.y + self.frame.size.height / 2.0;

    // Calculate reachable boundaries
    CGFloat minFrameX = 0;
    CGFloat maxFrameX = screenWidth - self.frame.size.width;
    CGFloat minFrameY = 0;
    CGFloat maxFrameY = screenHeight - self.frame.size.height;

    // Calculate the reachable center positions
    CGFloat minCenterX = minFrameX + self.frame.size.width / 2.0;
    CGFloat maxCenterX = maxFrameX + self.frame.size.width / 2.0;
    CGFloat minCenterY = minFrameY + self.frame.size.height / 2.0;
    CGFloat maxCenterY = maxFrameY + self.frame.size.height / 2.0;

    // Calculate maximum offsets from center
    CGFloat maxOffsetX = MAX(fabs(minCenterX - screenCenterX), fabs(maxCenterX - screenCenterX));
    CGFloat maxOffsetY = MAX(fabs(minCenterY - screenCenterY), fabs(maxCenterY - screenCenterY));

    LOG_POSITION(@"Screen center: (%.1f, %.1f), Capsule center: (%.1f, %.1f)", screenCenterX, screenCenterY, capsuleCenterX, capsuleCenterY);
    LOG_POSITION(@"Reachable center range - X: [%.1f, %.1f], Y: [%.1f, %.1f]", minCenterX, maxCenterX, minCenterY, maxCenterY);
    LOG_POSITION(@"Max offsets: (%.1f, %.1f)", maxOffsetX, maxOffsetY);

    // Calculate center-relative ratio
    CGFloat ratioX = 0;
    CGFloat ratioY = 0;

    if (maxOffsetX > 0) {
        ratioX = (capsuleCenterX - screenCenterX) / maxOffsetX;
        ratioX = MAX(-1, MIN(1, ratioX));
    }

    if (maxOffsetY > 0) {
        ratioY = (capsuleCenterY - screenCenterY) / maxOffsetY;
        ratioY = MAX(-1, MIN(1, ratioY));
    }

    LOG_POSITION(@"Calculated center-relative ratio: (%.3f, %.3f)", ratioX, ratioY);
    LOG_POSITION(@"Previous ratio was: (%.3f, %.3f)", self.positionRatio.x, self.positionRatio.y);

    // Store the center-relative ratio
    self.positionRatio = CGPointMake(ratioX, ratioY);
    [self savePositionRatio:self.positionRatio];

    LOG_POSITION(@"Stored new center-relative ratio: (%.3f, %.3f)", ratioX, ratioY);
}

#pragma mark - Setup Views

- (void)setupViews {
    // Capsule view (container)
    self.capsuleView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kCapsuleWidth, kCapsuleHeight)];
    self.capsuleView.clipsToBounds = YES;

    // Capsule background view (Liquid Glass on iOS 26+, dark frosted material fallback on earlier iOS)
    self.capsuleBackgroundView = [[UIView alloc] initWithFrame:self.capsuleView.bounds];
    self.capsuleBackgroundView.layer.cornerRadius = kCapsuleCornerRadius;
    self.capsuleBackgroundView.layer.cornerCurve = kCACornerCurveContinuous;
    self.capsuleBackgroundView.clipsToBounds = YES;

    UIVisualEffectView *capsuleEffectView = [self createAdaptiveGlassBackgroundViewWithFrame:self.capsuleBackgroundView.bounds
                                                                               cornerRadius:kCapsuleCornerRadius
                                                                                interactive:YES];
    [self.capsuleBackgroundView addSubview:capsuleEffectView];

    // Add handle icon to the capsule
    self.capsuleHandleIcon = [[UIImageView alloc] initWithFrame:CGRectMake(kCapsuleHandleIconX, kCapsuleHandleIconY, kCapsuleHandleIconWidth, kCapsuleHandleIconHeight)];
    self.capsuleHandleIcon.image = [UIImage systemImageNamed:kIconCapsuleHandle];
    self.capsuleHandleIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:1.0];
    self.capsuleHandleIcon.contentMode = UIViewContentModeScaleAspectFit;

    // Live telemetry elements inside collapsed capsule (ADB mirroring mode)
    self.capsuleStatusDot = [[UIView alloc] initWithFrame:CGRectMake(10, (kCapsuleHeight - 6) / 2.0, 6, 6)];
    self.capsuleStatusDot.layer.cornerRadius = 3;
    self.capsuleStatusDot.backgroundColor = [UIColor systemGreenColor];
    self.capsuleStatusDot.hidden = YES;

    self.capsuleTelemetryLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.capsuleTelemetryLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    self.capsuleTelemetryLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    self.capsuleTelemetryLabel.textAlignment = NSTextAlignmentLeft;
    self.capsuleTelemetryLabel.lineBreakMode = NSLineBreakByClipping;
    self.capsuleTelemetryLabel.hidden = YES;

    // Expanded telemetry pill rendered just above (or below) the expanded menu bar
    self.telemetryHeaderView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 260, 38)];
    self.telemetryHeaderView.layer.cornerRadius = 12;
    self.telemetryHeaderView.layer.cornerCurve = kCACornerCurveContinuous;
    self.telemetryHeaderView.clipsToBounds = YES;
    self.telemetryHeaderView.userInteractionEnabled = NO;
    self.telemetryHeaderView.hidden = YES;
    self.telemetryHeaderView.alpha = 0;

    UIVisualEffectView *telEffectView = [self createAdaptiveGlassBackgroundViewWithFrame:self.telemetryHeaderView.bounds
                                                                            cornerRadius:12
                                                                             interactive:NO];
    telEffectView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.telemetryHeaderView addSubview:telEffectView];

    self.telemetryHeaderLine1 = [[UILabel alloc] initWithFrame:CGRectMake(12, 4, 236, 15)];
    self.telemetryHeaderLine1.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
    self.telemetryHeaderLine1.textColor = [UIColor whiteColor];
    self.telemetryHeaderLine1.textAlignment = NSTextAlignmentCenter;
    self.telemetryHeaderLine1.adjustsFontSizeToFitWidth = YES;
    self.telemetryHeaderLine1.minimumScaleFactor = 0.78;
    self.telemetryHeaderLine1.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.telemetryHeaderView addSubview:self.telemetryHeaderLine1];

    self.telemetryHeaderLine2 = [[UILabel alloc] initWithFrame:CGRectMake(12, 19, 236, 14)];
    self.telemetryHeaderLine2.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightRegular];
    self.telemetryHeaderLine2.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
    self.telemetryHeaderLine2.textAlignment = NSTextAlignmentCenter;
    self.telemetryHeaderLine2.adjustsFontSizeToFitWidth = YES;
    self.telemetryHeaderLine2.minimumScaleFactor = 0.78;
    self.telemetryHeaderLine2.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.telemetryHeaderView addSubview:self.telemetryHeaderLine2];

    // Add subviews to capsule view
    [self.capsuleView addSubview:self.capsuleBackgroundView];
    [self.capsuleView addSubview:self.capsuleHandleIcon];
    [self.capsuleView addSubview:self.capsuleStatusDot];
    [self.capsuleView addSubview:self.capsuleTelemetryLabel];
    [ScrcpyIPadLayoutBridge installPointerHoverOn:self.capsuleView];
    [self addSubview:self.capsuleView];

    // Menu view (expanded state)
    UIWindow *window = [self activeWindow];
    self.activeWindow = window;

    CGFloat initialMenuWidth = 6 * kButtonWidth + 5 * kButtonSpacing + kMenuHorizontalPadding * 2;
    CGFloat maxAvailableWidth = window.bounds.size.width - (kMenuHorizontalPadding * 2);
    initialMenuWidth = MIN(initialMenuWidth, maxAvailableWidth);

    self.menuView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, initialMenuWidth, kMenuHeight)];
    self.menuView.layer.cornerRadius = kMenuCornerRadius;
    self.menuView.layer.cornerCurve = kCACornerCurveContinuous;
    self.menuView.clipsToBounds = YES;
    self.menuView.alpha = 0;
    self.menuView.hidden = YES;

    UIVisualEffectView *menuEffectView = [self createAdaptiveGlassBackgroundViewWithFrame:self.menuView.bounds
                                                                            cornerRadius:kMenuCornerRadius
                                                                             interactive:YES];
    [self.menuView insertSubview:menuEffectView atIndex:0];
    self.menuView.layer.masksToBounds = YES;

    // Create buttons with temporary positions and fixed logical identifiers
    CGRect tempButtonFrame = CGRectMake(0, 0, kButtonWidth, kButtonHeight);

    // Back button
    self.backButton = [self createButtonWithImage:[self.class navIconForButtonType:kButtonTypeBack style:[self currentNavBarIconStyle]]
                                 actionIdentifier:kButtonTypeBack
                                         position:tempButtonFrame];
    self.backButton.accessibilityLabel = NSLocalizedString(@"Back", nil);
    [self.menuView addSubview:self.backButton];

    // Home button
    self.homeButton = [self createButtonWithImage:[self.class navIconForButtonType:kButtonTypeHome style:[self currentNavBarIconStyle]]
                                 actionIdentifier:kButtonTypeHome
                                         position:tempButtonFrame];
    self.homeButton.accessibilityLabel = NSLocalizedString(@"Home", nil);
    [self.menuView addSubview:self.homeButton];

    // Switch button
    self.switchButton = [self createButtonWithImage:[self.class navIconForButtonType:kButtonTypeSwitch style:[self currentNavBarIconStyle]]
                                   actionIdentifier:kButtonTypeSwitch
                                           position:tempButtonFrame];
    self.switchButton.accessibilityLabel = NSLocalizedString(@"Recents", nil);
    [self.menuView addSubview:self.switchButton];

    // Keyboard button
    self.keyboardButton = [self createButtonWithIcon:kIconKeyboardButton actionIdentifier:kButtonTypeKeyboard position:tempButtonFrame];
    [self.menuView addSubview:self.keyboardButton];

    // Actions button
    self.actionsButton = [self createButtonWithIcon:kIconActionsButton actionIdentifier:kButtonTypeActions position:tempButtonFrame];
    self.actionsButton.accessibilityLabel = NSLocalizedString(@"Actions", nil);

    // Remove default button event handlers for Actions button
    [self.actionsButton removeTarget:self action:@selector(buttonTouchDown:) forControlEvents:UIControlEventTouchDown];
    [self.actionsButton removeTarget:self action:@selector(buttonTouchUpInside:) forControlEvents:UIControlEventTouchUpInside];
    [self.actionsButton removeTarget:self action:@selector(buttonTouchUpOutside:) forControlEvents:UIControlEventTouchUpOutside];
    [self.actionsButton removeTarget:self action:@selector(buttonTouchCancel:) forControlEvents:UIControlEventTouchCancel];

    // Add TapGesture to Actions button
    UITapGestureRecognizer *actionsTapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(actionsButtonTappedViaGesture:)];
    actionsTapGesture.numberOfTapsRequired = 1;
    actionsTapGesture.cancelsTouchesInView = YES;
    [self.actionsButton addGestureRecognizer:actionsTapGesture];
    NSLog(@"🎯 [ScrcpyMenuView] Added TapGesture to Actions button");

    [self.menuView addSubview:self.actionsButton];

    // Hardware Keys button (ADB only; single collapsed button that expands secondary keypad)
    UIImage *hwIcon = [UIImage systemImageNamed:kIconHardwareKeysButton] ?: [UIImage systemImageNamed:@"dpad.fill"];
    self.hardwareKeysButton = [self createButtonWithImage:hwIcon actionIdentifier:kButtonTypeHardwareKeys position:tempButtonFrame];
    self.hardwareKeysButton.accessibilityLabel = NSLocalizedString(@"Hardware Keys", nil);
    [self.menuView addSubview:self.hardwareKeysButton];

    // Screenshot button (ADB device-side screenshot saved to Android Photos; VNC shows clear notice)
    UIImage *screenshotIcon = [UIImage systemImageNamed:kIconScreenshotButton] ?: [UIImage systemImageNamed:@"camera.metering.center.weighted"];
    self.screenshotButton = [self createButtonWithImage:screenshotIcon actionIdentifier:kButtonTypeScreenshot position:tempButtonFrame];
    self.screenshotButton.accessibilityLabel = NSLocalizedString(@"Device Screenshot", nil);
    [self.menuView addSubview:self.screenshotButton];

    // Rotate Screen button (ADB only; rotates main display or swaps virtual display orientation)
    UIImage *rotateIcon = [UIImage systemImageNamed:kIconRotateButton] ?: [UIImage systemImageNamed:@"rectangle.portrait.rotate"];
    self.rotateButton = [self createButtonWithImage:rotateIcon actionIdentifier:kButtonTypeRotate position:tempButtonFrame];
    self.rotateButton.accessibilityLabel = NSLocalizedString(@"Rotate Screen", nil);
    [self.menuView addSubview:self.rotateButton];

    // Remote Apps & Virtual Desktop Controls button (ADB only)
    UIImage *appsIcon = [UIImage systemImageNamed:kIconAppsButton] ?: [UIImage systemImageNamed:@"square.grid.2x2"];
    self.appsButton = [self createButtonWithImage:appsIcon actionIdentifier:kButtonTypeApps position:tempButtonFrame];
    self.appsButton.accessibilityLabel = NSLocalizedString(@"Remote Apps", nil);
    [self.menuView addSubview:self.appsButton];

    // Remote Camera button (ADB only)
    self.cameraButton = [self createButtonWithIcon:kIconCameraButton actionIdentifier:kButtonTypeCamera position:tempButtonFrame];
    self.cameraButton.accessibilityLabel = NSLocalizedString(@"Remote Camera", nil);
    [self.menuView addSubview:self.cameraButton];
    [self updateCameraButtonAppearance:[[RemoteCameraOverlayController shared] isActive]];

    // Clipboard Sync button (VNC only)
    self.clipboardSyncButton = [self createButtonWithIcon:kIconClipboardSyncButton actionIdentifier:kButtonTypeClipboardSync position:tempButtonFrame];
    self.clipboardSyncButton.accessibilityLabel = NSLocalizedString(@"Sync Clipboard", nil);
    [self.menuView addSubview:self.clipboardSyncButton];

    // Disconnect button
    self.disconnectButton = [self createButtonWithIcon:kIconDisconnectButton actionIdentifier:kButtonTypeDisconnect position:tempButtonFrame];
    self.disconnectButton.accessibilityLabel = NSLocalizedString(@"Disconnect", nil);
    [self.menuView addSubview:self.disconnectButton];
}

- (UIVisualEffectView *)createAdaptiveGlassBackgroundViewWithFrame:(CGRect)frame
                                                      cornerRadius:(CGFloat)cornerRadius
                                                       interactive:(BOOL)interactive {
    UIVisualEffect *effect = nil;
    if (@available(iOS 26.0, *)) {
        UIGlassEffect *glass = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
        glass.interactive = interactive;
        glass.tintColor = [UIColor colorWithWhite:0.08 alpha:0.42];
        effect = glass;
    } else {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    }

    UIVisualEffectView *effectView = [[UIVisualEffectView alloc] initWithEffect:effect];
    effectView.frame = frame;
    effectView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    effectView.userInteractionEnabled = NO;
    effectView.layer.cornerRadius = cornerRadius;
    effectView.layer.cornerCurve = kCACornerCurveContinuous;
    effectView.clipsToBounds = YES;
    if (@available(iOS 26.0, *)) {
        // Liquid Glass renders its own specular edge rim
    } else {
        effectView.layer.borderWidth = 0.6;
        effectView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    }
    return effectView;
}

- (UIButton *)createButtonWithIcon:(NSString *)iconName actionIdentifier:(NSString *)actionIdentifier position:(CGRect)frame {
    UIImage *icon = [UIImage systemImageNamed:iconName];
    return [self createButtonWithImage:icon actionIdentifier:actionIdentifier position:frame];
}

- (UIButton *)createButtonWithImage:(nullable UIImage *)icon actionIdentifier:(NSString *)actionIdentifier position:(CGRect)frame {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = frame;

    [button setImage:icon forState:UIControlStateNormal];
    button.tintColor = [UIColor whiteColor];
    button.exclusiveTouch = YES;

    [button addTarget:self action:@selector(buttonTouchDown:) forControlEvents:UIControlEventTouchDown];
    [button addTarget:self action:@selector(buttonTouchUpInside:) forControlEvents:UIControlEventTouchUpInside];
    [button addTarget:self action:@selector(buttonTouchUpOutside:) forControlEvents:UIControlEventTouchUpOutside];
    [button addTarget:self action:@selector(buttonTouchCancel:) forControlEvents:UIControlEventTouchCancel];

    // Logical action identifier is invariant across icon style and button order changes.
    button.accessibilityIdentifier = actionIdentifier;

    // Enable iPadOS trackpad/mouse pointer hover highlight
    [ScrcpyIPadLayoutBridge installPointerHoverOn:button];

    return button;
}

#pragma mark - Navigation Bar Style & Order

+ (UIImage *)classicNavIconForButtonType:(NSString *)buttonType {
    const CGSize canvasSize = CGSizeMake(22.0, 22.0);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:canvasSize format:format];

    UIImage *rawImage = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull rendererContext) {
        CGContextRef ctx = rendererContext.CGContext;
        CGContextSetLineWidth(ctx, 2.0);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        [[UIColor whiteColor] setStroke];

        if ([buttonType isEqualToString:kButtonTypeBack]) {
            UIBezierPath *triangle = [UIBezierPath bezierPath];
            triangle.lineWidth = 2.0;
            triangle.lineCapStyle = kCGLineCapRound;
            triangle.lineJoinStyle = kCGLineJoinRound;
            [triangle moveToPoint:CGPointMake(4.5, 11.0)];
            [triangle addLineToPoint:CGPointMake(16.5, 4.2)];
            [triangle addLineToPoint:CGPointMake(16.5, 17.8)];
            [triangle closePath];
            [triangle stroke];
        } else if ([buttonType isEqualToString:kButtonTypeHome]) {
            UIBezierPath *circle = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(4.5, 4.5, 13.0, 13.0)];
            circle.lineWidth = 2.0;
            [circle stroke];
        } else if ([buttonType isEqualToString:kButtonTypeSwitch]) {
            UIBezierPath *square = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(4.5, 4.5, 13.0, 13.0) cornerRadius:2.5];
            square.lineWidth = 2.0;
            square.lineJoinStyle = kCGLineJoinRound;
            [square stroke];
        }
    }];

    return [rawImage imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

+ (UIImage *)navIconForButtonType:(NSString *)buttonType style:(nullable NSString *)style {
    if ([style isEqualToString:kNavBarIconStyleOriginal]) {
        if ([buttonType isEqualToString:kButtonTypeBack]) {
            return [UIImage systemImageNamed:kIconBackButton];
        } else if ([buttonType isEqualToString:kButtonTypeHome]) {
            return [UIImage systemImageNamed:kIconHomeButton];
        } else if ([buttonType isEqualToString:kButtonTypeSwitch]) {
            return [UIImage systemImageNamed:kIconSwitchButton];
        }
    }
    return [self classicNavIconForButtonType:buttonType];
}

+ (NSArray<NSString *> *)orderedNavButtonTypesForOrder:(nullable NSString *)order {
    if ([order isEqualToString:kNavBarButtonOrderBackRight]) {
        return @[kButtonTypeSwitch, kButtonTypeHome, kButtonTypeBack];
    }
    return @[kButtonTypeBack, kButtonTypeHome, kButtonTypeSwitch];
}

- (NSString *)currentNavBarIconStyle {
    NSString *stored = [[NSUserDefaults standardUserDefaults] stringForKey:kUserDefaultsNavBarIconStyle];
    if ([stored isEqualToString:kNavBarIconStyleOriginal]) {
        return kNavBarIconStyleOriginal;
    }
    return kNavBarIconStyleClassic;
}

- (NSString *)currentNavBarButtonOrder {
    NSString *stored = [[NSUserDefaults standardUserDefaults] stringForKey:kUserDefaultsNavBarButtonOrder];
    if ([stored isEqualToString:kNavBarButtonOrderBackRight]) {
        return kNavBarButtonOrderBackRight;
    }
    return kNavBarButtonOrderBackLeft;
}

- (void)handleNavBarStyleChanged:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshNavBarAppearanceAndOrder];
    });
}

- (void)refreshNavBarAppearanceAndOrder {
    NSString *style = [self currentNavBarIconStyle];
    [self.backButton setImage:[self.class navIconForButtonType:kButtonTypeBack style:style] forState:UIControlStateNormal];
    [self.homeButton setImage:[self.class navIconForButtonType:kButtonTypeHome style:style] forState:UIControlStateNormal];
    [self.switchButton setImage:[self.class navIconForButtonType:kButtonTypeSwitch style:style] forState:UIControlStateNormal];

    // Ensure logical identifiers remain unchanged
    self.backButton.accessibilityIdentifier = kButtonTypeBack;
    self.homeButton.accessibilityIdentifier = kButtonTypeHome;
    self.switchButton.accessibilityIdentifier = kButtonTypeSwitch;

    [self updateButtonLayout];
    [self updateTelemetryMonitoringState];
}

#pragma mark - Setup Gestures

- (void)setupGestures {
    UITapGestureRecognizer *tapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
    tapGesture.cancelsTouchesInView = YES;
    tapGesture.delaysTouchesEnded = YES;
    [self.capsuleView addGestureRecognizer:tapGesture];

    UIPanGestureRecognizer *panGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    panGesture.cancelsTouchesInView = YES;
    panGesture.delaysTouchesEnded = YES;
    [self.capsuleView addGestureRecognizer:panGesture];

    UITapGestureRecognizer *dismissTapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDismissTap:)];
    dismissTapGesture.cancelsTouchesInView = YES;
    [[self activeWindow] addGestureRecognizer:dismissTapGesture];
}

- (void)handleTap:(UITapGestureRecognizer *)gesture {
    [self toggleMenuExpansion];
}

- (void)handleDismissTap:(UITapGestureRecognizer *)gesture {
    if (self.isExpanded) {
        UIWindow *window = [self activeWindow];
        CGPoint locationInWindow = [gesture locationInView:window];
        if (self.hardwareKeyPanelView && !self.hardwareKeyPanelView.hidden && self.hardwareKeyPanelView.superview) {
            if (CGRectContainsPoint(self.hardwareKeyPanelView.frame, locationInWindow)) {
                return;
            }
            if (!CGRectContainsPoint(self.menuView.frame, locationInWindow)) {
                [self hideHardwareKeyPanelAnimated:YES];
                return;
            }
        }
        CGPoint location = [gesture locationInView:self.window];
        if (![self.menuView pointInside:[self.menuView convertPoint:location fromView:self] withEvent:nil] &&
            ![self.capsuleView pointInside:[self.capsuleView convertPoint:location fromView:self] withEvent:nil]) {
            SDL_StopTextInput(SDL_GetKeyboardFocus());
            [self toggleMenuExpansion];
        }
    }
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    self.capsuleBackgroundView.alpha = kCapsuleAlphaNormal;

    UIView *referenceView = self.superview;
    if (!referenceView) {
        referenceView = [self activeWindow];
    }

    CGPoint translation = [gesture translationInView:referenceView];

    if (gesture.state == UIGestureRecognizerStateBegan) {
        LOG_POSITION(@"Pan gesture began at position: (%.1f, %.1f)", self.frame.origin.x, self.frame.origin.y);
        LOG_POSITION(@"Current ratio: (%.3f, %.3f)", self.positionRatio.x, self.positionRatio.y);
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        CGFloat newX = self.frame.origin.x + translation.x;
        CGFloat newY = self.frame.origin.y + translation.y;

        self.frame = CGRectMake(newX, newY, self.frame.size.width, self.frame.size.height);
        [gesture setTranslation:CGPointZero inView:referenceView];

        if (self.isExpanded) {
            [self updateMenuPosition];
        }

        LOG_POSITION(@"Dragging to position: (%.1f, %.1f)", newX, newY);
    } else if (gesture.state == UIGestureRecognizerStateEnded) {
        LOG_POSITION(@"Pan gesture ended, saving position");

        UIWindow *window = [self activeWindow];
        if (window && [self doesCapsuleOverlapDynamicIsland:window]) {
            LOG_POSITION(@"Dragged position overlaps with Dynamic Island, adjusting...");
            CGPoint adjustedPosition = [self adjustPositionToAvoidDynamicIsland:window];

            [UIView animateWithDuration:0.3 animations:^{
                self.frame = CGRectMake(adjustedPosition.x, adjustedPosition.y, self.frame.size.width, self.frame.size.height);
            }];

            LOG_POSITION(@"Position adjusted to: (%.1f, %.1f)", adjustedPosition.x, adjustedPosition.y);
        }

        [self updateRatioFromPosition];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!self.isExpanded) {
                [UIView animateWithDuration:0.15 animations:^{
                    self.capsuleBackgroundView.alpha = kCapsuleAlphaIdle;
                }];
            }
        });
    }
}

#pragma mark - Menu Expansion

- (void)toggleMenuExpansion {
    if (self.isExpanded) {
        [self hideHardwareKeyPanelAnimated:YES];
        [UIView animateWithDuration:kAnimationDuration animations:^{
            self.menuView.alpha = 0;
            self.menuView.transform = CGAffineTransformMakeScale(0.5, 0.5);
            self.telemetryHeaderView.alpha = 0;
            self.capsuleBackgroundView.alpha = self.capsuleTelemetryLabel.hidden ? kCapsuleAlphaIdle : 0.65f;
        } completion:^(BOOL finished) {
            self.menuView.hidden = YES;
            self.menuView.transform = CGAffineTransformIdentity;
            [self.menuView removeFromSuperview];
            self.telemetryHeaderView.hidden = YES;
            [self.telemetryHeaderView removeFromSuperview];
        }];

        [self.maskView hide];
    } else {
        [self updateMenuPosition];
        [self updateButtonLayout];
        self.menuView.hidden = NO;
        self.menuView.alpha = 0;
        self.menuView.transform = CGAffineTransformMakeScale(0.5, 0.5);

        BOOL showHeader = [self shouldShowExpandedTelemetryHeader];
        self.telemetryHeaderView.hidden = !showHeader;
        self.telemetryHeaderView.alpha = 0;

        UIWindow *window = [self activeWindow];
        if (!self.maskView && window) {
            self.maskView = [[ScrcpyMenuMaskView alloc] initWithFrame:window.bounds];
            self.maskView.delegate = self;
        } else if (self.maskView && window) {
            self.maskView.frame = window.bounds;
        }

        if (window) {
            [self.maskView showInView:window];
            [window addSubview:self.menuView];
            if (showHeader) {
                [window addSubview:self.telemetryHeaderView];
                [self updateTelemetryHeaderPosition];
            }
        }

        [UIView animateWithDuration:kMenuAnimationDuration
                              delay:kMenuAnimationDelay
             usingSpringWithDamping:kMenuAnimationSpringDamping
              initialSpringVelocity:kMenuAnimationSpringVelocity
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self.menuView.alpha = 1.0;
            self.menuView.transform = CGAffineTransformIdentity;
            if (showHeader) {
                self.telemetryHeaderView.alpha = 1.0;
            }
            self.capsuleBackgroundView.alpha = kCapsuleAlphaExpanded;
        } completion:nil];
    }

    self.isExpanded = !self.isExpanded;
}

- (void)updateMenuPosition {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    CGRect screenBounds = window.bounds;

    NSInteger visibleButtonCount = [self visibleButtonCount];
    CGFloat totalButtonsWidth = visibleButtonCount * kButtonWidth + (visibleButtonCount - 1) * kButtonSpacing;
    CGFloat menuWidth = totalButtonsWidth + kMenuHorizontalPadding * 2;

    BOOL isPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat maxMenuWidth = [ScrcpyIPadLayoutBridge maxMenuWidthForWindowWidth:screenBounds.size.width isPad:isPad];
    UIEdgeInsets safeInsets = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safeInsets = window.safeAreaInsets;
    }
    CGFloat availableWidth = screenBounds.size.width - MAX(safeInsets.left, kMenuHorizontalPadding) - MAX(safeInsets.right, kMenuHorizontalPadding);
    menuWidth = MIN(MIN(maxMenuWidth, availableWidth), menuWidth);

    CGFloat menuHeight = self.menuView.frame.size.height;

    CGRect capsuleFrameInWindow = [self.capsuleView convertRect:self.capsuleView.bounds toView:window];

    CGFloat spaceAbove = capsuleFrameInWindow.origin.y - safeInsets.top;
    CGFloat spaceBelow = (screenBounds.size.height - safeInsets.bottom) - (capsuleFrameInWindow.origin.y + capsuleFrameInWindow.size.height);

    CGFloat menuY;
    BOOL showAbove = (spaceAbove > spaceBelow) && (spaceAbove >= menuHeight + kMenuVerticalSpacing * 2);

    if (showAbove) {
        menuY = capsuleFrameInWindow.origin.y - menuHeight - kMenuVerticalSpacing;
    } else {
        menuY = capsuleFrameInWindow.origin.y + capsuleFrameInWindow.size.height + kMenuVerticalSpacing;
    }

    CGFloat menuX;
    CGFloat screenCenterX = screenBounds.size.width / 2.0f;
    CGFloat capsuleCenterX = CGRectGetMidX(capsuleFrameInWindow);

    if (menuWidth >= maxMenuWidth) {
        if (capsuleCenterX < screenCenterX) {
            menuX = capsuleFrameInWindow.origin.x;
        } else {
            menuX = capsuleFrameInWindow.origin.x + capsuleFrameInWindow.size.width - menuWidth;
        }
    } else {
        menuX = (screenBounds.size.width - menuWidth) / 2.0f;
    }

    CGRect clampedMenuRect = [ScrcpyIPadLayoutBridge clampedRect:CGRectMake(menuX, menuY, menuWidth, menuHeight)
                                                    withinBounds:screenBounds
                                                  safeAreaInsets:safeInsets
                                                          margin:kMenuHorizontalPadding];
    menuX = clampedMenuRect.origin.x;
    menuY = clampedMenuRect.origin.y;
    menuWidth = clampedMenuRect.size.width;

    CGRect dynamicIslandRect = [self getDynamicIslandRect:window];
    if (dynamicIslandRect.size.height > 0) {
        CGRect proposedMenuRect = CGRectMake(menuX, menuY, menuWidth, menuHeight);

        if (CGRectIntersectsRect(proposedMenuRect, dynamicIslandRect)) {
            LOG_POSITION(@"Menu would overlap with Dynamic Island, adjusting position");

            CGFloat dynamicIslandBottom = dynamicIslandRect.origin.y + dynamicIslandRect.size.height;
            menuY = MAX(menuY, dynamicIslandBottom + kMenuVerticalSpacing);
            menuY = MIN(menuY, screenBounds.size.height - menuHeight - kMenuHorizontalPadding);

            LOG_POSITION(@"Menu position adjusted to avoid Dynamic Island: Y = %.1f", menuY);
        }
    }

    self.menuView.frame = CGRectMake(menuX, menuY, menuWidth, menuHeight);

    if (self.menuView.layer.sublayers.count > 0 &&
        [self.menuView.layer.sublayers[0] isKindOfClass:[CAGradientLayer class]]) {
        ((CAGradientLayer *)self.menuView.layer.sublayers[0]).frame = self.menuView.bounds;
    }

    LOG_POSITION(@"🔧 updateMenuPosition completed, menu frame: (%.2f, %.2f, %.2f, %.2f)",
                 self.menuView.frame.origin.x, self.menuView.frame.origin.y,
                 self.menuView.frame.size.width, self.menuView.frame.size.height);

    if (!self.isUpdatingButtonLayout) {
        [self updateButtonLayout];
    }

    [self updateTelemetryHeaderPosition];
    [self updateHardwareKeyPanelPositionIfVisible];
}

#pragma mark - Live Stream Telemetry

- (void)handleLiveTelemetryPreferenceChanged:(NSNotification *)notification {
    [self updateTelemetryMonitoringState];
}

- (BOOL)shouldShowExpandedTelemetryHeader {
    return self.currentDeviceType == ScrcpyDeviceTypeADB &&
           [ScrcpyMainStreamTelemetryBridge isEnabled] &&
           self.telemetryHeaderLine1.text.length > 0;
}

- (void)updateTelemetryMonitoringState {
    BOOL shouldMonitor = (self.currentDeviceType == ScrcpyDeviceTypeADB) && [ScrcpyMainStreamTelemetryBridge isEnabled];
    if (shouldMonitor) {
        if (!self.telemetryTimer) {
            [[ScrcpyMainStreamTelemetryBridge shared] startRTTProbe];
            self.telemetryTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                   target:self
                                                                 selector:@selector(refreshLiveTelemetry)
                                                                 userInfo:nil
                                                                  repeats:YES];
        }
        [self refreshLiveTelemetry];
    } else {
        [self stopTelemetryMonitoring];
        [self applyCapsuleSize:CGSizeMake(kCapsuleWidth, kCapsuleHeight) showingTelemetry:NO text:nil];
        self.telemetryHeaderView.hidden = YES;
        [self.telemetryHeaderView removeFromSuperview];
    }
}

- (void)stopTelemetryMonitoring {
    if (self.telemetryTimer) {
        [self.telemetryTimer invalidate];
        self.telemetryTimer = nil;
    }
    [[ScrcpyMainStreamTelemetryBridge shared] stopRTTProbe];
}

- (void)applyCapsuleSize:(CGSize)targetSize showingTelemetry:(BOOL)showing text:(NSString *)text {
    BOOL sizeChanged = (fabs(self.frame.size.width - targetSize.width) > 1.0 ||
                        fabs(self.frame.size.height - targetSize.height) > 1.0);
    if (showing) {
        self.capsuleHandleIcon.hidden = YES;
        self.capsuleStatusDot.hidden = NO;
        self.capsuleTelemetryLabel.hidden = NO;
        self.capsuleTelemetryLabel.text = text;
        self.capsuleStatusDot.frame = CGRectMake(10.0, (targetSize.height - 6.0) / 2.0, 6.0, 6.0);
        self.capsuleTelemetryLabel.frame = CGRectMake(21.0, 0, MAX(0, targetSize.width - 31.0), targetSize.height);
        if (!self.isExpanded && self.capsuleBackgroundView.alpha < 0.6f) {
            self.capsuleBackgroundView.alpha = 0.65f;
        }
    } else {
        self.capsuleHandleIcon.hidden = NO;
        self.capsuleStatusDot.hidden = YES;
        self.capsuleTelemetryLabel.hidden = YES;
        self.capsuleTelemetryLabel.text = nil;
    }

    if (sizeChanged) {
        CGPoint oldCenter = self.center;
        CGRect newBounds = CGRectMake(0, 0, targetSize.width, targetSize.height);
        self.capsuleView.frame = newBounds;
        self.capsuleBackgroundView.frame = newBounds;
        for (UIView *sub in self.capsuleBackgroundView.subviews) {
            sub.frame = newBounds;
        }
        self.frame = CGRectMake(oldCenter.x - targetSize.width / 2.0,
                                oldCenter.y - targetSize.height / 2.0,
                                targetSize.width,
                                targetSize.height);
        [self updatePositionFromRatio];
    }
}

- (void)refreshLiveTelemetry {
    if (self.currentDeviceType != ScrcpyDeviceTypeADB || ![ScrcpyMainStreamTelemetryBridge isEnabled]) {
        return;
    }

    int width = 0, height = 0, dropped = 0;
    double fps = 0.0, bitrateKbps = 0.0, frameIntervalMs = 0.0, decodeLatencyMs = 0.0;
    uint64_t frameCount = 0;
    BOOL hasFrames = ScrcpyGetLiveStreamTelemetry(&width, &height, &fps, &bitrateKbps,
                                                  &frameIntervalMs, &decodeLatencyMs,
                                                  &dropped, &frameCount);
    double rttMs = [[ScrcpyMainStreamTelemetryBridge shared] currentRTTMs];

    if (!hasFrames && rttMs <= 0.0) {
        [self applyCapsuleSize:CGSizeMake(kCapsuleWidth, kCapsuleHeight) showingTelemetry:NO text:nil];
        return;
    }

    NSString *compact = [ScrcpyMainStreamTelemetryBridge formatCompactTextWithFps:fps
                                                                      bitrateKbps:bitrateKbps
                                                                            rttMs:rttMs
                                                                  decodeLatencyMs:decodeLatencyMs];
    NSDictionary *attrs = @{NSFontAttributeName: self.capsuleTelemetryLabel.font};
    CGFloat textWidth = ceil([compact sizeWithAttributes:attrs].width);
    CGFloat targetWidth = MIN(220.0, MAX(kCapsuleWidth, 21.0 + textWidth + 11.0));
    [self applyCapsuleSize:CGSizeMake(targetWidth, kCapsuleHeight) showingTelemetry:YES text:compact];

    self.capsuleStatusDot.backgroundColor = hasFrames ? [UIColor systemGreenColor] : [UIColor systemYellowColor];

    NSString *line1 = [ScrcpyMainStreamTelemetryBridge formatHeaderPrimaryWithWidth:width
                                                                             height:height
                                                                                fps:fps
                                                                        bitrateKbps:bitrateKbps
                                                                      droppedFrames:dropped];
    NSString *line2 = [ScrcpyMainStreamTelemetryBridge formatHeaderSecondaryWithDecodeLatencyMs:decodeLatencyMs
                                                                                frameIntervalMs:frameIntervalMs
                                                                                          rttMs:rttMs];
    self.telemetryHeaderLine1.text = line1;
    self.telemetryHeaderLine2.text = line2;
    self.telemetryHeaderLine2.hidden = (line2.length == 0);

    if (self.isExpanded) {
        UIWindow *window = [self activeWindow];
        if (window && !self.telemetryHeaderView.superview) {
            [window addSubview:self.telemetryHeaderView];
        }
        self.telemetryHeaderView.hidden = NO;
        self.telemetryHeaderView.alpha = 1.0;
        [self updateTelemetryHeaderPosition];
    }
}

- (void)updateTelemetryHeaderPosition {
    if (!self.telemetryHeaderView || self.telemetryHeaderView.hidden || !self.telemetryHeaderView.superview) {
        return;
    }
    UIWindow *window = [self activeWindow];
    if (!window) return;

    BOOL hasLine2 = !self.telemetryHeaderLine2.hidden && self.telemetryHeaderLine2.text.length > 0;
    CGFloat headerH = hasLine2 ? 38.0 : 24.0;
    CGFloat maxHeaderW = MIN(MAX(220.0, self.menuView.frame.size.width), window.bounds.size.width - 24.0);
    CGFloat headerW = MIN(320.0, maxHeaderW);

    CGRect menuFrame = self.menuView.frame;
    CGFloat x = CGRectGetMidX(menuFrame) - headerW / 2.0;
    UIEdgeInsets safeInsets = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safeInsets = window.safeAreaInsets;
    }
    CGFloat y = menuFrame.origin.y - headerH - 6.0;
    if (y < safeInsets.top + 6.0) {
        y = CGRectGetMaxY(menuFrame) + 6.0;
    }
    CGRect clamped = [ScrcpyIPadLayoutBridge clampedRect:CGRectMake(x, y, headerW, headerH)
                                            withinBounds:window.bounds
                                          safeAreaInsets:safeInsets
                                                  margin:8.0];
    self.telemetryHeaderView.frame = clamped;
    self.telemetryHeaderLine1.frame = CGRectMake(12, hasLine2 ? 4 : 4, clamped.size.width - 24, 15);
    self.telemetryHeaderLine2.frame = CGRectMake(12, 19, clamped.size.width - 24, 14);
}

#pragma mark - Fade Timer

- (void)startFadeTimer {
    [self.fadeTimer invalidate];
    self.fadeTimer = [NSTimer scheduledTimerWithTimeInterval:kFadeTimerInterval target:self selector:@selector(fadeCapsule) userInfo:nil repeats:NO];
}

- (void)fadeCapsule {
    if (!self.isExpanded) {
        [UIView animateWithDuration:kAnimationDuration animations:^{
            self.capsuleBackgroundView.alpha = self.capsuleTelemetryLabel.hidden ? kCapsuleAlphaIdle : 0.65f;
        }];
    }
}

#pragma mark - Button Actions

- (void)backButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if ([self.delegate respondsToSelector:@selector(didTapBackButton)]) {
        [self.delegate didTapBackButton];
    }
}

- (void)homeButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if ([self.delegate respondsToSelector:@selector(didTapHomeButton)]) {
        [self.delegate didTapHomeButton];
    }
}

- (void)switchButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if ([self.delegate respondsToSelector:@selector(didTapSwitchButton)]) {
        [self.delegate didTapSwitchButton];
    }
}

- (void)keyboardButtonTapped:(UIButton *)sender {
    if ([self.delegate respondsToSelector:@selector(didTapKeyboardButton)]) {
        [self.delegate didTapKeyboardButton];
    }
    [self toggleMenuExpansion];
}

- (void)actionsButtonTapped:(UIButton *)sender {
    NSLog(@"🚀 [ScrcpyMenuView] Actions button tapped");
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    [self showActionsMenu];
}

- (void)actionsButtonTappedViaGesture:(UITapGestureRecognizer *)gesture {
    NSLog(@"🎯🎯🎯 [ScrcpyMenuView] actionsButtonTappedViaGesture called - GESTURE WORKING!");

    UIView *targetView = gesture.view;
    [UIView animateWithDuration:0.1 animations:^{
        targetView.alpha = 0.5;
        targetView.transform = CGAffineTransformMakeScale(0.95, 0.95);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.1 animations:^{
            targetView.alpha = 1.0;
            targetView.transform = CGAffineTransformIdentity;
        }];
    }];

    SDL_StopTextInput(SDL_GetKeyboardFocus());

    NSLog(@"🎯🎯🎯 [ScrcpyMenuView] About to call showActionsMenu via gesture");
    [self showActionsMenu];
}

- (void)hardwareKeysButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if (self.currentDeviceType != ScrcpyDeviceTypeADB) {
        [RemoteScreenshotController showToastWithMessage:NSLocalizedString(@"Hardware keys are only supported in ADB mode", nil)
                                             systemImage:@"info.circle.fill"
                                                    tint:[UIColor systemOrangeColor]
                                                      in:[self activeWindow]];
        return;
    }
    [self toggleHardwareKeyPanel];
}

- (void)toggleHardwareKeyPanel {
    if (self.hardwareKeyPanelView && !self.hardwareKeyPanelView.hidden && self.hardwareKeyPanelView.superview) {
        [self hideHardwareKeyPanelAnimated:YES];
    } else {
        [self showHardwareKeyPanel];
    }
}

- (void)showHardwareKeyPanel {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    // Close Actions popup if open to avoid overlap
    [self hideActionsMenu];

    if (!self.hardwareKeyPanelView) {
        self.hardwareKeyPanelView = [[HardwareKeyPanelView alloc] initWithFrame:CGRectZero];
        __weak typeof(self) weakSelf = self;
        self.hardwareKeyPanelView.onRequestDismiss = ^{
            [weakSelf hideHardwareKeyPanelAnimated:YES];
        };
    }

    CGRect buttonFrameInWindow = [self.menuView convertRect:self.hardwareKeysButton.frame toView:window];
    [self.hardwareKeyPanelView updatePlacementAnchoredTo:buttonFrameInWindow
                                                menuRect:self.menuView.frame
                                                      in:window];

    self.hardwareKeyPanelView.hidden = NO;
    self.hardwareKeyPanelView.alpha = 0.0;
    self.hardwareKeyPanelView.transform = CGAffineTransformMakeScale(0.92, 0.92);

    if (self.hardwareKeyPanelView.superview != window) {
        [window addSubview:self.hardwareKeyPanelView];
    }
    [window bringSubviewToFront:self.hardwareKeyPanelView];

    self.hardwareKeysButton.tintColor = [UIColor systemOrangeColor];

    [UIView animateWithDuration:0.24
                          delay:0
         usingSpringWithDamping:0.80
          initialSpringVelocity:0.45
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self.hardwareKeyPanelView.alpha = 1.0;
        self.hardwareKeyPanelView.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)hideHardwareKeyPanelAnimated:(BOOL)animated {
    self.hardwareKeysButton.tintColor = [UIColor whiteColor];
    if (!self.hardwareKeyPanelView || self.hardwareKeyPanelView.hidden) {
        return;
    }

    HardwareKeyPanelView *panel = self.hardwareKeyPanelView;
    if (!animated) {
        panel.alpha = 0.0;
        panel.hidden = YES;
        [panel removeFromSuperview];
        return;
    }

    [UIView animateWithDuration:0.16 animations:^{
        panel.alpha = 0.0;
        panel.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:^(BOOL finished) {
        panel.hidden = YES;
        panel.transform = CGAffineTransformIdentity;
        [panel removeFromSuperview];
    }];
}

- (void)updateHardwareKeyPanelPositionIfVisible {
    if (!self.hardwareKeyPanelView || self.hardwareKeyPanelView.hidden || !self.hardwareKeyPanelView.superview) {
        return;
    }
    UIWindow *window = [self activeWindow];
    if (!window) return;

    CGRect buttonFrameInWindow = [self.menuView convertRect:self.hardwareKeysButton.frame toView:window];
    [self.hardwareKeyPanelView updatePlacementAnchoredTo:buttonFrameInWindow
                                                menuRect:self.menuView.frame
                                                      in:window];
}

- (void)screenshotButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if (self.isCapturingScreenshot) {
        return;
    }
    self.isCapturingScreenshot = YES;
    self.screenshotButton.enabled = NO;

    [UIView animateWithDuration:0.10 animations:^{
        self.screenshotButton.transform = CGAffineTransformMakeScale(0.86, 0.86);
        self.screenshotButton.alpha = 0.6;
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.14 animations:^{
            self.screenshotButton.transform = CGAffineTransformIdentity;
            self.screenshotButton.alpha = 1.0;
        }];
    }];

    __weak typeof(self) weakSelf = self;
    [[RemoteScreenshotController shared] captureRemoteScreenshotForDeviceType:self.currentDeviceType
                                                                     inWindow:[self activeWindow]
                                                                   sourceView:self.screenshotButton
                                                                   completion:^(BOOL saved) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            weakSelf.isCapturingScreenshot = NO;
            weakSelf.screenshotButton.enabled = YES;
        });
    }];
}

- (void)rotateButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    [UIView animateWithDuration:0.12 animations:^{
        self.rotateButton.transform = CGAffineTransformMakeRotation(M_PI_2);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.16 animations:^{
            self.rotateButton.transform = CGAffineTransformIdentity;
        }];
    }];
    [[ScreenRotationController shared] rotateRemoteScreenForDeviceType:self.currentDeviceType
                                                              inWindow:[self activeWindow]];
}

- (void)appsButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if (self.isExpanded) {
        [self toggleMenuExpansion];
    }
    [[RemoteAppLauncherPresenter shared] presentRemoteAppLauncherForDeviceType:self.currentDeviceType
                                                                      inWindow:[self activeWindow]];
}

- (void)cameraButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    [[RemoteCameraOverlayController shared] toggleOverlayIn:[self activeWindow]];
    if (self.isExpanded) {
        [self toggleMenuExpansion];
    }
}

- (void)handleRemoteCameraStateChanged:(NSNotification *)notification {
    BOOL active = [notification.userInfo[@"active"] boolValue];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateCameraButtonAppearance:active];
    });
}

- (void)updateCameraButtonAppearance:(BOOL)active {
    if (!self.cameraButton) return;
    NSString *iconName = active ? @"video.fill" : kIconCameraButton;
    UIImage *icon = [UIImage systemImageNamed:iconName];
    [self.cameraButton setImage:icon forState:UIControlStateNormal];
    self.cameraButton.tintColor = active ? [UIColor systemGreenColor] : [UIColor whiteColor];
}

- (void)disconnectButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if ([self.delegate respondsToSelector:@selector(didTapDisconnectButton)]) {
        [self.delegate didTapDisconnectButton];
    }
    [self toggleMenuExpansion];
}

#pragma mark - ScrcpyMenuMaskViewDelegate

- (void)didTapMenuMask {
    if (self.hardwareKeyPanelView && !self.hardwareKeyPanelView.hidden && self.hardwareKeyPanelView.superview) {
        [self hideHardwareKeyPanelAnimated:YES];
        return;
    }
    if (self.isExpanded) {
        [self toggleMenuExpansion];
    }
}

#pragma mark - Hit Testing

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.userInteractionEnabled || self.hidden || self.alpha <= 0.01) {
        return nil;
    }

    if (CGRectContainsPoint(self.capsuleView.frame, point)) {
        return self.capsuleView;
    }

    if (self.hardwareKeyPanelView && !self.hardwareKeyPanelView.hidden && self.hardwareKeyPanelView.superview) {
        CGPoint panelPoint = [self convertPoint:point toView:self.hardwareKeyPanelView];
        if ([self.hardwareKeyPanelView pointInside:panelPoint withEvent:event]) {
            return [self.hardwareKeyPanelView hitTest:panelPoint withEvent:event];
        }
    }

    if (self.isExpanded && !self.menuView.hidden && self.menuView.superview) {
        CGPoint menuPoint = [self convertPoint:point toView:self.menuView];
        if ([self.menuView pointInside:menuPoint withEvent:event]) {
            return [self.menuView hitTest:menuPoint withEvent:event];
        }
    }

    if (self.currentDeviceType == ScrcpyDeviceTypeVNC) {
        return self;
    }

    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (CGRectContainsPoint(self.capsuleView.frame, point)) {
        return YES;
    }

    if (self.hardwareKeyPanelView && !self.hardwareKeyPanelView.hidden && self.hardwareKeyPanelView.superview) {
        CGPoint panelPoint = [self convertPoint:point toView:self.hardwareKeyPanelView];
        if ([self.hardwareKeyPanelView pointInside:panelPoint withEvent:event]) {
            return YES;
        }
    }

    if (self.isExpanded && !self.menuView.hidden && self.menuView.superview) {
        CGPoint menuPoint = [self convertPoint:point toView:self.menuView];
        if ([self.menuView pointInside:menuPoint withEvent:event]) {
            return YES;
        }
    }

    if (self.currentDeviceType == ScrcpyDeviceTypeVNC) {
        return YES;
    }

    return NO;
}

#pragma mark - Window Helper

- (UIWindow *)activeWindow {
    if (self.window) {
        return self.window;
    }
    UIWindow *sdlWindow = ScrcpyResolveSDLUIWindow();
    if (sdlWindow) {
        return sdlWindow;
    }
    // SDL3 replaced SDL_GetWindowWMInfo with the per-window properties bag.
    SDL_Window *window = SDL_GetMouseFocus();
    if (window) {
        SDL_PropertiesID props = SDL_GetWindowProperties(window);
        UIWindow *uiWindow = (__bridge UIWindow *)
            SDL_GetPointerProperty(props, SDL_PROP_WINDOW_UIKIT_WINDOW_POINTER, NULL);
        if (uiWindow) {
            return uiWindow;
        }
    }
    return [UIApplication sharedApplication].keyWindow;
}

#pragma mark - Public Methods

- (void)addToActiveWindow {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    LOG_POSITION(@"addToActiveWindow called");

    [self updateLayout];

    self.userInteractionEnabled = YES;
    self.capsuleView.userInteractionEnabled = YES;
    self.menuView.userInteractionEnabled = YES;

    for (UIView *subview in self.menuView.subviews) {
        if ([subview isKindOfClass:[UIButton class]]) {
            UIButton *button = (UIButton *)subview;
            button.exclusiveTouch = YES;
        }
    }

    self.maskView = [[ScrcpyMenuMaskView alloc] initWithFrame:window.bounds];
    self.maskView.delegate = self;

    self.capsuleBackgroundView.alpha = kCapsuleAlphaIdle;

    [window addSubview:self];
    [self updateTelemetryMonitoringState];
}

- (void)updateLayout {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    LOG_POSITION(@"updateLayout called");

    if (self.maskView) {
        self.maskView.frame = window.bounds;
    }

    [self updatePositionFromRatio];

    if (self.isExpanded) {
        [self updateMenuPosition];
        [self updateHardwareKeyPanelPositionIfVisible];
    }
}

#pragma mark - Device Type Configuration

- (NSInteger)visibleButtonCount {
    NSInteger count = 0;
    if (!self.backButton.hidden) count++;
    if (!self.homeButton.hidden) count++;
    if (!self.switchButton.hidden) count++;
    if (!self.keyboardButton.hidden) count++;
    if (!self.actionsButton.hidden) count++;
    if (!self.hardwareKeysButton.hidden) count++;
    if (!self.screenshotButton.hidden) count++;
    if (!self.rotateButton.hidden) count++;
    if (!self.appsButton.hidden) count++;
    if (!self.cameraButton.hidden) count++;
    if (!self.clipboardSyncButton.hidden) count++;
    if (!self.disconnectButton.hidden) count++;
    return count;
}

+ (ScrcpyDeviceType)deviceTypeFromString:(NSString *)deviceTypeString {
    if ([deviceTypeString.lowercaseString isEqualToString:kDeviceTypeVNC]) {
        return ScrcpyDeviceTypeVNC;
    } else if ([deviceTypeString.lowercaseString isEqualToString:kDeviceTypeADB]) {
        return ScrcpyDeviceTypeADB;
    } else {
        return ScrcpyDeviceTypeADB;
    }
}

- (void)configureForDeviceType:(ScrcpyDeviceType)deviceType {
    self.currentDeviceType = deviceType;

    if (deviceType == ScrcpyDeviceTypeADB) {
        self.backButton.hidden = NO;
        self.homeButton.hidden = NO;
        self.switchButton.hidden = NO;
        self.keyboardButton.hidden = NO;
        self.actionsButton.hidden = NO;
        self.hardwareKeysButton.hidden = NO;
        self.screenshotButton.hidden = NO;
        self.rotateButton.hidden = NO;
        self.appsButton.hidden = NO;
        self.cameraButton.hidden = NO;
        self.clipboardSyncButton.hidden = YES;
        self.disconnectButton.hidden = NO;

        [self removePinchGesture];
        [self removeDragGesture];
        [self removeTapGesture];

        LOG_POSITION(@"Configured menu for ADB device - all buttons visible");
    } else if (deviceType == ScrcpyDeviceTypeVNC) {
        self.backButton.hidden = YES;
        self.homeButton.hidden = YES;
        self.switchButton.hidden = YES;
        self.keyboardButton.hidden = NO;
        self.actionsButton.hidden = NO;
        self.hardwareKeysButton.hidden = YES;
        self.screenshotButton.hidden = NO;
        self.rotateButton.hidden = YES;
        self.appsButton.hidden = YES;
        self.cameraButton.hidden = YES;
        self.clipboardSyncButton.hidden = NO;
        self.disconnectButton.hidden = NO;
        [self hideHardwareKeyPanelAnimated:NO];

        LOG_POSITION(@"🐆 [ScrcpyMenuView] Scheduling VNC gestures setup with 0.3s delay");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LOG_POSITION(@"🐆 [ScrcpyMenuView] Adding VNC gestures now");
            [self addPinchGesture];
            [self addDragGesture];
            [self addTapGesture];
            [self setupGesturePriorities];
            LOG_POSITION(@"🐆 [ScrcpyMenuView] VNC gestures setup completed");
        });

        LOG_POSITION(@"Configured menu for VNC device - limited buttons visible and pinch gesture enabled");
    }

    [self updateButtonLayout];
    [self updateTelemetryMonitoringState];
}

- (NSArray<UIButton *> *)visibleMenuButtons {
    return [self getVisibleButtons];
}

- (NSArray<UIButton *> *)getVisibleButtons {
    NSMutableArray *visibleButtons = [NSMutableArray array];

    NSArray<NSString *> *navOrder = [self.class orderedNavButtonTypesForOrder:[self currentNavBarButtonOrder]];
    for (NSString *navType in navOrder) {
        if ([navType isEqualToString:kButtonTypeBack] && !self.backButton.hidden) {
            [visibleButtons addObject:self.backButton];
        } else if ([navType isEqualToString:kButtonTypeHome] && !self.homeButton.hidden) {
            [visibleButtons addObject:self.homeButton];
        } else if ([navType isEqualToString:kButtonTypeSwitch] && !self.switchButton.hidden) {
            [visibleButtons addObject:self.switchButton];
        }
    }

    if (!self.keyboardButton.hidden) [visibleButtons addObject:self.keyboardButton];
    if (!self.actionsButton.hidden) [visibleButtons addObject:self.actionsButton];
    if (!self.hardwareKeysButton.hidden) [visibleButtons addObject:self.hardwareKeysButton];
    if (!self.screenshotButton.hidden) [visibleButtons addObject:self.screenshotButton];
    if (!self.rotateButton.hidden) [visibleButtons addObject:self.rotateButton];
    if (!self.appsButton.hidden) [visibleButtons addObject:self.appsButton];
    if (!self.cameraButton.hidden) [visibleButtons addObject:self.cameraButton];
    if (!self.clipboardSyncButton.hidden) [visibleButtons addObject:self.clipboardSyncButton];
    if (!self.disconnectButton.hidden) [visibleButtons addObject:self.disconnectButton];

    return [visibleButtons copy];
}

- (void)updateButtonLayout {
    if (!self.menuView) return;

    if (self.isUpdatingButtonLayout) {
        LOG_POSITION(@"🔧 updateButtonLayout skipped - already updating");
        return;
    }
    self.isUpdatingButtonLayout = YES;

    NSArray<UIButton *> *visibleButtons = [self getVisibleButtons];

    if (visibleButtons.count == 0) {
        LOG_POSITION(@"No visible buttons to layout");
        self.isUpdatingButtonLayout = NO;
        return;
    }

    LOG_POSITION(@"🔧 Starting updateButtonLayout - Device type: %ld", (long)self.currentDeviceType);
    LOG_POSITION(@"🔧 Visible buttons count: %ld", (long)visibleButtons.count);

    CGFloat buttonWidth = kButtonWidth;
    CGFloat buttonHeight = kButtonHeight;
    CGFloat spacing = kButtonSpacing;

    UIWindow *window = [self activeWindow];
    BOOL isPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat windowWidth = window ? window.bounds.size.width : (isPad ? 768.0f : 430.0f);
    UIEdgeInsets safeInsets = UIEdgeInsetsZero;
    if (window) {
        if (@available(iOS 11.0, *)) {
            safeInsets = window.safeAreaInsets;
        }
    }
    CGFloat maxAvailableWidth = windowWidth - MAX(safeInsets.left, kMenuHorizontalPadding) - MAX(safeInsets.right, kMenuHorizontalPadding);
    CGFloat maxMenuWidth = MIN([ScrcpyIPadLayoutBridge maxMenuWidthForWindowWidth:windowWidth isPad:isPad], maxAvailableWidth);
    CGFloat totalButtonsWidth = visibleButtons.count * buttonWidth + (visibleButtons.count - 1) * spacing;
    CGFloat idealMenuWidth = totalButtonsWidth + kMenuHorizontalPadding * 2;
    if (idealMenuWidth > maxMenuWidth && visibleButtons.count > 0) {
        idealMenuWidth = maxMenuWidth;
        buttonWidth = floor((idealMenuWidth - kMenuHorizontalPadding * 2 - (visibleButtons.count - 1) * spacing) / visibleButtons.count);
        totalButtonsWidth = visibleButtons.count * buttonWidth + (visibleButtons.count - 1) * spacing;
    }

    CGRect currentFrame = self.menuView.frame;
    CGFloat menuHeight = currentFrame.size.height;

    self.menuView.frame = CGRectMake(currentFrame.origin.x, currentFrame.origin.y, idealMenuWidth, menuHeight);

    CGFloat containerStartX = kMenuHorizontalPadding;
    CGFloat containerY = (menuHeight - buttonHeight) / 2.0;

    for (NSInteger i = 0; i < (NSInteger)visibleButtons.count; i++) {
        UIButton *button = visibleButtons[i];
        CGFloat xPosition = containerStartX + i * (buttonWidth + spacing);

        button.translatesAutoresizingMaskIntoConstraints = YES;
        button.frame = CGRectMake(xPosition, containerY, buttonWidth, buttonHeight);

        [button setNeedsLayout];
        [button layoutIfNeeded];
    }

    for (CALayer *layer in self.menuView.layer.sublayers) {
        if ([layer isKindOfClass:[CAGradientLayer class]]) {
            layer.frame = CGRectMake(0, 0, idealMenuWidth, menuHeight);
            break;
        }
    }

    [self.menuView setNeedsLayout];
    [self.menuView layoutIfNeeded];

    LOG_POSITION(@"Updated button layout: %ld visible buttons, menu width: %.1f, total buttons width: %.1f",
                 (long)visibleButtons.count, idealMenuWidth, totalButtonsWidth);

    self.isUpdatingButtonLayout = NO;
}

#pragma mark - Dynamic Island Avoidance

- (CGRect)getDynamicIslandRect:(UIWindow *)window {
    if (!window) return CGRectZero;

    CGRect screenBounds = window.bounds;
    CGFloat screenWidth = screenBounds.size.width;

    UIEdgeInsets safeAreaInsets = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safeAreaInsets = window.safeAreaInsets;
    }

    CGFloat dynamicIslandHeight = safeAreaInsets.top;
    CGFloat dynamicIslandX = (screenWidth - kDynamicIslandWidth) / 2.0;
    CGFloat dynamicIslandY = 0;

    CGRect dynamicIslandRect = CGRectMake(dynamicIslandX, dynamicIslandY, kDynamicIslandWidth, dynamicIslandHeight);

    LOG_POSITION(@"Dynamic Island rect: (%.1f, %.1f, %.1f, %.1f)",
                 dynamicIslandRect.origin.x, dynamicIslandRect.origin.y,
                 dynamicIslandRect.size.width, dynamicIslandRect.size.height);

    return dynamicIslandRect;
}

- (BOOL)doesCapsuleOverlapDynamicIsland:(UIWindow *)window {
    CGRect dynamicIslandRect = [self getDynamicIslandRect:window];

    if (dynamicIslandRect.size.height <= 0) {
        return NO;
    }

    CGRect capsuleRect = self.frame;
    BOOL overlap = CGRectIntersectsRect(capsuleRect, dynamicIslandRect);

    if (overlap) {
        LOG_POSITION(@"Capsule overlaps with Dynamic Island - Capsule: (%.1f, %.1f, %.1f, %.1f), Island: (%.1f, %.1f, %.1f, %.1f)",
                     capsuleRect.origin.x, capsuleRect.origin.y, capsuleRect.size.width, capsuleRect.size.height,
                     dynamicIslandRect.origin.x, dynamicIslandRect.origin.y, dynamicIslandRect.size.width, dynamicIslandRect.size.height);
    }

    return overlap;
}

- (CGPoint)adjustPositionToAvoidDynamicIsland:(UIWindow *)window {
    CGRect dynamicIslandRect = [self getDynamicIslandRect:window];

    if (dynamicIslandRect.size.height <= 0) {
        return self.frame.origin;
    }

    CGRect capsuleRect = self.frame;
    CGRect screenBounds = window.bounds;

    CGFloat moveLeft = dynamicIslandRect.origin.x - (capsuleRect.origin.x + capsuleRect.size.width);
    CGFloat moveRight = (dynamicIslandRect.origin.x + dynamicIslandRect.size.width) - capsuleRect.origin.x;
    CGFloat moveDown = (dynamicIslandRect.origin.y + dynamicIslandRect.size.height) - capsuleRect.origin.y;

    CGFloat newX = capsuleRect.origin.x;
    CGFloat newY = capsuleRect.origin.y;

    if (fabs(moveLeft) <= fabs(moveRight)) {
        newX = capsuleRect.origin.x + moveLeft;
        LOG_POSITION(@"Avoiding Dynamic Island by moving left by %.1f", fabs(moveLeft));
    } else {
        newX = capsuleRect.origin.x + moveRight;
        LOG_POSITION(@"Avoiding Dynamic Island by moving right by %.1f", moveRight);
    }

    if (newX < 0 || newX + capsuleRect.size.width > screenBounds.size.width) {
        newX = capsuleRect.origin.x;
        newY = capsuleRect.origin.y + moveDown;
        LOG_POSITION(@"Horizontal movement out of bounds, moving down by %.1f instead", moveDown);
    }

    newX = MAX(0, MIN(screenBounds.size.width - capsuleRect.size.width, newX));
    newY = MAX(0, MIN(screenBounds.size.height - capsuleRect.size.height, newY));

    LOG_POSITION(@"Adjusted position to avoid Dynamic Island: (%.1f, %.1f) -> (%.1f, %.1f)",
                 capsuleRect.origin.x, capsuleRect.origin.y, newX, newY);

    return CGPointMake(newX, newY);
}

#pragma mark - Button Touch Event Handlers

- (void)buttonTouchDown:(UIButton *)sender {
    [self animateButton:sender pressed:YES];
}

- (void)buttonTouchUpInside:(UIButton *)sender {
    [self animateButton:sender pressed:NO];
    NSString *buttonType = sender.accessibilityIdentifier;
    [self handleButtonAction:buttonType];
}

- (void)buttonTouchUpOutside:(UIButton *)sender {
    [self animateButton:sender pressed:NO];
}

- (void)buttonTouchCancel:(UIButton *)sender {
    [self animateButton:sender pressed:NO];
}

- (void)animateButton:(UIButton *)button pressed:(BOOL)pressed {
    [UIView animateWithDuration:0.1 animations:^{
        button.alpha = pressed ? 0.5 : 1.0;
        button.transform = pressed ? CGAffineTransformMakeScale(0.9, 0.9) : CGAffineTransformIdentity;
    }];
}

- (void)handleButtonAction:(NSString *)buttonType {
    if ([buttonType isEqualToString:kButtonTypeActions] || [buttonType isEqualToString:kIconActionsButton]) {
        [self actionsButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeBack] || [buttonType isEqualToString:kIconBackButton]) {
        [self backButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeHome] || [buttonType isEqualToString:kIconHomeButton]) {
        [self homeButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeSwitch] || [buttonType isEqualToString:kIconSwitchButton]) {
        [self switchButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeKeyboard] || [buttonType isEqualToString:kIconKeyboardButton]) {
        [self keyboardButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeClipboardSync] || [buttonType isEqualToString:kIconClipboardSyncButton]) {
        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCSyncClipboardRequest object:nil];
    } else if ([buttonType isEqualToString:kButtonTypeHardwareKeys] || [buttonType isEqualToString:kIconHardwareKeysButton]) {
        [self hardwareKeysButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeScreenshot] || [buttonType isEqualToString:kIconScreenshotButton]) {
        [self screenshotButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeRotate] || [buttonType isEqualToString:kIconRotateButton]) {
        [self rotateButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeApps] || [buttonType isEqualToString:kIconAppsButton]) {
        [self appsButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeCamera] || [buttonType isEqualToString:kIconCameraButton]) {
        [self cameraButtonTapped:nil];
    } else if ([buttonType isEqualToString:kButtonTypeDisconnect] || [buttonType isEqualToString:kIconDisconnectButton]) {
        [self disconnectButtonTapped:nil];
    }
}

@end
