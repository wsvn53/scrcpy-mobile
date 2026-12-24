//
//  SessionsView.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/8/24.
//

import SwiftUI
import UniformTypeIdentifiers

// MARK: - Session Display Wrapper

struct ScrcpySession: Codable, Identifiable {
    var id: UUID {
        sessionModel.id
    }

    var title: String {
        sessionModel.displayTitle
    }

    var imageName: String = ""

    var deviceType: String {
        sessionModel.deviceType.rawValue
    }

    var deviceIdentity: DeviceIdentity? {
        sessionModel.effectiveIdentity
    }

    var brandProfile: DeviceBrandProfile {
        sessionModel.brandProfile
    }

    /// Clean metadata subtitle showing manufacturer, market/model name, or device name.
    var identitySubtitle: String? {
        deviceIdentity?.summarySubtitle(excludingTitle: title)
    }

    /// Secondary device name when the user gave this session a custom alias that differs
    /// from the device's own configured name.
    var originalDeviceNameIfDifferent: String? {
        guard sessionModel.isCustomNamed,
              let devName = deviceIdentity?.resolvedDeviceName,
              devName.caseInsensitiveCompare(title) != .orderedSame else {
            return nil
        }
        return devName
    }

    var addressDisplay: String {
        "\(sessionModel.hostReal):\(sessionModel.port)"
    }

    var protocolDisplayName: String {
        sessionModel.deviceType == .adb ? "ADB" : "VNC"
    }

    var sessionModel: ScrcpySessionModel = ScrcpySessionModel()

    init() {}

    init(sessionModel: ScrcpySessionModel) {
        self.sessionModel = sessionModel
    }
}

// MARK: - Protocol Filter

private enum SessionFilterOption: String, CaseIterable, Identifiable {
    case all
    case adb
    case vnc
    case tailscale

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .all: return "All"
        case .adb: return "ADB"
        case .vnc: return "VNC"
        case .tailscale: return "Tailscale"
        }
    }

    var symbolName: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .adb: return "smartphone"
        case .vnc: return "desktopcomputer"
        case .tailscale: return "network"
        }
    }

    func matches(_ session: ScrcpySession) -> Bool {
        switch self {
        case .all: return true
        case .adb: return session.sessionModel.deviceType == .adb
        case .vnc: return session.sessionModel.deviceType == .vnc
        case .tailscale: return session.sessionModel.useTailscale
        }
    }
}

// MARK: - SessionsView

struct SessionsView: View {
    @Binding var savedSessions: [ScrcpySession]
    var onDeleteSession: ((UUID) -> Void)?
    var onDeleteSessions: ((Set<UUID>) -> Void)? = nil
    var onReorderSessions: (([UUID]) -> Void)? = nil
    var onAssignGroup: ((String?, Set<UUID>) -> Void)? = nil
    var onRenameGroup: ((String, String) -> Void)? = nil
    var onClearGroup: ((String) -> Void)? = nil
    var onConnectSession: ((ScrcpySession) -> Void)?
    var onConnectVirtualDesktop: ((ScrcpySession) -> Void)? = nil
    var onOpenAppLauncher: ((ScrcpySession) -> Void)? = nil
    var onEditSession: ((ScrcpySession) -> Void)?
    var onDuplicateSession: ((ScrcpySession) -> Void)?
    var onCreateSession: (() -> Void)? = nil
    var onQRPairing: (() -> Void)? = nil
    var onOpenNearbyDevices: (() -> Void)? = nil
    var onSaveDiscoveredDevice: ((DiscoveredADBService) -> Void)? = nil

    @ObservedObject private var discoveryService = ADBDiscoveryService.shared
    @ObservedObject private var listPrefs = SessionListPreferencesStore.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var searchText: String = ""
    @State private var selectedFilter: SessionFilterOption = .all

    @State private var testingLatencySessionId: UUID? = nil
    @State private var probingIdentitySessionIds: Set<UUID> = []
    @State private var identityFeedbacks: [UUID: IdentityFeedbackBanner] = [:]
    @State private var latencyResults: [UUID: Double] = [:]
    @State private var latencyErrors: [UUID: String] = [:]
    @State private var isRefreshing: Bool = false
    @State private var showingDeleteAlert = false
    @State private var sessionToDelete: ScrcpySession? = nil
    @State private var isManagingList: Bool = false
    @State private var selectedSessionIds: Set<UUID> = []
    @State private var showingBatchDeleteAlert: Bool = false
    @State private var draggingSessionId: UUID? = nil
    @State private var showingNewGroupAlert: Bool = false
    @State private var newGroupTargetIds: Set<UUID> = []
    @State private var newGroupNameDraft: String = ""
    @State private var renamingGroupOldName: String? = nil
    @State private var renameGroupDraft: String = ""
    @State private var showingCopyConfirmation = false
    @State private var copyConfirmationTitle = ""
    @State private var copyConfirmationMessage = ""

    // Auto latency test state
    @State private var hasInitialized: Bool = false
    @State private var lastSessionsHash: Int = 0
    @State private var autoTestEnabled: Bool = true

    private var availableCustomGroups: [String] {
        SessionListOperations.availableCustomGroups(
            in: savedSessions.map(\.sessionModel),
            preferredOrder: listPrefs.customGroupOrder
        )
    }

    private var filteredSessions: [ScrcpySession] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = savedSessions.filter { session in
            guard selectedFilter.matches(session) else { return false }
            guard !query.isEmpty else { return true }

            let haystackParts: [String?] = [
                session.title,
                session.sessionModel.sessionName,
                session.sessionModel.normalizedGroupName,
                session.sessionModel.hostReal,
                session.sessionModel.port,
                session.protocolDisplayName,
                session.deviceIdentity?.resolvedManufacturer,
                session.deviceIdentity?.localizedManufacturerName,
                session.deviceIdentity?.resolvedModelDisplay,
                session.deviceIdentity?.model,
                session.deviceIdentity?.resolvedDeviceName
            ]
            return haystackParts.compactMap { $0?.lowercased() }.contains { $0.contains(query) }
        }
        guard listPrefs.sortOrder != .custom else { return filtered }
        let sortedModels = SessionListOperations.sorted(filtered.map(\.sessionModel), by: listPrefs.sortOrder)
        return sortedModels.map { ScrcpySession(sessionModel: $0) }
    }

    private var groupedSections: [SessionGroupSection] {
        SessionListOperations.groupedSections(
            sessions: filteredSessions,
            groupingMode: listPrefs.groupingMode,
            customGroupOrder: listPrefs.customGroupOrder
        )
    }

    private var availableFilters: [SessionFilterOption] {
        var filters: [SessionFilterOption] = [.all]
        if savedSessions.contains(where: { $0.sessionModel.deviceType == .adb }) {
            filters.append(.adb)
        }
        if savedSessions.contains(where: { $0.sessionModel.deviceType == .vnc }) {
            filters.append(.vnc)
        }
        if savedSessions.contains(where: { $0.sessionModel.useTailscale }) {
            filters.append(.tailscale)
        }
        return filters
    }

    private func gridColumns(for width: CGFloat) -> [GridItem] {
        let count = IPadLayoutMetrics.sessionGridColumnCount(
            containerWidth: width,
            isRegularWidth: horizontalSizeClass == .regular
        )
        let spacing: CGFloat = horizontalSizeClass == .regular ? 16 : ScrcpyDesign.gridSpacing
        return Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .top), count: count)
    }

    private var unsavedLANDevices: [DiscoveredADBService] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard selectedFilter == .all || selectedFilter == .adb else { return [] }
        let devices = discoveryService.unsavedConnectableDevices(excluding: savedSessions.map(\.sessionModel))
        guard !query.isEmpty else { return devices }
        return devices.filter { service in
            let parts: [String?] = [
                service.displayTitle,
                service.host,
                String(service.port),
                service.serviceName,
                service.inferredIdentity?.resolvedManufacturer,
                service.inferredIdentity?.resolvedModelDisplay
            ]
            return parts.compactMap { $0?.lowercased() }.contains { $0.contains(query) }
        }
    }

    var body: some View {
        ZStack {
            Color(UIColor.systemGroupedBackground)
                .ignoresSafeArea()

            if savedSessions.isEmpty && unsavedLANDevices.isEmpty {
                emptyStateView
            } else {
                sessionsScrollContent
            }
        }
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: Text("Search devices, models, or hosts")
        )
        .onAppear {
            triggerAutoLatencyTestIfNeeded()
        }
        .onChange(of: savedSessions.map(\.id)) { newIds in
            if !availableFilters.contains(selectedFilter) {
                selectedFilter = .all
            }
            let validSet = Set(newIds)
            selectedSessionIds = selectedSessionIds.intersection(validSet)
            if savedSessions.isEmpty {
                isManagingList = false
            }
            triggerAutoLatencyTestIfNeeded()
        }
        .alert("Delete Selected Sessions", isPresented: $showingBatchDeleteAlert) {
            Button(
                String(
                    format: NSLocalizedString("Delete (%d)", comment: "Confirm batch delete button"),
                    selectedSessionIds.count
                ),
                role: .destructive
            ) {
                let idsToDelete = selectedSessionIds
                withAnimation(.easeInOut(duration: 0.2)) {
                    savedSessions.removeAll { idsToDelete.contains($0.id) }
                    selectedSessionIds.removeAll()
                    if savedSessions.isEmpty {
                        isManagingList = false
                    }
                }
                if let onDeleteSessions {
                    onDeleteSessions(idsToDelete)
                } else {
                    for id in idsToDelete {
                        onDeleteSession?(id)
                    }
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(String(
                format: NSLocalizedString("Are you sure you want to delete %d selected session(s)?\n\nThis action cannot be undone.", comment: "Batch delete sessions confirmation"),
                selectedSessionIds.count
            ))
        }
        .alert("Delete Session", isPresented: $showingDeleteAlert) {
            Button("Delete", role: .destructive) {
                if let session = sessionToDelete {
                    savedSessions.removeAll { $0.id == session.id }
                    onDeleteSession?(session.id)
                    sessionToDelete = nil
                }
            }
            Button("Cancel", role: .cancel) {
                sessionToDelete = nil
            }
        } message: {
            Text(String(
                format: NSLocalizedString("Are you sure you want to delete '%@'?\n\nThis action cannot be undone.", comment: "Delete session confirmation"),
                sessionToDelete?.title ?? ""
            ))
        }
        .alert("New Group", isPresented: $showingNewGroupAlert) {
            TextField("Group name (e.g. Daily Phones)", text: $newGroupNameDraft)
            Button("Save") {
                let trimmed = newGroupNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    assignGroupToSessions(trimmed, ids: newGroupTargetIds)
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        listPrefs.groupingMode = .customGroup
                    }
                }
                newGroupNameDraft = ""
                newGroupTargetIds = []
            }
            Button("Cancel", role: .cancel) {
                newGroupNameDraft = ""
                newGroupTargetIds = []
            }
        } message: {
            Text("Enter a group name to organize the selected device(s).")
        }
        .alert("Rename Group", isPresented: Binding(
            get: { renamingGroupOldName != nil },
            set: { if !$0 { renamingGroupOldName = nil } }
        )) {
            TextField("Group name", text: $renameGroupDraft)
            Button("Save") {
                let trimmed = renameGroupDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if let oldName = renamingGroupOldName, !trimmed.isEmpty, oldName != trimmed {
                    renameCustomGroup(from: oldName, to: trimmed)
                }
                renamingGroupOldName = nil
                renameGroupDraft = ""
            }
            Button("Cancel", role: .cancel) {
                renamingGroupOldName = nil
                renameGroupDraft = ""
            }
        } message: {
            Text("Rename this device group.")
        }
        .alert(copyConfirmationTitle, isPresented: $showingCopyConfirmation) {
            Button("OK") { }
        } message: {
            Text(copyConfirmationMessage)
        }
    }

    // MARK: - Main Scroll Content

    private var shouldShowDiscoveryBanner: Bool {
        discoveryService.isScanningLAN ||
        discoveryService.recentAutoAddedMessage != nil ||
        !discoveryService.pairingServices.isEmpty
    }

    private var sessionsScrollContent: some View {
        GeometryReader { geometry in
            let isRegular = horizontalSizeClass == .regular
            let hPadding = IPadLayoutMetrics.pageHorizontalPadding(isRegularWidth: isRegular)
            let effectiveWidth = min(geometry.size.width, IPadLayoutMetrics.maxGridContainerWidth) - hPadding * 2
            let columns = gridColumns(for: max(320, effectiveWidth))

            ScrollView {
                VStack(alignment: .leading, spacing: isRegular ? 16 : 14) {
                    if shouldShowDiscoveryBanner && !isManagingList {
                        discoveryStatusBanner
                    }

                    if isManagingList {
                        batchManagementBar
                    } else {
                        listControlsToolbarRow
                    }

                    // Dedicated LAN Devices section (never auto-saved; tap connects, long-press saves)
                    if !isManagingList && !unsavedLANDevices.isEmpty {
                        lanDevicesSection(columns: columns, isRegular: isRegular)
                    }

                    if savedSessions.isEmpty {
                        savedListCompactEmptyHint
                    } else if filteredSessions.isEmpty {
                        filteredEmptyView
                    } else {
                        let sections = groupedSections
                        let customGroupNames = sections.filter(\.isCustomGroup).map(\.title)
                        VStack(alignment: .leading, spacing: isRegular ? 20 : 16) {
                            ForEach(sections) { section in
                                VStack(alignment: .leading, spacing: 10) {
                                    if listPrefs.groupingMode != .none {
                                        groupSectionHeader(section: section, activeCustomGroupNames: customGroupNames)
                                    }

                                    if listPrefs.groupingMode == .none || !listPrefs.collapsedGroupIDs.contains(section.id) {
                                        let sectionIds = section.sessions.map(\.id)
                                        LazyVGrid(columns: columns, spacing: isRegular ? 16 : ScrcpyDesign.gridSpacing) {
                                            ForEach(Array(section.sessions.enumerated()), id: \.element.id) { index, session in
                                                SessionHomeCardView(
                                                    session: session,
                                                    latencyMs: latencyResults[session.id],
                                                    hasLatencyError: latencyErrors[session.id] != nil,
                                                    isTestingLatency: testingLatencySessionId == session.id,
                                                    isProbingIdentity: probingIdentitySessionIds.contains(session.id),
                                                    identityFeedback: identityFeedbacks[session.id],
                                                    isManagingList: isManagingList,
                                                    isSelected: selectedSessionIds.contains(session.id),
                                                    canMoveEarlier: index > 0,
                                                    canMoveLater: index < sectionIds.count - 1,
                                                    availableCustomGroups: availableCustomGroups,
                                                    onToggleSelect: {
                                                        ScrcpyHaptics.selectionChanged()
                                                        if selectedSessionIds.contains(session.id) {
                                                            selectedSessionIds.remove(session.id)
                                                        } else {
                                                            selectedSessionIds.insert(session.id)
                                                        }
                                                    },
                                                    onMoveTop: {
                                                        ScrcpyHaptics.lightImpact()
                                                        moveSessionWithinSection(id: session.id, sectionIds: sectionIds, by: Int.min)
                                                    },
                                                    onMoveEarlier: {
                                                        ScrcpyHaptics.lightImpact()
                                                        moveSessionWithinSection(id: session.id, sectionIds: sectionIds, by: -1)
                                                    },
                                                    onMoveLater: {
                                                        ScrcpyHaptics.lightImpact()
                                                        moveSessionWithinSection(id: session.id, sectionIds: sectionIds, by: 1)
                                                    },
                                                    onAssignGroup: { group in
                                                        ScrcpyHaptics.selectionChanged()
                                                        assignGroupToSessions(group, ids: [session.id])
                                                    },
                                                    onCreateNewGroupForSession: {
                                                        newGroupTargetIds = [session.id]
                                                        newGroupNameDraft = ""
                                                        showingNewGroupAlert = true
                                                    },
                                                    onEnterManageMode: {
                                                        ScrcpyHaptics.lightImpact()
                                                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                                            isManagingList = true
                                                            selectedSessionIds = [session.id]
                                                        }
                                                    },
                                                    onConnect: {
                                                        onConnectSession?(session)
                                                    },
                                                    onConnectVirtualDesktop: {
                                                        onConnectVirtualDesktop?(session)
                                                    },
                                                    onOpenAppLauncher: {
                                                        onOpenAppLauncher?(session)
                                                    },
                                                    onTapLatency: {
                                                        guard testingLatencySessionId == nil else { return }
                                                        ScrcpyHaptics.lightImpact()
                                                        testLatency(for: session)
                                                    },
                                                    onEdit: {
                                                        ScrcpyHaptics.lightImpact()
                                                        onEditSession?(session)
                                                    },
                                                    onRefreshIdentity: {
                                                        ScrcpyHaptics.lightImpact()
                                                        refreshDeviceIdentity(for: session)
                                                    },
                                                    onDismissFeedback: {
                                                        withAnimation(.easeOut(duration: 0.2)) {
                                                            identityFeedbacks.removeValue(forKey: session.id)
                                                        }
                                                    },
                                                    onCopyAddress: {
                                                        copyAddress(for: session)
                                                    },
                                                    onDuplicate: {
                                                        ScrcpyHaptics.lightImpact()
                                                        onDuplicateSession?(createDuplicateSession(from: session))
                                                    },
                                                    onCopyURLScheme: {
                                                        copyURLScheme(for: session)
                                                    },
                                                    onDelete: {
                                                        sessionToDelete = session
                                                        showingDeleteAlert = true
                                                    }
                                                )
                                                .onDrag {
                                                    guard isManagingList else { return NSItemProvider() }
                                                    draggingSessionId = session.id
                                                    return NSItemProvider(object: session.id.uuidString as NSString)
                                                }
                                                .onDrop(
                                                    of: [UTType.plainText],
                                                    delegate: SessionReorderDropDelegate(
                                                        targetSessionId: session.id,
                                                        isEnabled: isManagingList,
                                                        draggingSessionId: $draggingSessionId,
                                                        onMove: { sourceId, targetId in
                                                            moveSession(sourceId: sourceId, toTargetId: targetId)
                                                        }
                                                    )
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, hPadding)
                .padding(.top, isRegular ? 12 : 8)
                .padding(.bottom, 28)
                .frame(maxWidth: IPadLayoutMetrics.maxGridContainerWidth)
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                await performManualRefresh()
            }
        }
    }

    // MARK: - List Controls (Filters + Grouping + Sort + Multi-Select Management)

    private var listControlsToolbarRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            if availableFilters.count > 2 {
                filterStrip
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    // Grouping mode picker
                    Menu {
                        ForEach(SessionListGroupingMode.allCases) { mode in
                            Button {
                                ScrcpyHaptics.selectionChanged()
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                    listPrefs.groupingMode = mode
                                }
                            } label: {
                                HStack {
                                    Label(mode.localizedTitle, systemImage: mode.symbolName)
                                    if listPrefs.groupingMode == mode {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: listPrefs.groupingMode == .none ? "folder" : "folder.fill")
                                .font(.caption.weight(.semibold))
                            Text(listPrefs.groupingMode.shortBadgeTitle)
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundColor(listPrefs.groupingMode == .none ? .primary : .white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .adaptiveGlassCapsule(
                            tint: listPrefs.groupingMode == .none ? nil : .accentColor,
                            interactive: true
                        )
                    }

                    // Dynamic Sort mode picker (Custom / Recently Connected / Name / Protocol / Host)
                    Menu {
                        ForEach(SessionListSortOrder.allCases) { order in
                            Button {
                                ScrcpyHaptics.selectionChanged()
                                selectSortMode(order)
                            } label: {
                                HStack {
                                    Label(order.localizedTitle, systemImage: order.symbolName)
                                    if listPrefs.sortOrder == order {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }

                        Divider()

                        Button {
                            ScrcpyHaptics.lightImpact()
                            enterCustomReorderMode()
                        } label: {
                            Label("Custom Order (Drag / Move)", systemImage: "arrow.up.and.down.text.horizontal")
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.caption.weight(.semibold))
                            Text(listPrefs.sortOrder.shortBadgeTitle)
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundColor(listPrefs.sortOrder == .recentConnected ? .white : .primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .adaptiveGlassCapsule(
                            tint: listPrefs.sortOrder == .recentConnected ? .teal : nil,
                            interactive: true
                        )
                    }

                    // Multi-select & Reorder mode entry
                    Button {
                        ScrcpyHaptics.lightImpact()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            selectedSessionIds.removeAll()
                            isManagingList = true
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle")
                                .font(.caption.weight(.semibold))
                            Text("Select")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundColor(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .adaptiveGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var batchManagementBar: some View {
        let visibleIds = Set(filteredSessions.map(\.id))
        let allVisibleSelected = !visibleIds.isEmpty && visibleIds.isSubset(of: selectedSessionIds)

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    ScrcpyHaptics.selectionChanged()
                    if allVisibleSelected {
                        selectedSessionIds.subtract(visibleIds)
                    } else {
                        selectedSessionIds.formUnion(visibleIds)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: allVisibleSelected ? "checkmark.circle.fill" : "circle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(allVisibleSelected ? .accentColor : .secondary)
                        Text(allVisibleSelected ? "Deselect All" : "Select All")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .adaptiveGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)

                // Batch assign group menu
                Menu {
                    if !availableCustomGroups.isEmpty {
                        ForEach(availableCustomGroups, id: \.self) { group in
                            Button {
                                ScrcpyHaptics.selectionChanged()
                                assignGroupToSessions(group, ids: selectedSessionIds)
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                    listPrefs.groupingMode = .customGroup
                                }
                            } label: {
                                Label(group, systemImage: "folder.fill")
                            }
                        }
                        Divider()
                    }
                    Button {
                        newGroupTargetIds = selectedSessionIds
                        newGroupNameDraft = ""
                        showingNewGroupAlert = true
                    } label: {
                        Label("New Group...", systemImage: "folder.badge.plus")
                    }
                    Button(role: .destructive) {
                        ScrcpyHaptics.selectionChanged()
                        assignGroupToSessions(nil, ids: selectedSessionIds)
                    } label: {
                        Label("Remove from Group", systemImage: "folder.badge.minus")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder.badge.plus")
                            .font(.caption.weight(.semibold))
                        Text("Group")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundColor(selectedSessionIds.isEmpty ? .secondary : .accentColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .adaptiveGlassCapsule(interactive: true)
                }
                .disabled(selectedSessionIds.isEmpty)

                Button {
                    ScrcpyHaptics.mediumImpact()
                    showingBatchDeleteAlert = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "trash.fill")
                            .font(.caption.weight(.semibold))
                        Text(
                            selectedSessionIds.isEmpty
                                ? NSLocalizedString("Delete", comment: "Delete button")
                                : String(format: NSLocalizedString("Delete (%d)", comment: "Delete selected count button"), selectedSessionIds.count)
                        )
                        .font(.subheadline.weight(.semibold))
                    }
                    .foregroundColor(selectedSessionIds.isEmpty ? .secondary : .white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        Capsule()
                            .fill(selectedSessionIds.isEmpty ? Color(UIColor.tertiarySystemFill) : Color.red)
                    )
                }
                .buttonStyle(.plain)
                .disabled(selectedSessionIds.isEmpty)

                Button {
                    ScrcpyHaptics.lightImpact()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        isManagingList = false
                        selectedSessionIds.removeAll()
                        draggingSessionId = nil
                    }
                } label: {
                    Text("Done")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .adaptiveGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func groupSectionHeader(section: SessionGroupSection, activeCustomGroupNames: [String]) -> some View {
        let isCollapsed = listPrefs.collapsedGroupIDs.contains(section.id)
        let customIdx = activeCustomGroupNames.firstIndex(of: section.title)

        HStack(spacing: 8) {
            Button {
                ScrcpyHaptics.selectionChanged()
                withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                    listPrefs.toggleCollapsed(groupID: section.id)
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.secondary)
                        .frame(width: 12)

                    Image(systemName: section.symbolName)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(section.isUngroupedBucket ? .secondary : .accentColor)

                    Text(section.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    Text("\(section.sessions.count)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color(UIColor.tertiarySystemFill)))
                }
            }
            .buttonStyle(.plain)

            Spacer()

            if section.isCustomGroup {
                if isManagingList, let idx = customIdx {
                    HStack(spacing: 4) {
                        Button {
                            ScrcpyHaptics.lightImpact()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                listPrefs.moveCustomGroup(section.title, by: -1, activeGroupNames: activeCustomGroupNames)
                            }
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.caption.weight(.bold))
                                .foregroundColor(idx > 0 ? .primary : .secondary.opacity(0.35))
                                .frame(width: 26, height: 26)
                                .adaptiveGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .disabled(idx <= 0)

                        Button {
                            ScrcpyHaptics.lightImpact()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                listPrefs.moveCustomGroup(section.title, by: 1, activeGroupNames: activeCustomGroupNames)
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.bold))
                                .foregroundColor(idx < activeCustomGroupNames.count - 1 ? .primary : .secondary.opacity(0.35))
                                .frame(width: 26, height: 26)
                                .adaptiveGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .disabled(idx >= activeCustomGroupNames.count - 1)
                    }
                }

                Menu {
                    Button {
                        renamingGroupOldName = section.title
                        renameGroupDraft = section.title
                    } label: {
                        Label("Rename Group", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        ScrcpyHaptics.lightImpact()
                        clearCustomGroup(section.title)
                    } label: {
                        Label("Ungroup Devices", systemImage: "folder.badge.minus")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 28, height: 26)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private func selectSortMode(_ order: SessionListSortOrder) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            listPrefs.sortOrder = order
        }
    }

    private func enterCustomReorderMode() {
        // Materialize current display order into savedSessions before switching to .custom
        // so dragging/moving starts smoothly from what the user currently sees.
        if listPrefs.sortOrder != .custom {
            let materialized = SessionListOperations.sorted(savedSessions.map(\.sessionModel), by: listPrefs.sortOrder)
            savedSessions = materialized.map { ScrcpySession(sessionModel: $0) }
            onReorderSessions?(materialized.map(\.id))
            listPrefs.sortOrder = .custom
        }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            isManagingList = true
        }
    }

    private func ensureCustomOrderMaterialized() {
        guard listPrefs.sortOrder != .custom else { return }
        let materialized = SessionListOperations.sorted(savedSessions.map(\.sessionModel), by: listPrefs.sortOrder)
        savedSessions = materialized.map { ScrcpySession(sessionModel: $0) }
        listPrefs.sortOrder = .custom
    }

    private func moveSessionWithinSection(id: UUID, sectionIds: [UUID], by delta: Int) {
        ensureCustomOrderMaterialized()
        guard let localIdx = sectionIds.firstIndex(of: id) else { return }
        let targetLocalIdx: Int = (delta == Int.min)
            ? 0
            : max(0, min(sectionIds.count - 1, localIdx + delta))
        guard targetLocalIdx != localIdx else { return }
        let targetId = sectionIds[targetLocalIdx]
        moveSession(sourceId: id, toTargetId: targetId)
    }

    private func moveSession(sourceId: UUID, toTargetId targetId: UUID) {
        ensureCustomOrderMaterialized()
        let models = savedSessions.map(\.sessionModel)
        let reordered = SessionListOperations.moving(sourceId: sourceId, toTargetId: targetId, in: models)
        let orderedIds = reordered.map(\.id)
        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
            savedSessions = reordered.map { ScrcpySession(sessionModel: $0) }
        }
        onReorderSessions?(orderedIds)
    }

    private func assignGroupToSessions(_ groupName: String?, ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let models = savedSessions.map(\.sessionModel)
        let updated = SessionListOperations.assigningGroup(groupName, to: ids, in: models)
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            savedSessions = updated.map { ScrcpySession(sessionModel: $0) }
        }
        if let onAssignGroup {
            onAssignGroup(groupName, ids)
        } else {
            SessionManager.shared.assignGroup(groupName, to: ids)
        }
    }

    private func renameCustomGroup(from oldName: String, to newName: String) {
        let models = savedSessions.map(\.sessionModel)
        let updated = SessionListOperations.renamingGroup(from: oldName, to: newName, in: models)
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            savedSessions = updated.map { ScrcpySession(sessionModel: $0) }
        }
        if let onRenameGroup {
            onRenameGroup(oldName, newName)
        } else {
            SessionManager.shared.renameGroup(from: oldName, to: newName)
        }
    }

    private func clearCustomGroup(_ groupName: String) {
        let models = savedSessions.map(\.sessionModel)
        let updated = SessionListOperations.clearingGroup(groupName, in: models)
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            savedSessions = updated.map { ScrcpySession(sessionModel: $0) }
        }
        if let onClearGroup {
            onClearGroup(groupName)
        } else {
            SessionManager.shared.clearGroup(groupName)
        }
    }

    // MARK: - Filter Strip

    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            AdaptiveGlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(availableFilters) { option in
                        let isSelected = selectedFilter == option
                        Button {
                            ScrcpyHaptics.selectionChanged()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                selectedFilter = option
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: option.symbolName)
                                    .font(.caption.weight(.semibold))
                                Text(option.titleKey)
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundColor(isSelected ? .white : .primary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 7)
                            .adaptiveGlassCapsule(
                                tint: isSelected ? .accentColor : nil,
                                interactive: true
                            )
                        }
                        .buttonStyle(.plain)
                        .adaptivePointerHover(.highlight)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Discovery Status Banner

    private var discoveryStatusBanner: some View {
        Button {
            ScrcpyHaptics.lightImpact()
            onOpenNearbyDevices?()
        } label: {
            HStack(spacing: 10) {
                if discoveryService.isScanningLAN {
                    ProgressView()
                        .controlSize(.small)
                } else if discoveryService.recentAutoAddedMessage != nil {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.green)
                } else {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    if let bannerMsg = discoveryService.recentAutoAddedMessage {
                        Text(bannerMsg)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    } else if discoveryService.isScanningLAN {
                        Text("Scanning local Wi-Fi for ADB devices...")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    } else if !discoveryService.pairingServices.isEmpty {
                        Text(String(
                            format: NSLocalizedString("%d Android device(s) waiting to pair nearby", comment: "Home banner: nearby pairing devices"),
                            discoveryService.pairingServices.count
                        ))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    }

                    Text("Tap to view nearby devices or pair with QR code")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if discoveryService.recentAutoAddedMessage != nil {
                    Button {
                        ScrcpyHaptics.lightImpact()
                        discoveryService.dismissAutoAddedBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.secondary)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .adaptiveGlassRounded(cornerRadius: 16, tint: nil, interactive: true)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Dedicated Unsaved LAN Devices Section

    private func lanDevicesSection(columns: [GridItem], isRegular: Bool) -> some View {
        let devices = unsavedLANDevices
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label {
                    Text(NSLocalizedString("LAN Devices", comment: "Home section header for discovered unsaved LAN ADB devices"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                } icon: {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.teal)
                }

                Text("\(devices.count)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundColor(.teal)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.teal.opacity(0.14), in: Capsule())

                Spacer(minLength: 4)

                Text(NSLocalizedString("Long-press to save", comment: "Short hint for LAN devices section"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Button {
                    ScrcpyHaptics.lightImpact()
                    discoveryService.triggerManualFullScan()
                } label: {
                    if discoveryService.isScanningLAN {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.teal)
                    }
                }
                .buttonStyle(.plain)
                .frame(width: 24, height: 24)
                .accessibilityLabel(Text(NSLocalizedString("Rescan", comment: "Rescan LAN devices")))
            }

            LazyVGrid(columns: columns, spacing: isRegular ? 14 : ScrcpyDesign.gridSpacing) {
                ForEach(devices) { service in
                    lanDeviceCard(for: service)
                }
            }
        }
    }

    private func lanDeviceCard(for service: DiscoveredADBService) -> some View {
        let brand = DeviceIdentityResolver.brandProfile(
            for: service.inferredIdentity?.resolvedManufacturer,
            deviceType: .adb
        )
        let extraCount = service.alternateEndpoints.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ManufacturerLogoBadgeView(
                    brandProfile: brand,
                    size: 40,
                    cornerRadius: 11
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(service.displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text(service.endpointDisplay)
                            .font(.caption2.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        if extraCount > 0 {
                            Text("+\(extraCount)")
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .foregroundColor(.teal)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.teal.opacity(0.14), in: Capsule())
                        }
                    }
                }

                Spacer(minLength: 4)

                MetadataCapsuleTag(service.kind.localizedBadgeTitle, tint: .teal)
            }

            HStack(spacing: 8) {
                if let serial = DeviceIdentityResolver.extractADBGUIDSerial(from: service.adbGUID ?? service.serviceName) {
                    Text("ID: \(serial.prefix(8))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                } else {
                    Text(NSLocalizedString("Temporary (not saved)", comment: "Unsaved LAN device indicator"))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    ScrcpyHaptics.mediumImpact()
                    let tempModel = discoveryService.makeTemporarySession(for: service)
                    onConnectSession?(ScrcpySession(sessionModel: tempModel))
                } label: {
                    Label(LocalizedStringKey("Connect"), systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .adaptiveProminentCapsuleButton(tint: brand.accentColor)
                .adaptivePointerHover(.highlight)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.teal.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture {
            ScrcpyHaptics.mediumImpact()
            let tempModel = discoveryService.makeTemporarySession(for: service)
            onConnectSession?(ScrcpySession(sessionModel: tempModel))
        }
        .contextMenu {
            Button {
                ScrcpyHaptics.mediumImpact()
                let tempModel = discoveryService.makeTemporarySession(for: service)
                onConnectSession?(ScrcpySession(sessionModel: tempModel))
            } label: {
                Label("Connect", systemImage: "play.fill")
            }

            Button {
                ScrcpyHaptics.lightImpact()
                let tempModel = discoveryService.makeTemporarySession(for: service)
                onOpenAppLauncher?(ScrcpySession(sessionModel: tempModel))
            } label: {
                Label(NSLocalizedString("Apps & Multi-Window", comment: "Open app launcher"), systemImage: "square.grid.2x2")
            }

            Button {
                ScrcpyHaptics.lightImpact()
                let tempModel = discoveryService.makeTemporarySession(for: service)
                onConnectVirtualDesktop?(ScrcpySession(sessionModel: tempModel))
            } label: {
                Label(NSLocalizedString("Open in Virtual Desktop (DeX)", comment: "Open in virtual desktop"), systemImage: "macwindow.on.rectangle")
            }

            Divider()

            Button {
                ScrcpyHaptics.mediumImpact()
                if let onSaveDiscoveredDevice {
                    onSaveDiscoveredDevice(service)
                } else {
                    _ = discoveryService.saveDiscoveredServiceToList(service)
                }
            } label: {
                Label(NSLocalizedString("Save to List", comment: "Save LAN device to persistent list"), systemImage: "bookmark.fill")
            }

            Button {
                UIPasteboard.general.string = service.endpointDisplay
                ScrcpyHaptics.lightImpact()
            } label: {
                Label("Copy Address", systemImage: "doc.on.doc")
            }

            Divider()

            Button(role: .destructive) {
                ScrcpyHaptics.lightImpact()
                discoveryService.ignoreDiscoveredService(service)
            } label: {
                Label(NSLocalizedString("Hide Device", comment: "Hide discovered LAN device"), systemImage: "eye.slash")
            }
        }
    }

    private var savedListCompactEmptyHint: some View {
        HStack(spacing: 10) {
            Image(systemName: "bookmark")
                .font(.subheadline)
                .foregroundColor(.secondary)
            Text(NSLocalizedString("No saved devices yet. Long-press any LAN device above and choose \"Save to List\" to keep its configuration.", comment: "Compact hint when only unsaved LAN devices exist"))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
    }

    // MARK: - Empty States

    private var emptyStateView: some View {
        VStack(spacing: 20) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.22), Color.cyan.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 92, height: 92)
                Image(systemName: discoveryService.isScanningLAN ? "antenna.radiowaves.left.and.right" : "qrcode.viewfinder")
                    .font(.system(size: 38, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(spacing: 8) {
                Text("No Scrcpy Sessions")
                    .font(.title2.weight(.bold))
                    .foregroundColor(.primary)
                Text("Pair your Android phone with a QR code or scan your Wi-Fi network to add ADB devices automatically — no manual IP entry required.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
            .padding(.horizontal, 20)

            if discoveryService.isScanningLAN {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Scanning local Wi-Fi for ADB devices...")
                        .font(.caption.weight(.medium))
                        .foregroundColor(.accentColor)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .adaptiveGlassCapsule()
            }

            VStack(spacing: 10) {
                if let onQRPairing = onQRPairing {
                    Button {
                        ScrcpyHaptics.mediumImpact()
                        onQRPairing()
                    } label: {
                        Label("QR Code Pairing", systemImage: "qrcode.viewfinder")
                            .font(.headline)
                            .frame(maxWidth: 260)
                            .padding(.vertical, 4)
                    }
                    .adaptiveProminentCapsuleButton()
                    .controlSize(.large)
                }

                Button {
                    ScrcpyHaptics.lightImpact()
                    discoveryService.triggerManualFullScan()
                    onOpenNearbyDevices?()
                } label: {
                    Label("Scan Nearby Devices", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: 260)
                        .padding(.vertical, 4)
                }
                .adaptiveGlassCapsuleButton()
                .controlSize(.large)

                if let onCreateSession = onCreateSession {
                    Button {
                        ScrcpyHaptics.lightImpact()
                        onCreateSession()
                    } label: {
                        Label("Add Manually", systemImage: "plus")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.secondary)
                            .padding(.top, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 4)
        }
        .padding(28)
        .frame(maxWidth: 420)
    }

    private var filteredEmptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 32, weight: .medium))
                .foregroundColor(.secondary)
            Text("No Matching Devices")
                .font(.headline)
            Text("Try adjusting your search or protocol filter.")
                .font(.subheadline)
                .foregroundColor(.secondary)
            Button("Reset Filters") {
                ScrcpyHaptics.lightImpact()
                withAnimation {
                    searchText = ""
                    selectedFilter = .all
                }
            }
            .adaptiveGlassCapsuleButton()
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 52)
    }

    // MARK: - Actions & Clipboard Helpers

    private func refreshDeviceIdentity(for session: ScrcpySession) {
        let sessionId = session.id
        guard !probingIdentitySessionIds.contains(sessionId) else { return }

        withAnimation(.easeInOut(duration: 0.18)) {
            probingIdentitySessionIds.insert(sessionId)
            identityFeedbacks.removeValue(forKey: sessionId)
        }

        DeviceIdentityProbeService.shared.refreshIdentityWithOutcome(for: session.sessionModel) { outcome in
            let feedback: IdentityFeedbackBanner
            switch outcome {
            case .success(let identity):
                let summary = identity.summarySubtitle() ?? identity.resolvedDeviceName ?? identity.resolvedModelDisplay ?? session.addressDisplay
                let text = String(
                    format: NSLocalizedString("Identified: %@", comment: "Device identity probe succeeded banner"),
                    summary
                )
                feedback = IdentityFeedbackBanner(isSuccess: true, message: text)
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.success)

                // Immediately reflect updated identity in the bound array as well
                if let idx = savedSessions.firstIndex(where: { $0.id == sessionId }) {
                    var updated = savedSessions[idx]
                    updated.sessionModel.deviceIdentity = updated.sessionModel.deviceIdentity?.merged(with: identity) ?? identity
                    savedSessions[idx] = updated
                }

            case .failure(let reason):
                feedback = IdentityFeedbackBanner(isSuccess: false, message: reason.localizedMessage)
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.warning)
            }

            withAnimation(.easeInOut(duration: 0.22)) {
                probingIdentitySessionIds.remove(sessionId)
                identityFeedbacks[sessionId] = feedback
            }

            let token = feedback.id
            let dismissDelay: TimeInterval = feedback.isSuccess ? 4.0 : 6.0
            DispatchQueue.main.asyncAfter(deadline: .now() + dismissDelay) {
                if identityFeedbacks[sessionId]?.id == token {
                    withAnimation(.easeOut(duration: 0.25)) {
                        identityFeedbacks.removeValue(forKey: sessionId)
                    }
                }
            }
        }
    }

    private func copyAddress(for session: ScrcpySession) {
        ScrcpyHaptics.lightImpact()
        UIPasteboard.general.string = session.addressDisplay
        copyConfirmationTitle = NSLocalizedString("Address Copied", comment: "Address copied alert title")
        copyConfirmationMessage = String(
            format: NSLocalizedString("Device address copied to clipboard:\n\n%@", comment: "Address copied alert body"),
            session.addressDisplay
        )
        showingCopyConfirmation = true
    }

    private func copyURLScheme(for session: ScrcpySession) {
        ScrcpyHaptics.lightImpact()
        let urlScheme = "scrcpy2://\(session.sessionModel.id.uuidString)"
        UIPasteboard.general.string = urlScheme
        copyConfirmationTitle = NSLocalizedString("URL Scheme Copied", comment: "URL scheme copied alert title")
        copyConfirmationMessage = String(
            format: NSLocalizedString("URL scheme has been copied to clipboard:\n\n%@", comment: "URL scheme copied message"),
            urlScheme
        )
        showingCopyConfirmation = true
    }

    // MARK: - Duplicate Session

    private func createDuplicateSession(from originalSession: ScrcpySession) -> ScrcpySession {
        let source = originalSession.sessionModel
        let newSessionModel = ScrcpySessionModel(host: source.host, port: source.port, sessionName: source.sessionName)
        newSessionModel.id = UUID()
        newSessionModel.deviceId = UUID()
        newSessionModel.useTailscale = source.useTailscale
        newSessionModel.vncOptions = source.vncOptions
        newSessionModel.adbOptions = source.adbOptions
        newSessionModel.deviceIdentity = source.deviceIdentity
        newSessionModel.hasCustomSessionName = true

        let baseName: String
        if !source.sessionName.isEmpty {
            baseName = source.sessionName
        } else {
            baseName = originalSession.title
        }

        var nextNumber = 2
        for session in savedSessions {
            let compareBaseName = !session.sessionModel.sessionName.isEmpty
                ? session.sessionModel.sessionName
                : session.title
            if compareBaseName.hasPrefix(baseName),
               let numberSuffix = extractNumberSuffix(from: compareBaseName, withBase: baseName) {
                nextNumber = max(nextNumber, numberSuffix + 1)
            }
        }

        if extractNumberSuffix(from: baseName, withBase: baseName) != nil {
            let nameWithoutSuffix = removeNumberSuffix(from: baseName)
            newSessionModel.sessionName = "\(nameWithoutSuffix) \(nextNumber)"
        } else {
            newSessionModel.sessionName = "\(baseName) \(nextNumber)"
        }

        return ScrcpySession(sessionModel: newSessionModel)
    }

    private func extractNumberSuffix(from name: String, withBase baseName: String) -> Int? {
        if name.hasPrefix(baseName) {
            let remainder = String(name.dropFirst(baseName.count)).trimmingCharacters(in: .whitespaces)
            if let number = Int(remainder) {
                return number
            }
        }
        let components = name.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")
        if let lastComponent = components.last,
           let number = Int(lastComponent),
           components.count > 1 {
            return number
        }
        return nil
    }

    private func removeNumberSuffix(from name: String) -> String {
        let components = name.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")
        if components.count > 1,
           let lastComponent = components.last,
           Int(lastComponent) != nil {
            return components.dropLast().joined(separator: " ")
        }
        return name
    }

    // MARK: - Latency Testing

    private func triggerAutoLatencyTestIfNeeded() {
        let currentSessionsHash = savedSessions.map { $0.id }.hashValue
        let shouldTest = shouldTriggerAutoTest(
            currentHash: currentSessionsHash,
            hasInitialized: hasInitialized,
            autoTestEnabled: autoTestEnabled
        )
        if shouldTest {
            performAutoLatencyTest()
            hasInitialized = true
            lastSessionsHash = currentSessionsHash
        }
    }

    private func testSessionsSequentially(sessions: [ScrcpySession], index: Int = 0) {
        guard index < sessions.count else { return }

        if testingLatencySessionId != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                testSessionsSequentially(sessions: sessions, index: index)
            }
            return
        }

        let session = sessions[index]
        if !session.sessionModel.useTailscale {
            testLatency(for: session)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            testSessionsSequentially(sessions: sessions, index: index + 1)
        }
    }

    private func testLatency(for session: ScrcpySession) {
        latencyResults[session.id] = nil
        latencyErrors[session.id] = nil
        testingLatencySessionId = session.id

        if session.sessionModel.useTailscale {
            guard TailscaleManager.shared.isConfigurationValid() else {
                latencyErrors[session.id] = NSLocalizedString("Tailscale not configured. Please set Auth Key in Settings.", comment: "Latency test error")
                testingLatencySessionId = nil
                return
            }

            Task {
                guard let connectionInfo = await SessionNetworking.shared.getConnectionInfo(for: session.sessionModel) else {
                    await MainActor.run {
                        let manager = TailscaleManager.shared
                        if !manager.isConfigurationValid() {
                            latencyErrors[session.id] = NSLocalizedString("Tailscale configuration invalid", comment: "Latency test error")
                        } else if let lastError = manager.getLastError() {
                            latencyErrors[session.id] = String(format: NSLocalizedString("Tailscale error: %@", comment: "Tailscale error"), lastError)
                        } else {
                            latencyErrors[session.id] = NSLocalizedString("Failed to setup Tailscale connection", comment: "Latency test error")
                        }
                        testingLatencySessionId = nil
                    }
                    return
                }
                await testLatencyWithConnectionInfo(for: session, connectionInfo: connectionInfo)
            }
        } else {
            performLatencyTest(for: session, host: session.sessionModel.hostReal, port: session.sessionModel.port)
        }
    }

    @MainActor
    private func testLatencyWithConnectionInfo(for session: ScrcpySession, connectionInfo: NetworkConnectionInfo) async {
        await withCheckedContinuation { continuation in
            performLatencyTest(for: session, host: connectionInfo.host, port: connectionInfo.port) {
                continuation.resume()
            }
        }
    }

    private func performLatencyTest(for session: ScrcpySession, host: String, port: String, completion: (() -> Void)? = nil) {
        switch session.sessionModel.deviceType {
        case .adb:
            let tester = ADBLatencyTester(session: session.sessionModel.toDict())
            tester.testAverageLatency(withCount: 1) { latency, error in
                DispatchQueue.main.async {
                    self.handleLatencyTestResult(for: session, latency: latency, error: error)
                    completion?()
                }
            }
        case .vnc:
            let tester = TCPLatencyTester(host: host, port: port)
            tester.testAverageLatency(withCount: 1) { latency, error in
                DispatchQueue.main.async {
                    self.handleLatencyTestResult(for: session, latency: latency, error: error)
                    completion?()
                }
            }
        }
    }

    private func handleLatencyTestResult(for session: ScrcpySession, latency: NSNumber?, error: Error?) {
        if let latency = latency?.doubleValue {
            latencyResults[session.id] = latency
        } else if let error = error {
            latencyErrors[session.id] = error.localizedDescription
        }
        testingLatencySessionId = nil
    }

    private func shouldTriggerAutoTest(
        currentHash: Int,
        hasInitialized: Bool,
        autoTestEnabled: Bool
    ) -> Bool {
        guard autoTestEnabled, !savedSessions.isEmpty, testingLatencySessionId == nil else {
            return false
        }
        return !hasInitialized || currentHash != lastSessionsHash
    }

    private func performAutoLatencyTest() {
        latencyResults = [:]
        latencyErrors = [:]
        testSessionsSequentially(sessions: savedSessions)
    }

    @MainActor
    private func performManualRefresh() async {
        isRefreshing = true
        discoveryService.triggerManualFullScan()
        latencyResults = [:]
        latencyErrors = [:]

        while testingLatencySessionId != nil {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        testSessionsSequentially(sessions: savedSessions)

        while testingLatencySessionId != nil {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        isRefreshing = false
    }

    func setAutoTestEnabled(_ enabled: Bool) {
        autoTestEnabled = enabled
    }

    func triggerLatencyTest() {
        guard autoTestEnabled && !savedSessions.isEmpty else { return }
        performAutoLatencyTest()
    }

    func clearLatencyResults() {
        latencyResults = [:]
        latencyErrors = [:]
        testingLatencySessionId = nil
    }
}

// MARK: - Identity Probe Feedback Banner Model

private struct IdentityFeedbackBanner: Equatable {
    let id = UUID()
    let isSuccess: Bool
    let message: String
}

// MARK: - Drag-to-Reorder Drop Delegate

private struct SessionReorderDropDelegate: DropDelegate {
    let targetSessionId: UUID
    let isEnabled: Bool
    @Binding var draggingSessionId: UUID?
    let onMove: (UUID, UUID) -> Void

    func dropEntered(info: DropInfo) {
        guard isEnabled,
              let sourceId = draggingSessionId,
              sourceId != targetSessionId else { return }
        onMove(sourceId, targetSessionId)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: isEnabled ? .move : .forbidden)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingSessionId = nil
        return isEnabled
    }
}

// MARK: - Modern Home Session Card

private struct SessionHomeCardView: View {
    let session: ScrcpySession
    let latencyMs: Double?
    let hasLatencyError: Bool
    let isTestingLatency: Bool
    let isProbingIdentity: Bool
    let identityFeedback: IdentityFeedbackBanner?
    let isManagingList: Bool
    let isSelected: Bool
    let canMoveEarlier: Bool
    let canMoveLater: Bool
    let availableCustomGroups: [String]

    let onToggleSelect: () -> Void
    let onMoveTop: () -> Void
    let onMoveEarlier: () -> Void
    let onMoveLater: () -> Void
    let onAssignGroup: (String?) -> Void
    let onCreateNewGroupForSession: () -> Void
    let onEnterManageMode: () -> Void
    let onConnect: () -> Void
    let onConnectVirtualDesktop: () -> Void
    let onOpenAppLauncher: () -> Void
    let onTapLatency: () -> Void
    let onEdit: () -> Void
    let onRefreshIdentity: () -> Void
    let onDismissFeedback: () -> Void
    let onCopyAddress: () -> Void
    let onDuplicate: () -> Void
    let onCopyURLScheme: () -> Void
    let onDelete: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var brand: DeviceBrandProfile {
        session.brandProfile
    }

    private var relativeLastConnectedText: String? {
        guard let date = session.sessionModel.lastConnectedAt else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Tappable upper/body info area opens the session directly without swallowing bottom control buttons
            VStack(alignment: .leading, spacing: 14) {
                // Top Row: Optional Multi-Select Checkbox + Brand Badge + Device Title & Identity Subtitle + Latency Pill
                HStack(alignment: .top, spacing: 12) {
                    if isManagingList {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundColor(isSelected ? .accentColor : .secondary.opacity(0.65))
                            .padding(.top, 12)
                    }

                    deviceBrandBadge

                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.title)
                            .font(.headline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if isProbingIdentity {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Identifying device...")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(.accentColor)
                            }
                        } else if let subtitle = session.identitySubtitle {
                            Text(subtitle)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } else {
                            Text(brand.localizedDisplayName)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }

                        if let originalName = session.originalDeviceNameIfDifferent {
                            HStack(spacing: 4) {
                                Image(systemName: "tag")
                                    .font(.system(size: 10))
                                Text(originalName)
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .foregroundColor(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    latencyStatusBadge
                }

                // Middle Metadata Tags: Manufacturer / Model / Protocol / Tailscale
                metadataPillsRow

                // Address & Last Connected Info Row
                HStack(spacing: 6) {
                    Image(systemName: session.sessionModel.useTailscale ? "network" : "dot.radiowaves.left.and.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)

                    Text(session.addressDisplay)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 6)

                    if let lastConnected = relativeLastConnectedText {
                        HStack(spacing: 3) {
                            Image(systemName: "clock")
                                .font(.system(size: 10))
                            Text(lastConnected)
                                .font(.caption2)
                        }
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color(UIColor.tertiarySystemFill).opacity(colorScheme == .dark ? 0.55 : 0.7))
                )
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if isManagingList {
                    onToggleSelect()
                } else {
                    onConnect()
                }
            }

            if let feedback = identityFeedback {
                HStack(spacing: 7) {
                    Image(systemName: feedback.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(feedback.isSuccess ? .green : .orange)
                    Text(feedback.message)
                        .font(.caption)
                        .foregroundColor(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(action: onDismissFeedback) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill((feedback.isSuccess ? Color.green : Color.orange).opacity(colorScheme == .dark ? 0.18 : 0.12))
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Bottom Action Bar: Reorder Bar when Managing List, or Standard Connect Bar
            if isManagingList {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Image(systemName: "line.3.horizontal")
                            .font(.caption.weight(.semibold))
                        Text("Drag to reorder")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundColor(.secondary)

                    Spacer()

                    HStack(spacing: 6) {
                        Button(action: onMoveTop) {
                            Image(systemName: "arrow.up.to.line")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(canMoveEarlier ? .primary : .secondary.opacity(0.35))
                                .frame(width: 32, height: 32)
                                .adaptiveGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canMoveEarlier)
                        .accessibilityLabel(Text("Move to Top"))

                        Button(action: onMoveEarlier) {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(canMoveEarlier ? .primary : .secondary.opacity(0.35))
                                .frame(width: 32, height: 32)
                                .adaptiveGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canMoveEarlier)
                        .accessibilityLabel(Text("Move Up"))

                        Button(action: onMoveLater) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(canMoveLater ? .primary : .secondary.opacity(0.35))
                                .frame(width: 32, height: 32)
                                .adaptiveGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canMoveLater)
                        .accessibilityLabel(Text("Move Down"))
                    }
                }
            } else {
            HStack(spacing: 10) {
                AdaptiveGlassContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        Button(action: onEdit) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.primary)
                                .frame(width: 34, height: 34)
                                .adaptiveGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Edit Session"))

                        Button(action: onRefreshIdentity) {
                            Group {
                                if isProbingIdentity {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "sparkles")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(.primary)
                                }
                            }
                            .frame(width: 34, height: 34)
                            .adaptiveGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .disabled(isProbingIdentity)
                        .accessibilityLabel(Text("Identify Device"))

                        if session.sessionModel.deviceType == .adb {
                            Button(action: onOpenAppLauncher) {
                                HStack(spacing: 4) {
                                    Image(systemName: "square.grid.2x2.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                    Text("Apps")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 10)
                                .frame(height: 34)
                                .adaptiveGlassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Apps & Multi-Window"))
                        }

                        Menu {
                            if session.sessionModel.deviceType == .adb {
                                Button(action: onOpenAppLauncher) {
                                    Label("Apps & Multi-Window", systemImage: "square.grid.2x2.fill")
                                }
                                Button(action: onConnectVirtualDesktop) {
                                    Label("Open in Virtual Desktop (DeX)", systemImage: "macwindow.on.rectangle")
                                }
                                Divider()
                            }
                            if canMoveEarlier {
                                Button(action: onMoveTop) {
                                    Label("Move to Top", systemImage: "arrow.up.to.line")
                                }
                            }
                            Menu {
                                ForEach(availableCustomGroups, id: \.self) { group in
                                    Button {
                                        onAssignGroup(group)
                                    } label: {
                                        HStack {
                                            Label(group, systemImage: "folder.fill")
                                            if session.sessionModel.normalizedGroupName == group {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                                if !availableCustomGroups.isEmpty {
                                    Divider()
                                }
                                Button(action: onCreateNewGroupForSession) {
                                    Label("New Group...", systemImage: "folder.badge.plus")
                                }
                                if session.sessionModel.normalizedGroupName != nil {
                                    Button(role: .destructive) {
                                        onAssignGroup(nil)
                                    } label: {
                                        Label("Remove from Group", systemImage: "folder.badge.minus")
                                    }
                                }
                            } label: {
                                Label("Move to Group", systemImage: "folder")
                            }
                            Button(action: onEnterManageMode) {
                                Label("Select / Reorder", systemImage: "checkmark.circle")
                            }
                            Divider()
                            Button(action: onRefreshIdentity) {
                                Label("Identify Device", systemImage: "sparkles")
                            }
                            .disabled(isProbingIdentity)
                            Button(action: onEdit) {
                                Label("Edit Session", systemImage: "pencil")
                            }
                            Button(action: onCopyAddress) {
                                Label("Copy Address", systemImage: "doc.on.clipboard")
                            }
                            Button(action: onDuplicate) {
                                Label("Duplicate Session", systemImage: "doc.on.doc.fill")
                            }
                            Button(action: onCopyURLScheme) {
                                Label("Copy URL Scheme", systemImage: "link")
                            }
                            Divider()
                            Button(role: .destructive, action: onDelete) {
                                Label("Delete Session", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.primary)
                                .frame(width: 34, height: 34)
                                .adaptiveGlassCapsule(interactive: true)
                        }
                        .accessibilityLabel(Text("More Actions"))
                    }
                }

                Spacer()

                Button(action: onConnect) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text("Connect")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                }
                .adaptiveProminentCapsuleButton(tint: brand.accentColor)
                .controlSize(.regular)
            }
            }
        }
        .padding(16)
        .elevatedCardSurface(
            cornerRadius: ScrcpyDesign.cardCornerRadius,
            accentColor: isSelected ? .accentColor : brand.accentColor
        )
        .overlay(
            RoundedRectangle(cornerRadius: ScrcpyDesign.cardCornerRadius, style: .continuous)
                .stroke(isManagingList && isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
        .contentShape(RoundedRectangle(cornerRadius: ScrcpyDesign.cardCornerRadius, style: .continuous))
        .adaptivePointerHover(.highlight)
        .contextMenu {
            Button(action: onConnect) {
                Label("Connect Session", systemImage: "play.fill")
            }
            if session.sessionModel.deviceType == .adb {
                Button(action: onOpenAppLauncher) {
                    Label("Apps & Multi-Window", systemImage: "square.grid.2x2.fill")
                }
                Button(action: onConnectVirtualDesktop) {
                    Label("Open in Virtual Desktop (DeX)", systemImage: "macwindow.on.rectangle")
                }
            }
            if canMoveEarlier {
                Button(action: onMoveTop) {
                    Label("Move to Top", systemImage: "arrow.up.to.line")
                }
            }
            Menu {
                ForEach(availableCustomGroups, id: \.self) { group in
                    Button {
                        onAssignGroup(group)
                    } label: {
                        HStack {
                            Label(group, systemImage: "folder.fill")
                            if session.sessionModel.normalizedGroupName == group {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                if !availableCustomGroups.isEmpty {
                    Divider()
                }
                Button(action: onCreateNewGroupForSession) {
                    Label("New Group...", systemImage: "folder.badge.plus")
                }
                if session.sessionModel.normalizedGroupName != nil {
                    Button(role: .destructive) {
                        onAssignGroup(nil)
                    } label: {
                        Label("Remove from Group", systemImage: "folder.badge.minus")
                    }
                }
            } label: {
                Label("Move to Group", systemImage: "folder")
            }
            Button(action: onEnterManageMode) {
                Label("Select / Reorder", systemImage: "checkmark.circle")
            }
            Divider()
            Button(action: onRefreshIdentity) {
                Label("Identify Device", systemImage: "sparkles")
            }
            Button(action: onEdit) {
                Label("Edit Session", systemImage: "pencil")
            }
            Button(action: onCopyAddress) {
                Label("Copy Address", systemImage: "doc.on.clipboard")
            }
            Button(action: onDuplicate) {
                Label("Duplicate Session", systemImage: "doc.on.doc.fill")
            }
            Button(action: onCopyURLScheme) {
                Label("Copy URL Scheme", systemImage: "link")
            }
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label("Delete Session", systemImage: "trash")
            }
        }
    }

    // MARK: - Subcomponents

    private var deviceBrandBadge: some View {
        ZStack(alignment: .bottomTrailing) {
            ManufacturerLogoBadgeView(
                brandProfile: brand,
                size: 48,
                cornerRadius: ScrcpyDesign.badgeCornerRadius
            )

            // Subtle protocol badge dot in bottom-right corner
            Circle()
                .fill(session.sessionModel.deviceType == .adb ? Color.green : Color.blue)
                .frame(width: 11, height: 11)
                .overlay(
                    Circle()
                        .stroke(Color(UIColor.secondarySystemGroupedBackground), lineWidth: 2)
                )
                .offset(x: 2, y: 2)
        }
    }

    @ViewBuilder
    private var metadataPillsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // Protocol tag
                MetadataCapsuleTag(
                    session.protocolDisplayName,
                    systemImage: session.sessionModel.deviceType == .adb ? "cable.connector.horizontal" : "display",
                    tint: session.sessionModel.deviceType == .adb ? .green : .blue
                )

                // Custom group badge if assigned
                if let group = session.sessionModel.normalizedGroupName {
                    MetadataCapsuleTag(
                        group,
                        systemImage: "folder.fill",
                        tint: .accentColor
                    )
                }

                // Recognized manufacturer tag (clean text capsule, avoiding redundant/incongruous building icon)
                if let mfr = session.deviceIdentity?.localizedManufacturerName {
                    MetadataCapsuleTag(
                        mfr,
                        systemImage: nil,
                        tint: brand.badgeTintColor
                    )
                }

                // Recognized model / market name tag
                if let modelText = session.deviceIdentity?.resolvedModelDisplay {
                    MetadataCapsuleTag(
                        modelText,
                        systemImage: "cpu",
                        tint: .secondary
                    )
                }

                // Android OS version tag when available
                if let osVer = session.deviceIdentity?.osVersion {
                    MetadataCapsuleTag(
                        "Android \(osVer)",
                        systemImage: nil,
                        tint: .secondary
                    )
                }

                // Live LAN presence indicator (matched by canonical device identity across IP/port changes)
                if session.sessionModel.deviceType == .adb,
                   !session.sessionModel.useTailscale,
                   ADBDiscoveryService.shared.activeDiscoveredEndpoint(for: session.sessionModel) != nil {
                    MetadataCapsuleTag(
                        NSLocalizedString("LAN Online", comment: "Saved device card online badge"),
                        systemImage: "dot.radiowaves.left.and.right",
                        tint: .green
                    )
                }

                // Multi-endpoint unified indicator when one device has been seen at multiple IPs/ports
                if session.sessionModel.normalizedKnownEndpoints.count > 1 {
                    MetadataCapsuleTag(
                        "\(session.sessionModel.normalizedKnownEndpoints.count) IPs",
                        systemImage: "link",
                        tint: .indigo
                    )
                }

                // Wireless debugging auto-discovered tag
                if session.sessionModel.isWirelessDebuggingAutoSession {
                    MetadataCapsuleTag(
                        NSLocalizedString("Wireless ADB", comment: "Discovery source badge: mDNS TLS wireless debugging"),
                        systemImage: "wifi",
                        tint: .teal
                    )
                }

                // Virtual Desktop (DeX) tag
                if session.sessionModel.deviceType == .adb && session.sessionModel.adbOptions.startNewDisplay {
                    MetadataCapsuleTag(
                        NSLocalizedString("Virtual Desktop", comment: "Session card badge: Virtual Desktop DeX mode"),
                        systemImage: "macwindow.on.rectangle",
                        tint: .purple
                    )
                }

                // Tailscale tag
                if session.sessionModel.useTailscale {
                    MetadataCapsuleTag(
                        "Tailscale",
                        systemImage: "network",
                        tint: .indigo
                    )
                }
            }
        }
    }

    private var latencyStatusBadge: some View {
        Button(action: onTapLatency) {
            HStack(spacing: 4) {
                if isTestingLatency {
                    DotLoadingView(color: .secondary)
                        .frame(width: 22, height: 12)
                } else if let latency = latencyMs {
                    Circle()
                        .fill(latencyColor(for: latency))
                        .frame(width: 6, height: 6)
                    Text("\(Int(latency))ms")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundColor(latencyColor(for: latency))
                } else if hasLatencyError {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.orange)
                    Text("Offline")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.orange)
                } else if session.sessionModel.useTailscale {
                    Image(systemName: "network")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.indigo)
                    Text("Tailscale")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.indigo)
                } else {
                    Image(systemName: "wifi")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .adaptiveGlassCapsule(interactive: true)
        }
        .buttonStyle(.plain)
    }

    private func latencyColor(for latency: Double) -> Color {
        switch latency {
        case ..<60: return .green
        case 60..<150: return .orange
        default: return .red
        }
    }
}

// MARK: - Dot Loading Animation View

struct DotLoadingView: View {
    var color: Color = .white
    @State private var animationStep = 0

    let timer = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(color)
                    .frame(width: 4, height: 4)
                    .opacity(self.animationStep == index ? 1 : 0.25)
            }
        }
        .onReceive(timer) { _ in
            self.animationStep = (self.animationStep + 1) % 3
        }
    }
}

struct SessionsView_Previews: PreviewProvider {
    static var previewModels: [ScrcpySession] {
        let onePlus = ScrcpySessionModel(host: "192.168.1.50", port: "5555", sessionName: "")
        onePlus.deviceIdentity = DeviceIdentity(
            manufacturer: "OnePlus",
            model: "PJZ110",
            marketName: "OnePlus 13",
            deviceName: "Ethan's OnePlus 13",
            osVersion: "15"
        )
        onePlus.lastConnectedAt = Date().addingTimeInterval(-320)

        let mac = ScrcpySessionModel(host: "vnc://macbook-pro.local", port: "5900", sessionName: "Studio Desk")
        mac.deviceIdentity = DeviceIdentity(
            manufacturer: "Apple",
            deviceName: "MacBook Pro"
        )

        return [ScrcpySession(sessionModel: onePlus), ScrcpySession(sessionModel: mac)]
    }

    @State static private var previewSessions = previewModels

    static var previews: some View {
        NavigationView {
            SessionsView(
                savedSessions: $previewSessions,
                onDuplicateSession: { _ in },
                onCreateSession: { }
            )
            .navigationTitle("Scrcpy Sessions")
        }
    }
}
