//
//  ScrcpyConstants.h
//  Scrcpy Remote
//
//  Created by Claude on 6/19/25.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// MARK: - Icon Constants

// System Icon Names
extern NSString * const kIconCapsuleHandle;
extern NSString * const kIconBackButton;
extern NSString * const kIconHomeButton;
extern NSString * const kIconSwitchButton;
extern NSString * const kIconKeyboardButton;
extern NSString * const kIconActionsButton;
extern NSString * const kIconHardwareKeysButton;
extern NSString * const kIconScreenshotButton;
extern NSString * const kIconRotateButton;
extern NSString * const kIconAppsButton;
extern NSString * const kIconCameraButton;
extern NSString * const kIconDisconnectButton;
extern NSString * const kIconClipboardSyncButton;

// UserDefaults Keys
extern NSString * const kUserDefaultsPositionRatioX;
extern NSString * const kUserDefaultsPositionRatioY;
extern NSString * const kUserDefaultsNavBarIconStyle;
extern NSString * const kUserDefaultsNavBarButtonOrder;
extern NSString * const kUserDefaultsAudioMixMode;
extern NSString * const kUserDefaultsDeferEdgeGestures;

// Nav Bar Style & Order Values
extern NSString * const kNavBarIconStyleClassic;
extern NSString * const kNavBarIconStyleOriginal;
extern NSString * const kNavBarButtonOrderBackLeft;
extern NSString * const kNavBarButtonOrderBackRight;

// Audio Mix Mode Values & SDL Hint
extern NSString * const kAudioMixModeMix;
extern NSString * const kAudioMixModeDuck;
extern NSString * const kAudioMixModeSolo;
extern NSString * const kSDLHintAudioMixMode;

// Notification Names
extern NSString * const kNotificationVNCDrag;
extern NSString * const kNotificationVNCDragOffset;
extern NSString * const kNotificationVNCMouseEvent;
extern NSString * const kNotificationVNCScrollEvent;
extern NSString * const kNotificationVNCKeyboardEvent;
/// 通知：VNC 剪贴板已同步到远端
extern NSString * const kNotificationVNCClipboardSynced;
/// 通知：请求同步本地剪贴板到 VNC 设备（由 UI 触发）
extern NSString * const kNotificationVNCSyncClipboardRequest;
/// 通知：请求清除一次性（候选）修饰键状态（由 VNC 客户端在接收到非修饰键后发出）
extern NSString * const kNotificationVNCClearCandidateModifiers;
/// 通知：Toolbar 修饰键状态变更（UI -> VNC），userInfo 包含 lock*/cand* 布尔值
extern NSString * const kNotificationVNCModifierStateUpdated;
/// 通知：下一次按键已经在 Toolbar 侧完成组合（UI -> VNC），VNC 不再进行修饰键增强（一次性）
extern NSString * const kNotificationVNCNextKeyAlreadyCombined;
/// 通知：远程摄像头推流状态变更（userInfo[@"active"] = @(BOOL)）
extern NSString * const kNotificationRemoteCameraStateChanged;
/// 通知：导航栏图标样式或顺序变更
extern NSString * const kNotificationNavBarStyleChanged;
/// 通知：音频与背景音乐共存模式变更
extern NSString * const kNotificationAudioMixModeChanged;
/// 通知：投屏防误触边缘手势开关变更
extern NSString * const kNotificationDeferEdgeGesturesChanged;

// Device Types
extern NSString * const kDeviceTypeVNC;
extern NSString * const kDeviceTypeADB;

// Mouse Event Types
extern NSString * const kMouseEventTypeMove;
extern NSString * const kMouseEventTypeDragStart;
extern NSString * const kMouseEventTypeDrag;
extern NSString * const kMouseEventTypeDragEnd;
extern NSString * const kMouseEventTypeClick;
extern NSString * const kMouseEventTypeScroll;

// Keyboard Event Types
extern NSString * const kKeyboardEventTypeKeyDown;
extern NSString * const kKeyboardEventTypeKeyUp;
extern NSString * const kKeyboardEventTypeTextInput;

// Drag States
extern NSString * const kDragStateBegan;
extern NSString * const kDragStateChanged;
extern NSString * const kDragStateEnded;
extern NSString * const kDragStateCancelled;

// Dictionary Keys
extern NSString * const kKeyState;
extern NSString * const kKeyLocation;
extern NSString * const kKeyViewSize;
extern NSString * const kKeyOffset;
extern NSString * const kKeyNormalizedOffset;
extern NSString * const kKeyZoomScale;
extern NSString * const kKeyType;
extern NSString * const kKeyIsRightClick;
/// Generic boolean key to indicate empty/no content states (e.g., clipboard empty)
extern NSString * const kKeyIsEmpty;

// Keyboard Event Keys
extern NSString * const kKeyKeyCode;
extern NSString * const kKeyText;
extern NSString * const kKeyModifiers;

// Button Type Names
extern NSString * const kButtonTypeBack;
extern NSString * const kButtonTypeHome;
extern NSString * const kButtonTypeSwitch;
extern NSString * const kButtonTypeKeyboard;
extern NSString * const kButtonTypeActions;
extern NSString * const kButtonTypeHardwareKeys;
extern NSString * const kButtonTypeScreenshot;
extern NSString * const kButtonTypeRotate;
extern NSString * const kButtonTypeApps;
extern NSString * const kButtonTypeCamera;
extern NSString * const kButtonTypeClipboardSync;
extern NSString * const kButtonTypeDisconnect;
extern NSString * const kButtonTypeUnknown;

// Log Labels
extern NSString * const kLogLabelRight;
extern NSString * const kLogLabelLeft;

NS_ASSUME_NONNULL_END
