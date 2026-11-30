import SwiftUI
import BentoTmuxKit
import BentoFoundationKit
import BentoSessionKit
import BentoUISharedKit
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit

// MARK: - Mac SSH config & remote session caches

@MainActor
private enum MacSSHConfigCache {
    private static var lastLoaded: Date = .distantPast
    private static var cached: [SSHConfigEntry] = []

    static func entries() -> [SSHConfigEntry] {
        let now = Date()
        if now.timeIntervalSince(lastLoaded) > 2 {
            cached = SSHConfigHosts.entries()
            lastLoaded = now
        }
        return cached
    }

    static func invalidate() {
        lastLoaded = .distantPast
    }
}

@MainActor
private enum MacRemoteSessionCache {
    private static let storageKey = "mac_remote_sessions_cache"

    static func sessions(for host: String) -> [String] {
        loadAll()[host] ?? []
    }

    static func record(host: String, sessions: [String]) {
        var all = loadAll()
        let cleaned = Array(Set(sessions.filter { !$0.isEmpty })).sorted()
        guard all[host] != cleaned else { return }
        if cleaned.isEmpty {
            all.removeValue(forKey: host)
        } else {
            all[host] = cleaned
        }
        UserDefaults.standard.set(all, forKey: storageKey)
    }

    static func rename(host oldHost: String, to newHost: String) {
        guard oldHost != newHost else { return }
        var all = loadAll()
        if let moved = all.removeValue(forKey: oldHost) {
            all[newHost] = moved
            UserDefaults.standard.set(all, forKey: storageKey)
        }
    }

    static func remove(host: String) {
        var all = loadAll()
        if all.removeValue(forKey: host) != nil {
            UserDefaults.standard.set(all, forKey: storageKey)
        }
    }

    private static func loadAll() -> [String: [String]] {
        UserDefaults.standard.dictionary(forKey: storageKey) as? [String: [String]] ?? [:]
    }
}

// MARK: - TerminalWindowManager: the session sidebar

/// The sidebar is the window's navigator: every tmux session on this Mac (and
/// on the ssh hosts configured in `~/.ssh/config` or open in Bento), each
/// opening to its windows/panes.
extension TerminalWindowManager {
    /// The last choice, for every window: shown unless the user put it away.
    nonisolated static let sidebarShownKey = "mac_sidebar_shown"
    private static let sshSectionPrefix = "ssh:"

    static var sidebarPreferred: Bool {
        UserDefaults.standard.object(forKey: sidebarShownKey) as? Bool ?? true
    }

    /// Fill the sidebar from local `tmux`, configured `~/.ssh/config` hosts
    /// (with cached last-seen remote sessions when disconnected), and open tabs.
    func rebuildSidebar() {
        let currentKey = tab.isPlain ? "" : tab.sessionKey
        var sections: [SidebarSection] = []

        // This Mac: the poll's sessions plus any open here the poll hasn't caught yet.
        var localIDs = localServerSessions.map(\.id)
        for id in BentoTerminalWindow.openSessionIDs where id.isLocal && !localIDs.contains(id) {
            localIDs.append(id)
        }
        sections.append(section(
            id: "local",
            title: "This Mac",
            subtitle: nil,
            ids: localIDs,
            cachedNames: [],
            server: .local,
            currentKey: currentKey,
            canAddSession: true,
            canEditHost: false,
            canDeleteHost: false
        ))

        // SSH hosts: merge ~/.ssh/config entries + any open remote servers not in config.
        let configEntries = MacSSHConfigCache.entries()
        var entryByAlias: [String: SSHConfigEntry] = [:]
        var allAliases: [String] = []
        for entry in configEntries {
            if entryByAlias[entry.alias] == nil {
                entryByAlias[entry.alias] = entry
                allAliases.append(entry.alias)
            }
        }
        for id in BentoTerminalWindow.openSessionIDs where !id.isLocal {
            if let alias = id.server.sshHost, !allAliases.contains(alias) {
                allAliases.append(alias)
            }
        }
        allAliases.sort { $0.localizedStandardCompare($1) == .orderedAscending }

        for alias in allAliases {
            let server = TmuxServer.ssh(host: alias)
            let entry = entryByAlias[alias]

            var liveNames: [String] = []
            for id in BentoTerminalWindow.openSessionIDs where id.server == server {
                if !liveNames.contains(id.name) { liveNames.append(id.name) }
                if let open = BentoTerminalWindow.tab(for: id.key) {
                    for n in open.viewModel.availableTmuxSessions where !liveNames.contains(n) {
                        liveNames.append(n)
                    }
                }
            }
            if !liveNames.isEmpty {
                MacRemoteSessionCache.record(host: alias, sessions: liveNames)
            } else if let polled = try? RemoteTmuxSessions.cached(alias)?.get(), !polled.isEmpty {
                MacRemoteSessionCache.record(host: alias, sessions: polled.map(\.name))
            }

            let liveIDs = liveNames.map { TmuxSessionID(server: server, name: $0) }
            let cachedOnlyNames: [String]
            if liveIDs.isEmpty {
                if let polled = try? RemoteTmuxSessions.cached(alias)?.get(), !polled.isEmpty {
                    cachedOnlyNames = polled.map(\.name)
                } else {
                    cachedOnlyNames = MacRemoteSessionCache.sessions(for: alias)
                }
            } else {
                cachedOnlyNames = []
            }

            let subtitle: String?
            if let entry, !entry.hostName.isEmpty {
                subtitle = entry.user.isEmpty ? entry.hostName : "\(entry.user)@\(entry.hostName)"
            } else {
                subtitle = nil
            }

            sections.append(section(
                id: "\(Self.sshSectionPrefix)\(alias)",
                title: alias,
                subtitle: subtitle,
                ids: liveIDs,
                cachedNames: cachedOnlyNames,
                server: server,
                currentKey: currentKey,
                canAddSession: true,
                canEditHost: entry != nil,
                canDeleteHost: entry != nil
            ))
        }

        // The plain terminals open in this window.
        let terminals = tabs.filter(\.isPlain).sorted { $0.windowTitle.localizedStandardCompare($1.windowTitle) == .orderedAscending }
        if !terminals.isEmpty {
            sections.append(SidebarSection(id: "terminals", title: "Terminals", sessions: terminals.map {
                SidebarSessionRow(key: $0.plainRowKey, name: $0.windowTitle, subtitle: "A shell without tmux",
                                  waiting: 0, panes: [], isCurrent: $0 === tab, isLocal: true,
                                  isOpenElsewhere: false, isPlain: true)
            }))
        }

        if sidebarModel.sections != sections { sidebarModel.sections = sections }
        let canRelease = tab.viewModel.sizingMode.offersRelease
        if sidebarModel.canReleaseSize != canRelease { sidebarModel.canReleaseSize = canRelease }
        // While split the session row is what's on screen; with one pane shown
        // alone, that pane's row.
        let vm = tab.viewModel
        let selected: SidebarItemID = tab.isPlain ? .session(tab.plainRowKey) : vm.sessionMode == .list
            ? vm.activePaneID.map { .pane(session: currentKey, pane: "\($0)") } ?? .session(currentKey)
            : .session(currentKey)
        if sidebarModel.selection != selected { sidebarModel.selection = selected }
    }

    private func section(
        id: String,
        title: String,
        subtitle: String?,
        ids: [TmuxSessionID],
        cachedNames: [String],
        server: TmuxServer,
        currentKey: String,
        canAddSession: Bool,
        canEditHost: Bool,
        canDeleteHost: Bool
    ) -> SidebarSection {
        var rows = ids
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { sessionRow($0, currentKey: currentKey) }
        for name in cachedNames.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let sid = TmuxSessionID(server: server, name: name)
            rows.append(SidebarSessionRow(
                key: sid.key,
                name: name,
                subtitle: "Cached · tap to connect",
                waiting: 0,
                panes: [],
                isCurrent: false,
                isLocal: server == .local,
                isOpenElsewhere: false,
                isCached: true
            ))
        }
        return SidebarSection(
            id: id,
            title: title,
            subtitle: subtitle,
            sessions: rows,
            canAddSession: canAddSession,
            canEditHost: canEditHost,
            canDeleteHost: canDeleteHost,
            emptyMessage: canAddSession ? "New tmux Session" : nil
        )
    }

    private func sessionRow(_ id: TmuxSessionID, currentKey: String) -> SidebarSessionRow {
        let isCurrent = id.key == currentKey
        let local = LocalTmuxSessionName(id)
        let info = local.flatMap { BentoTerminalWindow.serverSessionInfo[$0.rawValue] }
        let home = NSHomeDirectory()
        let remote = id.server.sshHost
        // Live wherever a Bento window has it: names, status and "done, unseen"
        // follow the control channel instead of lagging a poll behind.
        if let open = isCurrent ? tab : BentoTerminalWindow.tab(for: id.key) {
            let vm = open.viewModel
            let byWindow = vm.panesByWindow
            let polledPanes = info?.windows.flatMap(\.panes) ?? []
            let panes = vm.sessionPanes.map { pane -> SidebarPaneRow in
                let window = pane.windowID.flatMap { w in vm.windows.first { $0.id == w } }
                let sole = pane.windowID.flatMap { byWindow[$0]?.count == 1 ? $0 : nil }
                let path = vm.paneWorkingDirectories[pane.id]
                    ?? polledPanes.first { $0.id == "\(pane.id)" }?.path
                return SidebarPaneRow(
                    sessionKey: id.key, paneID: "\(pane.id)", windowIndex: window?.index,
                    soleWindow: sole,
                    name: SidebarText.paneName(title: pane.title, command: pane.currentCommand, path: path,
                                               windowName: sole != nil ? window?.name : nil,
                                               home: home, remoteHost: remote),
                    detail: SidebarText.paneDetail(command: pane.currentCommand, path: path,
                                                   home: home, remoteHost: remote),
                    status: vm.paneDisplayStatus(pane.id))
            }
            return SidebarSessionRow(
                key: id.key, name: vm.activeTmuxSessionName ?? id.name,
                subtitle: SidebarText.paneCount(panes.count),
                waiting: vm.panesAwaiting, panes: panes,
                isCurrent: isCurrent, isLocal: id.isLocal, isOpenElsewhere: sessionTab(id.key) == nil,
                isOpenHere: sessionTab(id.key) != nil)
        }
        guard let info else {
            // Another host's session we only know the name of.
            return SidebarSessionRow(key: id.key, name: id.name, subtitle: remote ?? "",
                                     waiting: 0, panes: [], isCurrent: false,
                                     isLocal: id.isLocal, isOpenElsewhere: false)
        }
        let panes = info.windows.flatMap { w in
            w.panes.map { p in
                SidebarPaneRow(
                    sessionKey: id.key, paneID: p.id, windowIndex: w.index, soleWindow: nil,
                    name: SidebarText.paneName(title: p.title, command: p.command, path: p.path,
                                               windowName: w.panes.count == 1 ? w.name : nil,
                                               home: home, remoteHost: nil),
                    detail: SidebarText.paneDetail(command: p.command, path: p.path, home: home, remoteHost: nil),
                    status: p.status)
            }
        }
        return SidebarSessionRow(
            key: id.key, name: id.name, subtitle: SidebarText.paneCount(panes.count),
            waiting: info.windows.reduce(0) { $0 + $1.awaitingCount }, panes: panes,
            isCurrent: false, isLocal: true, isOpenElsewhere: false)
    }

    // MARK: Picks & Host Actions

    func wireSidebar() {
        let model = sidebarModel
        model.onSelectSession = { [weak self] row in self?.sidebarPickedSession(row) }
        model.onSelectPane = { [weak self] row in self?.sidebarPickedPane(row) }
        model.onOpenInNewWindow = { row in
            if let id = TmuxSessionID(key: row.key) { BentoTerminalWindow.openInNewWindow(id) }
        }
        model.onRenameSession = { [weak self] row in self?.sidebarRename(row) }
        model.onKillSession = { [weak self] row in self?.sidebarKill(row) }
        model.onDetachSession = { [weak self] row in
            guard let self, let open = self.sessionTab(row.key) else { return }
            self.close(open)
        }
        model.onCloseTerminal = { [weak self] row in
            guard let self, let t = self.tabs.first(where: { $0.isPlain && $0.plainRowKey == row.key }) else { return }
            self.close(t)
        }
        model.onReleaseSize = { [weak self] in self?.releaseSize() }
        model.onNewSessionInSection = { [weak self] section in self?.sidebarNewSession(in: section) }
        model.onNewPlainShellInSection = { [weak self] section in self?.sidebarNewPlainShell(in: section) }
        model.onAddHost = { [weak self] in self?.presentSSHHostSheet(mode: .add) }
        model.onEditHost = { [weak self] section in self?.sidebarEditHost(section) }
        model.onDeleteHost = { [weak self] section in self?.sidebarDeleteHost(section) }
    }

    private func sshAlias(for section: SidebarSection) -> String? {
        guard section.id.hasPrefix(Self.sshSectionPrefix) else { return nil }
        return String(section.id.dropFirst(Self.sshSectionPrefix.count))
    }

    private func sidebarNewSession(in section: SidebarSection) {
        if section.id == "local" {
            BentoTerminalWindow.newSession()
        } else if let alias = sshAlias(for: section) {
            let known = section.sessions.map(\.name)
            let name = TmuxSessionNaming.numbered(BentoTerminalWindow.defaultSessionName, existing: Set(known))
            RemoteTmuxSessions.invalidate(alias)
            MacRemoteSessionCache.record(host: alias, sessions: known + [name])
            BentoTerminalWindow.focusOrOpen(TmuxSessionID.ssh(host: alias, name: name))
        }
    }

    private func sidebarNewPlainShell(in section: SidebarSection) {
        if section.id == "local" {
            BentoTerminalWindow.newWindowNoTmux()
        } else if let alias = sshAlias(for: section) {
            BentoTerminalWindow.newSSHWindow(host: alias)
        }
    }

    private func sidebarEditHost(_ section: SidebarSection) {
        guard let alias = sshAlias(for: section) else { return }
        let entry = SSHConfigFile().entry(alias: alias)?.entry ?? SSHConfigEntry(alias: alias)
        presentSSHHostSheet(mode: .edit(entry))
    }

    private func sidebarDeleteHost(_ section: SidebarSection) {
        guard let alias = sshAlias(for: section), let window else { return }
        let alert = NSAlert()
        alert.messageText = "Delete SSH host '\(alias)'?"
        alert.informativeText = "Removes the Host block for '\(alias)' from ~/.ssh/config."
        alert.alertStyle = .warning
        let deleteButton = alert.addButton(withTitle: "Delete Host")
        alert.addButton(withTitle: "Cancel")
        deleteButton.hasDestructiveAction = true
        deleteButton.keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            do {
                try SSHConfigFile().delete(alias: alias)
                MacRemoteSessionCache.remove(host: alias)
                RemoteTmuxSessions.invalidate(alias)
                MacSSHConfigCache.invalidate()
                BentoTerminalWindow.refreshAllSidebars()
            } catch {
                self?.presentSSHConfigError(error)
            }
        }
    }

    func presentSSHHostSheet(mode: SSHConfigEditMode) {
        guard let presenter = window?.contentViewController else { return }
        let sheet = SSHConfigEditSheet(
            mode: mode,
            onSave: { entry, oldAlias in
                try SSHConfigFile().upsert(entry, replacingAlias: oldAlias)
                if let oldAlias, oldAlias != entry.alias {
                    MacRemoteSessionCache.rename(host: oldAlias, to: entry.alias)
                    RemoteTmuxSessions.invalidate(oldAlias)
                }
                RemoteTmuxSessions.invalidate(entry.alias)
                MacSSHConfigCache.invalidate()
                BentoTerminalWindow.refreshAllSidebars()
            },
            onDelete: { alias in
                try SSHConfigFile().delete(alias: alias)
                MacRemoteSessionCache.remove(host: alias)
                RemoteTmuxSessions.invalidate(alias)
                MacSSHConfigCache.invalidate()
                BentoTerminalWindow.refreshAllSidebars()
            }
        )
        let hosting = NSHostingController(rootView: sheet)
        presenter.presentAsSheet(hosting)
    }

    private func presentSSHConfigError(_ error: Error) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "SSH Config Update Failed"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    /// A session row: its panes, split side by side.
    private func sidebarPickedSession(_ row: SidebarSessionRow) {
        if row.isPlain {
            if let t = tabs.first(where: { $0.isPlain && $0.plainRowKey == row.key }) { show(t) }
        } else if row.isCurrent {
            showSplit()
        } else if let id = TmuxSessionID(key: row.key) {
            BentoTerminalWindow.focusOrOpen(id) { $0.showSplit() }
        }
    }

    /// A pane row: that pane alone.
    private func sidebarPickedPane(_ row: SidebarPaneRow) {
        if !tab.isPlain, row.sessionKey == tab.sessionKey {
            showAlone(pane: row.paneID)
        } else if let id = TmuxSessionID(key: row.sessionKey) {
            BentoTerminalWindow.focusOrOpen(id) { $0.showAlone(pane: row.paneID) }
        }
    }

    /// Gather the panes back into one split window (the structure `Parallel`
    /// used to name). Lossless: the layout they were split in comes back.
    func showSplit() {
        requestMode(.tiled)
        returnFocusToTerminal()
    }

    /// Show one pane alone: every pane gets a window of its own (what
    /// `Focus` used to name) and this one's comes forward. Once spread,
    /// moving between panes is only `select-window` — nothing is redrawn.
    ///
    /// A session built outside Bento with windows AND splits isn't flattened
    /// to do this (that can't be undone exactly): the pane's window comes
    /// forward with the pane selected in it.
    func showAlone(pane raw: String) {
        let vm = tab.viewModel
        Task { [weak self] in
            guard let target = vm.sessionPanes.first(where: { "\($0.id)" == raw }) else { return }
            if !vm.isMixedStructure, vm.sessionMode != .list {
                guard await vm.requestMode(.list) else { return }
            }
            if let window = vm.sessionPanes.first(where: { $0.id == target.id })?.windowID,
               window != vm.activeWindowID {
                vm.selectWindow(window)
            }
            if vm.activePaneID != target.id { vm.selectPane(target.id) }
            self?.rebuildSidebar()
            self?.returnFocusToTerminal()
        }
    }

    /// A pick is navigation, not a reason to keep the keyboard in the list:
    /// typing goes to the terminal you just landed in.
    private func returnFocusToTerminal() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.tab.paneHost else { return }
            host.updateActiveBorders()
        }
    }

    private func sidebarRename(_ row: SidebarSessionRow) {
        if row.isCurrent {
            presentRenameSheet()
            return
        }
        guard let local = TmuxSessionID(key: row.key).flatMap(LocalTmuxSessionName.init) else { return }
        Task { [window] in
            guard let name = await window?.askName(SessionPromptCopy.renameSession, initial: row.name)
            else { return }
            try? await TmuxCLI.rename(session: local, to: name)
            BentoTerminalWindow.onLocalServerChanged?()
        }
    }

    private func sidebarKill(_ row: SidebarSessionRow) {
        guard let window else { return }
        let copy = SessionPromptCopy.killSession(row.name)
        let alert = NSAlert()
        alert.messageText = copy.title
        alert.informativeText = copy.message ?? ""
        alert.alertStyle = .warning
        let kill = alert.addButton(withTitle: copy.confirm)
        alert.addButton(withTitle: "Cancel")
        kill.keyEquivalent = ""
        kill.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            // Over its own connection where there is one: killed from outside,
            // that connection would see the session vanish under it.
            if let m = BentoTerminalWindow.manager(for: row.key), let open = m.sessionTab(row.key) {
                m.performKillSession(tab: open)
            } else if let local = TmuxSessionID(key: row.key).flatMap(LocalTmuxSessionName.init) {
                Task {
                    try? await TmuxCLI.kill(session: local)
                    BentoTerminalWindow.onLocalServerChanged?()
                }
            }
        }
    }
}
#endif
