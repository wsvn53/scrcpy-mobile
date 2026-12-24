import Foundation
import ActivityKit
import SwiftUI

// MARK: - Live Activity Attributes
@available(iOS 16.1, *)
public struct ScrcpyLiveActivityAttributes: ActivityAttributes {
    public typealias ScrcpyLiveActivityStatus = ContentState
    
    public struct ContentState: Codable, Hashable {
        // Session 基本信息
        public var sessionName: String
        public var deviceType: String
        public var hostAddress: String
        public var port: String
        
        // 连接状态信息
        public var connectionStatus: String
        public var connectionStatusCode: Int
        public var isConnected: Bool
        public var isUsingTailscale: Bool
        public var startTime: Date
        
        // 动态更新的信息
        public var lastUpdateTime: Date
        /// 已连接分钟（文本，向上取整，至少 1m），由主应用计算后写入
        public var elapsedMinutesText: String
        
        public init(
            sessionName: String,
            deviceType: String,
            hostAddress: String,
            port: String,
            connectionStatus: String,
            connectionStatusCode: Int,
            isConnected: Bool,
            startTime: Date = Date(),
            isUsingTailscale: Bool = false,
            elapsedMinutesText: String? = nil
        ) {
            self.sessionName = sessionName
            self.deviceType = deviceType
            self.hostAddress = hostAddress
            self.port = port
            self.connectionStatus = connectionStatus
            self.connectionStatusCode = connectionStatusCode
            self.isConnected = isConnected
            self.isUsingTailscale = isUsingTailscale
            self.startTime = startTime
            self.lastUpdateTime = Date()
            // 分钟文本（由主应用计算后写入；若未提供则按 startTime 计算）
            if let elapsedMinutesText {
                self.elapsedMinutesText = elapsedMinutesText
            } else {
                let seconds = max(0, Date().timeIntervalSince(startTime))
                let minutes = max(1, Int(ceil(seconds / 60.0)))
                self.elapsedMinutesText = "\(minutes)m"
            }
        }
        
        /// Status code classification:
        /// 0 = disconnected, 1 = adbConnected, 2 = sdlInited, 3 = sdlWindowCreated,
        /// 4 = connecting, 5 = connectingFailed, 6 = connected, 7 = sdlWindowAppeared
        public var isConnectedState: Bool {
            return connectionStatusCode == 3 || connectionStatusCode == 6 || connectionStatusCode == 7
        }

        public var isConnectingState: Bool {
            return connectionStatusCode == 1 || connectionStatusCode == 2 || connectionStatusCode == 4
        }

        public var isFailedState: Bool {
            return connectionStatusCode == 5
        }

        // 获取状态颜色
        public var statusColor: Color {
            if isConnectedState {
                return .green
            } else if isFailedState || connectionStatus.localizedCaseInsensitiveContains("failed") || connectionStatus.localizedCaseInsensitiveContains("error") {
                return .red
            } else if isConnectingState || connectionStatus.localizedCaseInsensitiveContains("connecting") {
                return .orange
            } else {
                return .gray
            }
        }
        
        // 获取状态图标
        public var statusIcon: String {
            if isConnectedState {
                return "checkmark.circle.fill"
            } else if isFailedState || connectionStatus.localizedCaseInsensitiveContains("failed") || connectionStatus.localizedCaseInsensitiveContains("error") {
                return "xmark.circle.fill"
            } else if isConnectingState || connectionStatus.localizedCaseInsensitiveContains("connecting") {
                return "arrow.clockwise.circle.fill"
            } else {
                return "circle"
            }
        }
        
        // 获取显示状态文案（始终本地化，不透传英文状态）
        public var displayStatus: String {
            if isConnectedState {
                return NSLocalizedString("Connected", comment: "Live Activity status: connected")
            } else if isFailedState {
                return NSLocalizedString("Connection Failed", comment: "Live Activity status: failed")
            } else if connectionStatusCode == 1 {
                return NSLocalizedString("ADB Connected", comment: "Live Activity status: ADB connected")
            } else if connectionStatusCode == 2 {
                return NSLocalizedString("Initializing", comment: "Live Activity status: initializing")
            } else if connectionStatusCode == 4 {
                return NSLocalizedString("Connecting", comment: "Live Activity status: connecting")
            } else if connectionStatusCode == 0 {
                return NSLocalizedString("Disconnected", comment: "Live Activity status: disconnected")
            } else {
                return NSLocalizedString(connectionStatus, comment: "Live Activity fallback status")
            }
        }
    }
    
    // 静态属性，不会更改
    public var activityId: String
    
    public init(activityId: String) {
        self.activityId = activityId
    }
} 
