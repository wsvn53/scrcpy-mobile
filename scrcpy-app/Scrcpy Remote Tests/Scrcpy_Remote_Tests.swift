//
//  Scrcpy_Remote_Tests.swift
//  Scrcpy Remote Tests
//
//  Created by Ethan on 12/14/24.
//

import Foundation
import Testing
@testable import Scrcpy_Remote

struct Scrcpy_Remote_Tests {

    @Test func sessionManager_save() async throws {
        let sessionManager = SessionManager.shared
        let session = ScrcpySessionModel()
        session.host = "127.0.0.1"
        session.port = "5901"
        session.vncOptions.vncUser = "user"
        session.vncOptions.vncPassword = "password"
        sessionManager.saveSession(session)
        defer {
            // Always clean up synthetic test session so running tests never pollutes the user's device list
            sessionManager.deleteSession(id: session.id)
        }

        print("Saved & cleaned test session:", session.id)
    }
    
    @Test func sessionManager_load() async throws {
        let sessionManager = SessionManager.shared
        let sessions = sessionManager.loadSessions()
        print("Loaded sessions:", sessions)
    }

    @Test func sessionListOperations_batchDeleteReorderAndQuickSort() {
        let a = ScrcpySessionModel(host: "adb://192.168.1.20", port: "5555", sessionName: "Beta Phone")
        a.hasCustomSessionName = true
        a.lastConnectedAt = Date(timeIntervalSince1970: 200)

        let b = ScrcpySessionModel(host: "vnc://192.168.1.10", port: "5900", sessionName: "Alpha Mac")
        b.hasCustomSessionName = true
        b.lastConnectedAt = Date(timeIntervalSince1970: 500)

        let c = ScrcpySessionModel(host: "adb://192.168.1.30", port: "5555", sessionName: "Gamma Pad")
        c.hasCustomSessionName = true
        c.lastConnectedAt = Date(timeIntervalSince1970: 100)

        let list = [a, b, c]

        // 1. Batch delete
        let afterDelete = SessionListOperations.removing(ids: [a.id, c.id], from: list)
        #expect(afterDelete.map(\.id) == [b.id])

        // 2. Drag move & move to top & step move
        let dragged = SessionListOperations.moving(sourceId: c.id, toTargetId: a.id, in: list)
        #expect(dragged.map(\.id) == [c.id, a.id, b.id])

        let movedTop = SessionListOperations.moving(id: b.id, by: Int.min, in: list)
        #expect(movedTop.map(\.id) == [b.id, a.id, c.id])

        let movedDown = SessionListOperations.moving(id: a.id, by: 1, in: list)
        #expect(movedDown.map(\.id) == [b.id, a.id, c.id])

        // 3. Explicit ID reordering preserves unspecified items at tail
        let reordered = SessionListOperations.reordering(by: [c.id, b.id], in: list)
        #expect(reordered.map(\.id) == [c.id, b.id, a.id])

        // 4. Quick sorts & custom order preservation
        #expect(SessionListOperations.sorted(list, by: .custom).map(\.id) == [a.id, b.id, c.id])
        #expect(SessionListOperations.sorted(list, by: .nameAscending).map(\.id) == [b.id, a.id, c.id])
        #expect(SessionListOperations.sorted(list, by: .nameDescending).map(\.id) == [c.id, a.id, b.id])
        #expect(SessionListOperations.sorted(list, by: .recentConnected).map(\.id) == [b.id, a.id, c.id])
        #expect(SessionListOperations.sorted(list, by: .adbFirst).map(\.id) == [a.id, c.id, b.id])
        #expect(SessionListOperations.sorted(list, by: .addressAscending).map(\.id) == [b.id, a.id, c.id])

        // 5. Custom groups, group ordering, rename, clear, and protocol grouping
        _ = SessionListOperations.assigningGroup("主力机", to: [a.id], in: list)
        _ = SessionListOperations.assigningGroup("办公设备", to: [b.id], in: list)
        let customOrder = ["办公设备", "主力机"]
        let grouped = SessionListOperations.groupedSections(
            sessions: list.map { ScrcpySession(sessionModel: $0) },
            groupingMode: .customGroup,
            customGroupOrder: customOrder
        )
        #expect(grouped.count == 3)
        #expect(grouped[0].title == "办公设备")
        #expect(grouped[0].sessions.map(\.id) == [b.id])
        #expect(grouped[1].title == "主力机")
        #expect(grouped[1].sessions.map(\.id) == [a.id])
        #expect(grouped[2].isUngroupedBucket == true)
        #expect(grouped[2].sessions.map(\.id) == [c.id])

        _ = SessionListOperations.renamingGroup(from: "主力机", to: "日常手机", in: list)
        #expect(a.normalizedGroupName == "日常手机")
        _ = SessionListOperations.clearingGroup("日常手机", in: list)
        #expect(a.normalizedGroupName == nil)

        let byProtocol = SessionListOperations.groupedSections(
            sessions: list.map { ScrcpySession(sessionModel: $0) },
            groupingMode: .protocolType
        )
        #expect(byProtocol.count == 2)
        #expect(byProtocol[0].sessions.map(\.id) == [a.id, c.id])
        #expect(byProtocol[1].sessions.map(\.id) == [b.id])
    }

}
