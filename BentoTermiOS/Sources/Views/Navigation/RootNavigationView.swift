import SwiftUI
import Combine
import BentoSessionKit
import BentoTmuxKit
import BentoFoundationKit
import BentoUISharedKit

// MARK: - Root Navigation (Unified iPad Sidebar & iPhone Home)

struct RootNavigationView: View {
    @EnvironmentObject private var hostStore: HostStore
    @EnvironmentObject private var sessionManager: SessionManager
    @ObservedObject private var recentLaunches = RecentLaunchStore.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @StateObject private var adapter = IOSSidebarAdapter()
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar

    @State private var showAddHost = false
    @State private var showSettings = false
    @State private var editingHost: Host?
    @State private var pendingDeleteHost: Host?
    @State private var pendingKillSession: (key: SessionKey, name: String)?
    @State private var pendingRenameSession: (key: SessionKey, name: String)?
    @State private var renameDraft = ""
    @State private var hostSheetRequest: HostSheetRequest?

    struct HostSheetRequest: Identifiable {
        let id = UUID()
        var host: Host
    }

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }

    private var activeEntry: SessionManager.SessionEntry? {
        guard let selected = sessionManager.selectedSessionKey else { return nil }
        return sessionManager.activeSessions.first { $0.key == selected }
    }

    var body: some View {
        withAlerts(withSheets(splitView))
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility,
                            preferredCompactColumn: $preferredCompactColumn) {
            sidebarColumn
                .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
        } detail: {
            detailColumn
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear {
            syncAdapterContext()
            wireAdapter()
            adapter.attach(hostStore: hostStore, sessionManager: sessionManager, recentLaunches: recentLaunches)
            if sessionManager.selectedSessionKey != nil {
                preferredCompactColumn = .detail
            }
        }
        .onChange(of: horizontalSizeClass) { _, _ in
            syncAdapterContext()
        }
        .onChange(of: sessionManager.selectedSessionKey) { _, newKey in
            adapter.syncSelection(selectedKey: newKey, isRegularWidth: isRegularWidth)
            if newKey != nil {
                preferredCompactColumn = .detail
            } else if !isRegularWidth {
                preferredCompactColumn = .sidebar
            }
        }
        .onChange(of: preferredCompactColumn) { _, newColumn in
            if !isRegularWidth && newColumn == .sidebar && sessionManager.selectedSessionKey != nil {
                sessionManager.selectedSessionKey = nil
                adapter.model.selection = nil
            }
        }
        .onChange(of: sessionManager.openRequest) { _, request in
            guard let request else { return }
            sessionManager.openRequest = nil
            guard let host = hostStore.hosts.first(where: { $0.id == request.hostID }) else { return }
            hostSheetRequest = HostSheetRequest(host: host)
        }
    }

    private func withSheets<V: View>(_ content: V) -> some View {
        content
            .sheet(isPresented: $showAddHost) {
                NavigationStack {
                    HostEditView(mode: .add) { host in
                        hostStore.add(host)
                    }
                }
            }
            .sheet(item: $editingHost) { host in
                NavigationStack {
                    HostEditView(mode: .edit(host)) { updated in
                        hostStore.update(updated)
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            .sheet(item: $hostSheetRequest) { request in
                NavigationStack {
                    HostSessionsView(
                        host: request.host,
                        onSessionReady: { key in
                            sessionManager.selectedSessionKey = key
                        }
                    )
                }
                .environmentObject(hostStore)
                .environmentObject(sessionManager)
            }
    }

    private func withAlerts<V: View>(_ content: V) -> some View {
        content
            .alert("Delete SSH Host?", isPresented: Binding(
                get: { pendingDeleteHost != nil },
                set: { if !$0 { pendingDeleteHost = nil } }
            )) {
                Button("Delete Host", role: .destructive) {
                    if let host = pendingDeleteHost {
                        hostStore.delete(host)
                    }
                    pendingDeleteHost = nil
                }
                Button("Cancel", role: .cancel) { pendingDeleteHost = nil }
            } message: {
                Text("Delete '\(pendingDeleteHost?.displayName ?? "")' and its saved credentials?")
            }
            .alert(SessionPromptCopy.killSession(pendingKillSession?.name).title, isPresented: Binding(
                get: { pendingKillSession != nil },
                set: { if !$0 { pendingKillSession = nil } }
            )) {
                Button(SessionPromptCopy.killSession(pendingKillSession?.name).confirm, role: .destructive) {
                    if let pending = pendingKillSession,
                       let entry = sessionManager.activeSessions.first(where: { $0.key == pending.key }) {
                        Task {
                            await entry.viewModel.killSession()
                            sessionManager.disconnect(key: pending.key)
                        }
                    }
                    pendingKillSession = nil
                }
                Button("Cancel", role: .cancel) { pendingKillSession = nil }
            } message: {
                Text(SessionPromptCopy.killSession(pendingKillSession?.name).message ?? "")
            }
            .alert(SessionPromptCopy.renameSession.title, isPresented: Binding(
                get: { pendingRenameSession != nil },
                set: { if !$0 { pendingRenameSession = nil } }
            )) {
                TextField("Session name", text: $renameDraft)
                Button(SessionPromptCopy.renameSession.confirm) {
                    let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let pending = pendingRenameSession, !trimmed.isEmpty,
                       let entry = sessionManager.activeSessions.first(where: { $0.key == pending.key }) {
                        entry.viewModel.renameSession(to: trimmed)
                    }
                    pendingRenameSession = nil
                }
                Button("Cancel", role: .cancel) { pendingRenameSession = nil }
            }
            .alert("Connection Failed", isPresented: Binding(
                get: { sessionManager.connectFailure != nil },
                set: { if !$0 { sessionManager.connectFailure = nil } }
            )) {
                Button("Retry") {
                    if let failure = sessionManager.connectFailure {
                        sessionManager.connectFailure = nil
                        if let host = hostStore.hosts.first(where: { $0.id == failure.key.hostID }) {
                            sessionManager.openOrStart(session: failure.key, host: host)
                        }
                    }
                }
                Button("Dismiss", role: .cancel) {
                    sessionManager.connectFailure = nil
                }
            } message: {
                Text(sessionManager.connectFailure?.message ?? "")
            }
    }

    @ViewBuilder
    private var sidebarColumn: some View {
        Group {
            if hostStore.hosts.isEmpty {
                WelcomeFlowView(onAddSSH: { showAddHost = true })
            } else {
                SessionSidebar(model: adapter.model, viewModel: activeEntry?.viewModel)
            }
        }
        .background(Color.bentoShell.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("")
        .toolbar {
            ToolbarItem(placement: .principal) {
                BentoWordmark()
            }
            ToolbarItem(placement: .topBarLeading) {
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape")
                        .foregroundStyle(Color.bentoInkDim)
                }
                .accessibilityLabel("Settings")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showAddHost = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.bentoEmerald)
                }
                .accessibilityLabel("Add SSH host")
                .accessibilityIdentifier("plus")
            }
        }
        .overlay(alignment: .bottom) {
            if let notice = sessionManager.evictionNotice {
                BentoToast(text: notice)
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(3))
                        sessionManager.evictionNotice = nil
                    }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: sessionManager.evictionNotice)
        .overlay {
            if sessionManager.isStartingSession {
                ZStack {
                    Color.black.opacity(0.45).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large).tint(Color.bentoEmerald)
                        Text("Starting session…")
                            .font(.callout)
                            .foregroundStyle(Color.bentoInkDim)
                    }
                    .padding(24)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.bentoSurface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.bentoBorder, lineWidth: 1)
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let key = sessionManager.selectedSessionKey,
           let entry = sessionManager.activeSessions.first(where: { $0.key == key }) {
            let goBack: () -> Void = {
                sessionManager.selectedSessionKey = nil
                preferredCompactColumn = .sidebar
                adapter.model.selection = nil
            }
            if entry.viewModel.isPlainSession {
                PlainShellView(viewModel: entry.viewModel, sessionKey: key, onBack: goBack)
                    .id(key)
            } else {
                TerminalWrapperView(viewModel: entry.viewModel, onBack: goBack)
                    .id(key)
            }
        } else {
            ContentUnavailableView {
                Label("No Session Selected", systemImage: "terminal")
            } description: {
                Text("Select a session or SSH host from the sidebar to connect.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.bentoShell.ignoresSafeArea())
        }
    }

    private func syncAdapterContext() {
        adapter.isRegularWidth = isRegularWidth
        adapter.model.allowsEmptySelection = !isRegularWidth
    }

    private func wireAdapter() {
        adapter.onPresentHostSheet = { host in
            hostSheetRequest = HostSheetRequest(host: host)
        }
        adapter.onAddHost = {
            showAddHost = true
        }
        adapter.onEditHost = { host in
            editingHost = host
        }
        adapter.onDeleteHost = { host in
            pendingDeleteHost = host
        }
        adapter.onRequestKillSession = { key, name in
            pendingKillSession = (key, name)
        }
        adapter.onRequestRenameSession = { key, name in
            renameDraft = name
            pendingRenameSession = (key, name)
        }
        adapter.onShowDetail = {
            preferredCompactColumn = .detail
        }
        adapter.onClearSelection = {
            sessionManager.selectedSessionKey = nil
            preferredCompactColumn = .sidebar
        }
    }
}

// MARK: - iOS / iPadOS Sidebar Adapter

@MainActor
final class IOSSidebarAdapter: ObservableObject {
    let model = SessionSidebarModel()

    var isRegularWidth = false
    var onPresentHostSheet: ((Host) -> Void)?
    var onAddHost: (() -> Void)?
    var onEditHost: ((Host) -> Void)?
    var onDeleteHost: ((Host) -> Void)?
    var onRequestKillSession: ((SessionKey, String) -> Void)?
    var onRequestRenameSession: ((SessionKey, String) -> Void)?
    var onShowDetail: (() -> Void)?
    var onClearSelection: (() -> Void)?

    private weak var hostStore: HostStore?
    private weak var sessionManager: SessionManager?
    private weak var recentLaunches: RecentLaunchStore?

    private var topSubs = Set<AnyCancellable>()
    private var vmSubs = Set<AnyCancellable>()
    private static let hostSectionPrefix = "host:"

    init() {
        wireModel()
    }

    func attach(hostStore: HostStore, sessionManager: SessionManager, recentLaunches: RecentLaunchStore) {
        guard self.hostStore !== hostStore || self.sessionManager !== sessionManager else {
            rebuild()
            return
        }
        self.hostStore = hostStore
        self.sessionManager = sessionManager
        self.recentLaunches = recentLaunches

        topSubs.removeAll()
        hostStore.$hosts
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuild() }
            .store(in: &topSubs)

        sessionManager.$activeSessions
            .receive(on: RunLoop.main)
            .sink { [weak self] sessions in
                self?.observeViewModels(sessions.map(\.viewModel))
                self?.rebuild()
            }
            .store(in: &topSubs)

        sessionManager.$selectedSessionKey
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuild() }
            .store(in: &topSubs)

        recentLaunches.$launches
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuild() }
            .store(in: &topSubs)

        observeViewModels(sessionManager.activeSessions.map(\.viewModel))
        rebuild()
    }

    private func observeViewModels(_ viewModels: [TerminalViewModel]) {
        vmSubs.removeAll()
        guard !viewModels.isEmpty else { return }
        Publishers.MergeMany(viewModels.map(\.objectWillChange))
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.rebuild()
            }
            .store(in: &vmSubs)
    }

    func syncSelection(selectedKey: SessionKey?, isRegularWidth: Bool) {
        self.isRegularWidth = isRegularWidth
        rebuildSelection()
    }

    private func wireModel() {
        model.onSelectSession = { [weak self] row in
            self?.handleSelectSession(row)
        }
        model.onSelectPane = { [weak self] row in
            self?.handleSelectPane(row)
        }
        model.onNewSessionInSection = { [weak self] section in
            guard let self, let host = self.host(for: section) else { return }
            self.onPresentHostSheet?(host)
        }
        model.onNewPlainShellInSection = { [weak self] section in
            guard let self, let host = self.host(for: section) else { return }
            self.onPresentHostSheet?(host)
        }
        model.onEditHost = { [weak self] section in
            guard let self, let host = self.host(for: section) else { return }
            self.onEditHost?(host)
        }
        model.onDeleteHost = { [weak self] section in
            guard let self, let host = self.host(for: section) else { return }
            self.onDeleteHost?(host)
        }
        model.onAddHost = { [weak self] in
            self?.onAddHost?()
        }
        model.onDetachSession = { [weak self] row in
            guard let self, let key = Self.decodeKey(row.key) else { return }
            self.sessionManager?.disconnect(key: key)
        }
        model.onCloseTerminal = { [weak self] row in
            guard let self, let key = Self.decodeKey(row.key) else { return }
            self.sessionManager?.disconnect(key: key)
        }
        model.onKillSession = { [weak self] row in
            guard let key = Self.decodeKey(row.key) else { return }
            self?.onRequestKillSession?(key, row.name)
        }
        model.onRenameSession = { [weak self] row in
            guard let key = Self.decodeKey(row.key) else { return }
            self?.onRequestRenameSession?(key, row.name)
        }
        model.onReleaseSize = { [weak self] in
            guard let self,
                  let selected = self.sessionManager?.selectedSessionKey,
                  let entry = self.sessionManager?.activeSessions.first(where: { $0.key == selected }) else { return }
            entry.viewModel.releaseSessionSize()
        }
        model.onClearSelection = { [weak self] in
            self?.onClearSelection?()
        }
    }

    private func rebuild() {
        guard let hostStore, let sessionManager else { return }
        let selectedKey = sessionManager.selectedSessionKey
        let launches = recentLaunches?.launches ?? []

        var sections: [SidebarSection] = []
        for host in hostStore.hosts {
            let liveEntries = sessionManager.activeSessions.filter { $0.key.hostID == host.id }
            var rows: [SidebarSessionRow] = []
            var coveredNames = Set<String>()

            for entry in liveEntries {
                let row = makeLiveRow(entry: entry, isCurrent: entry.key == selectedKey)
                rows.append(row)
                if !entry.key.tmuxSessionName.isEmpty {
                    coveredNames.insert(entry.key.tmuxSessionName)
                }
                if let activeName = entry.viewModel.activeTmuxSessionName, !activeName.isEmpty {
                    coveredNames.insert(activeName)
                }
            }

            // Include inactive tmux sessions discovered via any attached VM on this host.
            let knownRemote = liveEntries.flatMap(\.viewModel.availableTmuxSessions)
            for name in knownRemote where !name.isEmpty && !coveredNames.contains(name) {
                coveredNames.insert(name)
                let key = SessionKey(hostID: host.id, tmuxSessionName: name)
                rows.append(SidebarSessionRow(
                    key: Self.encodeKey(key),
                    name: name,
                    subtitle: "\(host.displayName) · tap to attach",
                    waiting: 0,
                    panes: [],
                    isCurrent: false,
                    isLocal: false,
                    isOpenElsewhere: false,
                    isOpenHere: false,
                    isCached: false
                ))
            }

            // Append cached disconnected sessions remembered in RecentLaunchStore.
            for launch in launches where launch.hostID == host.id && !coveredNames.contains(launch.sessionName) {
                coveredNames.insert(launch.sessionName)
                let key = SessionKey(hostID: host.id, tmuxSessionName: launch.sessionName)
                rows.append(SidebarSessionRow(
                    key: Self.encodeKey(key),
                    name: launch.sessionName,
                    subtitle: "Cached · tap to connect",
                    waiting: 0,
                    panes: [],
                    isCurrent: false,
                    isLocal: false,
                    isOpenElsewhere: false,
                    isOpenHere: false,
                    isCached: true
                ))
            }

            sections.append(SidebarSection(
                id: "\(Self.hostSectionPrefix)\(host.id.uuidString)",
                title: host.displayName,
                subtitle: "\(host.username)@\(host.hostname)",
                sessions: rows,
                canAddSession: true,
                canEditHost: true,
                canDeleteHost: true,
                emptyMessage: "Connect…"
            ))
        }

        if model.sections != sections {
            model.sections = sections
        }

        let currentEntry = selectedKey.flatMap { key in
            sessionManager.activeSessions.first(where: { $0.key == key })
        }
        let canRelease = currentEntry?.viewModel.sizingMode.offersRelease ?? false
        if model.canReleaseSize != canRelease {
            model.canReleaseSize = canRelease
        }
        rebuildSelection()
    }

    private func rebuildSelection() {
        guard let sessionManager, let selectedKey = sessionManager.selectedSessionKey,
              let entry = sessionManager.activeSessions.first(where: { $0.key == selectedKey }) else {
            if model.selection != nil { model.selection = nil }
            return
        }
        let keyString = Self.encodeKey(selectedKey)
        let vm = entry.viewModel
        let target: SidebarItemID
        if vm.isPlainSession {
            target = .session(keyString)
        } else if isRegularWidth, vm.sessionMode == .list, let active = vm.activePaneID {
            target = .pane(session: keyString, pane: "\(active)")
        } else if !isRegularWidth, let active = vm.activePaneID, !vm.sessionPanes.isEmpty {
            target = .pane(session: keyString, pane: "\(active)")
        } else {
            target = .session(keyString)
        }
        if model.selection != target {
            model.selection = target
        }
    }

    private func makeLiveRow(entry: SessionManager.SessionEntry, isCurrent: Bool) -> SidebarSessionRow {
        let vm = entry.viewModel
        let keyString = Self.encodeKey(entry.key)
        if vm.isPlainSession {
            return SidebarSessionRow(
                key: keyString,
                name: "Shell",
                subtitle: entry.host.displayName,
                waiting: 0,
                panes: [],
                isCurrent: isCurrent,
                isLocal: false,
                isOpenElsewhere: false,
                isPlain: true,
                isOpenHere: true
            )
        }

        let byWindow = vm.panesByWindow
        let remoteHost = entry.host.hostname
        let panes = vm.sessionPanes.map { pane -> SidebarPaneRow in
            let window = pane.windowID.flatMap { w in vm.windows.first { $0.id == w } }
            let sole = pane.windowID.flatMap { byWindow[$0]?.count == 1 ? $0 : nil }
            let path = vm.paneWorkingDirectories[pane.id]
            return SidebarPaneRow(
                sessionKey: keyString,
                paneID: "\(pane.id)",
                windowIndex: window?.index,
                soleWindow: sole,
                name: SidebarText.paneName(
                    title: pane.title,
                    command: pane.currentCommand,
                    path: path,
                    windowName: sole != nil ? window?.name : nil,
                    home: "",
                    remoteHost: remoteHost
                ),
                detail: SidebarText.paneDetail(
                    command: pane.currentCommand,
                    path: path,
                    home: "",
                    remoteHost: remoteHost
                ),
                status: vm.paneDisplayStatus(pane.id)
            )
        }

        let name = vm.activeTmuxSessionName ?? (entry.key.tmuxSessionName.isEmpty ? "Session" : entry.key.tmuxSessionName)
        return SidebarSessionRow(
            key: keyString,
            name: name,
            subtitle: SidebarText.paneCount(panes.count),
            waiting: vm.panesAwaiting,
            panes: panes,
            isCurrent: isCurrent,
            isLocal: false,
            isOpenElsewhere: false,
            isPlain: false,
            isOpenHere: true,
            isCached: false
        )
    }

    private func handleSelectSession(_ row: SidebarSessionRow) {
        guard let sessionManager, let hostStore, let key = Self.decodeKey(row.key),
              let host = hostStore.hosts.first(where: { $0.id == key.hostID }) else { return }

        if let entry = sessionManager.activeSessions.first(where: { $0.key == key }) {
            sessionManager.selectedSessionKey = key
            sessionManager.touch(key: key)
            onShowDetail?()
            // Regular width (iPad): tapping a Session row shows tiled split.
            // Compact width (iPhone): client stays single-pane, never mutating tmux.
            if isRegularWidth, !entry.viewModel.isPlainSession {
                Task { _ = await entry.viewModel.requestMode(.tiled) }
            }
        } else {
            hostStore.markConnected(host)
            sessionManager.openOrStart(session: key, host: host)
        }
    }

    private func handleSelectPane(_ row: SidebarPaneRow) {
        guard let sessionManager, let hostStore, let key = Self.decodeKey(row.sessionKey),
              let host = hostStore.hosts.first(where: { $0.id == key.hostID }) else { return }

        guard let entry = sessionManager.activeSessions.first(where: { $0.key == key }) else {
            hostStore.markConnected(host)
            sessionManager.openOrStart(session: key, host: host)
            return
        }

        sessionManager.selectedSessionKey = key
        sessionManager.touch(key: key)
        onShowDetail?()

        let vm = entry.viewModel
        if isRegularWidth {
            Task { [weak self] in
                guard let self else { return }
                if !vm.isMixedStructure, vm.sessionMode != .list {
                    guard await vm.requestMode(.list) else { return }
                }
                self.focusPaneLocally(row.paneID, in: vm)
            }
        } else {
            focusPaneLocally(row.paneID, in: vm)
        }
    }

    private func focusPaneLocally(_ rawPaneID: String, in vm: TerminalViewModel) {
        guard let target = vm.sessionPanes.first(where: { "\($0.id)" == rawPaneID }) else { return }
        if let window = target.windowID, window != vm.activeWindowID {
            vm.selectWindow(window)
        }
        if vm.activePaneID != target.id {
            vm.selectPane(target.id)
        }
    }

    private func host(for section: SidebarSection) -> Host? {
        guard section.id.hasPrefix(Self.hostSectionPrefix),
              let uuid = UUID(uuidString: String(section.id.dropFirst(Self.hostSectionPrefix.count))) else {
            return nil
        }
        return hostStore?.hosts.first { $0.id == uuid }
    }

    static func encodeKey(_ key: SessionKey) -> String {
        "\(key.hostID.uuidString)::\(key.tmuxSessionName)"
    }

    static func decodeKey(_ raw: String) -> SessionKey? {
        guard let range = raw.range(of: "::"),
              let uuid = UUID(uuidString: String(raw[..<range.lowerBound])) else {
            return nil
        }
        return SessionKey(hostID: uuid, tmuxSessionName: String(raw[range.upperBound...]))
    }
}

// MARK: - Wordmark & Toast

struct BentoWordmark: View {
    var body: some View {
        HStack(spacing: 8) {
            BentoMark(size: 22)
            Text("BentoTerm")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.bentoInk)
        }
    }
}

struct BentoToast: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color.bentoSalmon)
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(Color.bentoInk)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Capsule().fill(Color.bentoSurface))
        .overlay(Capsule().strokeBorder(Color.bentoBorder, lineWidth: 1))
    }
}
