//
//  ScrcpyStatus+Extensions.swift
//  Scrcpy Remote
//
//  Created by Ethan on 1/1/25.
//

import Foundation

// MARK: - ScrcpyStatus Extensions
extension ScrcpyStatus {
    
    /// 检查连接状态是否为活跃状态
    /// 活跃状态包括：正在连接、已连接、以及其他非断开状态
    var isActive: Bool {
        switch self {
        case ScrcpyStatusDisconnected:
            return false
        case ScrcpyStatusConnectingFailed:
            return false
        default:
            return true
        }
    }
    
    /// 检查连接状态是否为完全连接状态
    var isFullyConnected: Bool {
        switch self {
        case ScrcpyStatusSDLWindowCreated:
            return true
        case ScrcpyStatusSDLWindowAppeared:
            return true
        case ScrcpyStatusConnected:
            return true
        default:
            return false
        }
    }
    
    /// 检查连接状态是否正在连接中
    var isConnecting: Bool {
        switch self {
        case ScrcpyStatusConnecting:
            return true
        case ScrcpyStatusADBConnected:
            return true
        case ScrcpyStatusSDLInited:
            return true
        case ScrcpyStatusSDLWindowCreated:
            return true
        default:
            return false
        }
    }
    
    /// 获取状态的描述文本
    var description: String {
        switch self {
        case ScrcpyStatusDisconnected:
            return NSLocalizedString("Disconnected", comment: "Connection status")
        case ScrcpyStatusConnecting:
            return NSLocalizedString("Connecting", comment: "Connection status")
        case ScrcpyStatusADBConnected:
            return NSLocalizedString("ADB Connected", comment: "Connection status")
        case ScrcpyStatusSDLInited:
            return NSLocalizedString("Initializing", comment: "Connection status")
        case ScrcpyStatusConnected:
            return NSLocalizedString("Connected", comment: "Connection status")
        case ScrcpyStatusSDLWindowCreated:
            return NSLocalizedString("Window Created", comment: "Connection status")
        case ScrcpyStatusSDLWindowAppeared:
            return NSLocalizedString("Connected", comment: "Connection status")
        case ScrcpyStatusConnectingFailed:
            return NSLocalizedString("Connection Failed", comment: "Connection status")
        default:
            return String(format: NSLocalizedString("Unknown (%u)", comment: "Unknown connection status"), self.rawValue)
        }
    }
} 