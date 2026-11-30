import SwiftUI
import BentoTmuxKit
import Combine
import BentoVoiceKit
import BentoSessionKit
import BentoFilePreviewKit
import BentoFoundationKit
import BentoGhosttyKit
import BentoUISharedKit

extension TerminalWrapperView {
    // MARK: - Top Bar

    /// Session name (primary) + host (subtitle). PRD §3.6: tapping the name is a
    /// quick session switcher — a menu of the host's tmux sessions, switch in
    /// place. Plain (non-tappable) text before tmux is attached.
    @ViewBuilder
    var sessionTitle: some View {
        let label = VStack(spacing: 1) {
            Text(viewModel.activeTmuxSessionName ?? host.displayName)
                .font(.headline).lineLimit(1)
            HStack(spacing: 4) {
                connectionDot
                Text(host.displayName).lineLimit(1)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }

        if viewModel.isTmuxReady {
            Menu {
                ForEach(viewModel.availableTmuxSessions, id: \.self) { name in
                    Button { viewModel.switchSession(name) } label: {
                        if name == viewModel.activeTmuxSessionName {
                            Label(name, systemImage: "checkmark")
                        } else {
                            Text(name)
                        }
                    }
                }
                Divider()
                Button { Task { await viewModel.refreshTmuxSessions() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            } label: {
                label
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
        } else {
            label
        }
    }

    private var sessionMenuContent: some View {
        Group {
            // Arrange, then the session-wide policy, then the session itself.
            // Creating panes is the pane menu's (it knows which pane to split).
            //
            // iPad only: in fullscreen its bar button is gone with the bar, so
            // this row is the way back. An iPhone follows its orientation
            // instead — landscape is fullscreen, portrait isn't — so it has no
            // state to toggle.
            if isRegularWidth {
                Button(action: toggleFullscreen) {
                    Label(isFullscreen ? "Exit Fullscreen" : "Fullscreen",
                          systemImage: isFullscreen ? "arrow.down.right.and.arrow.up.left"
                                                    : "arrow.up.left.and.arrow.down.right")
                }
            }
            if viewModel.isTmuxReady {
                layoutSection
                releaseSizeButton
            }
            Button { showSettings = true } label: {
                Label("Settings", systemImage: "gear")
            }
            if viewModel.isTmuxReady {
                windowsSection
                Button(role: .destructive) { pendingKillSession = true } label: {
                    Label("Kill Session", systemImage: "xmark.circle")
                }
            }
        }
    }

    var sessionMenu: some View {
        Menu { sessionMenuContent } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 20))
        }
    }

    // MARK: - Fullscreen floating chrome

    /// The nav bar's buttons rehosted as floating glass discs over the pane
    /// background while fullscreen: back top-left, Files + ⋯ top-right, and
    /// the session name in the bottom (non-safe) strip.

    /// Bar button (iPad) — also the label source for the floating discs.
    var fullscreenToggleButton: some View {
        Button(action: toggleFullscreen) {
            Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left"
                                           : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 16, weight: .medium))
        }
        .accessibilityLabel(isFullscreen ? "Exit Fullscreen" : "Fullscreen")
    }

    var fullscreenBackButton: some View {
        Button(action: backTapped) {
            Image(systemName: "chevron.left")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.bentoInk)
                .frame(width: 40, height: 40)
        }
        .modifier(GlassChrome(shape: .circle))
        .accessibilityLabel("Sessions")
        .padding(.leading, 12)
    }

    var fullscreenTrailingButtons: some View {
        HStack(spacing: 10) {
            if showsFileBrowser {
                Button { paneBridge.container?.presentFileBrowser() } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.bentoInk)
                        .frame(width: 40, height: 40)
                }
                .modifier(GlassChrome(shape: .circle))
                .accessibilityLabel("Files")
            }
            Menu { sessionMenuContent } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(Color.bentoInk)
                    .frame(width: 40, height: 40)
                    .modifier(GlassChrome(shape: .circle))
            }
        }
        .padding(.trailing, 12)
    }

    private var overflowMenuContext: PaneMenuContext {
        PaneMenuContext(sessionMode: viewModel.sessionMode,
                        paneCount: viewModel.paneViewModels.count)
    }

    /// tmux's named layouts — regular width (iPad) only. Compact widths
    /// render a single pane and never mutate shared split geometry.
    @ViewBuilder
    private var layoutSection: some View {
        if isRegularWidth, PaneMenuLayout.iosOverflowShowsLayouts(overflowMenuContext) {
            Section("Layout") {
                ForEach(TmuxNamedLayout.all) { layout in
                    Button {
                        guard let window = viewModel.activeWindowID else { return }
                        Task { await viewModel.applyWindowLayout(window, layout: layout.slug) }
                    } label: {
                        Label(layout.label, systemImage: layout.symbol)
                    }
                }
            }
        }
    }

    /// Release Size — only when something has fixed the session's size.
    /// Taking it over is the banner's job; this hands it back to the default
    /// (the device used last sets the size). The subtitle names who is being
    /// released, which on a second device is the thing it can't otherwise see.
    @ViewBuilder
    private var releaseSizeButton: some View {
        if viewModel.sizingMode.offersRelease {
            Button { viewModel.releaseSessionSize() } label: {
                Label {
                    Text(TerminalSizingMode.releaseTitle)
                    if let note = viewModel.sizingMode.releaseNote(
                        owner: viewModel.sizingOwner, ownerIsMe: viewModel.sizingOwnerIsMe) {
                        Text(note)
                    }
                } icon: {
                    Image(systemName: TerminalSizingMode.releaseSymbol)
                }
            }
        }
    }

    /// Window ops: switch + close. Parallel(Tiled) ONLY, and it sits at the very
    /// bottom of the menu — Focus mode omits it because its bottom WindowTabBar
    /// already lists every window, and a long live list in the menu was the
    /// BUG-010 scroll-reset mis-tap. Creation lives in List's "+" affordances;
    /// there is no bare "New Window".
    @ViewBuilder
    private var windowsSection: some View {
        if viewModel.sessionMode == .tiled, viewModel.windows.count > 1 {
            Section("Windows") {
                ForEach(viewModel.windows) { window in
                    Button { viewModel.selectWindow(window.id) } label: {
                        if window.id == viewModel.activeWindowID {
                            Label(viewModel.windowDisplayName(window.id), systemImage: "checkmark")
                        } else {
                            Text(viewModel.windowDisplayName(window.id))
                        }
                    }
                }
                Button(role: .destructive) {
                    pendingCloseWindow = viewModel.activeWindowID
                } label: {
                    Label("Close Window", systemImage: "xmark.rectangle")
                }
            }
        }
    }

    var closeWindowPrompt: SessionPromptCopy.Prompt {
        SessionPromptCopy.closeWindow(pendingCloseWindow.map { viewModel.windowDisplayName($0) } ?? "")
    }

    var killSessionPrompt: SessionPromptCopy.Prompt {
        SessionPromptCopy.killSession(viewModel.activeTmuxSessionName)
    }

    @ViewBuilder
    private var connectionDot: some View {
        switch viewModel.connectionState {
        case .connected: Circle().fill(.green).frame(width: 5, height: 5)
        case .connecting: ProgressView().scaleEffect(0.5)
        case .failed: Circle().fill(.red).frame(width: 5, height: 5)
        case .disconnected: Circle().fill(.secondary).frame(width: 5, height: 5)
        }
    }

    func backTapped() {
        // If a pane is focused (zoomed), back exits focus first instead of
        // leaving the session — matches the drill-down mental model.
        if let z = viewModel.zoomedPaneID {
            viewModel.toggleZoom(z)
        } else {
            leaveSession()
        }
    }

    func leaveSession() {
        if let onBack {
            onBack()
        } else {
            dismiss()
        }
    }
}
