//
//  WindowUtil.swift
//  Scrcpy Remote
//
//  Created by Claude on 2025-06-22.
//

import Foundation
import UIKit
import SwiftUI

/// Window utility class for managing frontmost window detection and global alert display
class WindowUtil {
    
    /// 检查是否有活跃的窗口 - 动态获取最前显示的Window
    static func hasActiveWindow() -> Bool {
        if #available(iOS 13.0, *) {
            // iOS 13+ 使用 scene 方式
            let activeScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return activeScenes.contains { $0.activationState == .foregroundActive }
        } else {
            // iOS 12 及以下使用传统方式
            return UIApplication.shared.windows.contains { $0.isKeyWindow }
        }
    }
    
    /// 获取最前显示的窗口
    static func getFrontmostWindow() -> UIWindow? {
        if #available(iOS 13.0, *) {
            // iOS 13+ 从活跃的 UIWindowScene 中获取关键窗口
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene,
                      windowScene.activationState == .foregroundActive else {
                    continue
                }
                
                // 获取该场景中的关键窗口
                for window in windowScene.windows {
                    if window.isKeyWindow {
                        return window
                    }
                }
                
                // 如果没有关键窗口，返回第一个可见窗口
                return windowScene.windows.first { $0.isHidden == false }
            }
        } else {
            // iOS 12 及以下使用传统方式
            if let keyWindow = UIApplication.shared.keyWindow {
                return keyWindow
            }
            return UIApplication.shared.windows.first { $0.isHidden == false }
        }
        
        return nil
    }
    
    /// 在最前显示的窗口上显示Action确认弹窗
    /// - Parameters:
    ///   - action: 需要确认的Action
    ///   - confirmCallback: 用户确认后的回调
    static func showGlobalActionConfirmation(action: ScrcpyAction, confirmCallback: @escaping () -> Void) {
        DispatchQueue.main.async {
            guard let frontmostWindow = getFrontmostWindow() else {
                print("❌ [WindowUtil] No frontmost window found, cannot show global confirmation")
                return
            }
            
            print("✅ [WindowUtil] Found frontmost window, showing global action confirmation for: \(action.name)")
            
            let alert = UIAlertController(
                title: NSLocalizedString("Execute Action", comment: "Title for execute action confirmation"),
                message: getActionExecutionSummary(action),
                preferredStyle: .alert
            )
            
            alert.addAction(UIAlertAction(title: NSLocalizedString("Execute", comment: "Execute button"), style: .default) { _ in
                print("✅ [WindowUtil] User confirmed action execution")
                confirmCallback()
            })
            
            alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: "Cancel button"), style: .cancel) { _ in
                print("❌ [WindowUtil] User cancelled action execution")
            })
            
            // 从最前显示的窗口的根视图控制器展示Alert
            if let rootViewController = frontmostWindow.rootViewController {
                var topViewController = rootViewController
                
                // 找到最顶层的视图控制器
                while let presentedViewController = topViewController.presentedViewController {
                    topViewController = presentedViewController
                }
                
                topViewController.present(alert, animated: true) {
                    print("🎯 [WindowUtil] Global action confirmation presented on frontmost window")
                }
            } else {
                print("❌ [WindowUtil] No root view controller found on frontmost window")
            }
        }
    }
    
    /// 生成Action执行摘要文本
    /// - Parameter action: Action对象
    /// - Returns: 执行摘要文本
    private static func getActionExecutionSummary(_ action: ScrcpyAction) -> String {
        var summary = String(format: NSLocalizedString("About to execute '%@'\n\n", comment: "Action execution summary header"), action.name)
        
        if action.deviceType == .vnc {
            if !action.vncQuickActions.isEmpty {
                summary += NSLocalizedString("VNC Actions:\n", comment: "VNC actions summary header")
                for vncAction in action.vncQuickActions {
                    summary += "• \(NSLocalizedString(vncAction.rawValue, comment: "VNC quick action title"))\n"
                }
            }
        } else {
            // ADB Action details based on type
            switch action.adbActionType {
            case .homeKey:
                summary += NSLocalizedString("ADB Action: Home Key\n", comment: "ADB home key summary")
                summary += NSLocalizedString("• Execute 'adb shell input keyevent 3' (KEYCODE_HOME)", comment: "ADB home key detail")
                
            case .switchKey:
                summary += NSLocalizedString("ADB Action: Switch Key\n", comment: "ADB switch key summary")
                summary += NSLocalizedString("• Execute 'adb shell input keyevent 187' (KEYCODE_APP_SWITCH)", comment: "ADB switch key detail")
                
            case .inputKeys:
                summary += NSLocalizedString("ADB Action: Input Keys\n", comment: "ADB input keys summary")
                if !action.adbInputKeysConfig.keys.isEmpty {
                    summary += String(format: NSLocalizedString("Key sequence (%dms interval):\n", comment: "Key sequence interval header"), action.adbInputKeysConfig.intervalMs)
                    
                    // Display 4 keys per line to save space
                    let keys = action.adbInputKeysConfig.keys
                    var currentLine = ""
                    
                    for (index, keyAction) in keys.enumerated() {
                        let keyDisplay = "\(keyAction.keyName)(\(keyAction.keyCode))"
                        
                        if index % 4 == 0 {
                            // Start a new line
                            if !currentLine.isEmpty {
                                summary += currentLine + "\n"
                            }
                            currentLine = "\(index + 1). \(keyDisplay)"
                        } else {
                            // Add to current line
                            currentLine += "  \(index + 1). \(keyDisplay)"
                        }
                    }
                    
                    // Add the last line
                    if !currentLine.isEmpty {
                        summary += currentLine + "\n"
                    }
                } else {
                    summary += NSLocalizedString("• No keys configured", comment: "No keys configured")
                }
                
            case .shellCommands:
                summary += NSLocalizedString("ADB Action: Shell Commands\n", comment: "ADB shell commands summary")
                if !action.adbShellConfig.commands.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let commandLines = action.adbShellConfig.commands.components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    
                    summary += String(format: NSLocalizedString("Commands (%dms interval):\n", comment: "Shell commands interval header"), action.adbShellConfig.intervalMs)
                    
                    // Show first 5 commands
                    let displayCount = min(commandLines.count, 5)
                    for i in 0..<displayCount {
                        summary += "\(i + 1). \(commandLines[i])\n"
                    }
                    
                    // Show "and X more..." if there are more than 5 commands
                    if commandLines.count > 5 {
                        summary += String(format: NSLocalizedString("... and %d more commands", comment: "More commands ellipsis"), commandLines.count - 5)
                    }
                } else {
                    summary += NSLocalizedString("• No commands configured", comment: "No commands configured")
                }
            }
            
            // Show legacy commands if present (for backward compatibility)
            if !action.adbCommands.isEmpty {
                summary += String(format: NSLocalizedString("\n\nLegacy ADB Commands:\n%@", comment: "Legacy ADB commands"), action.adbCommands)
            }
        }
        
        return summary
    }
}
