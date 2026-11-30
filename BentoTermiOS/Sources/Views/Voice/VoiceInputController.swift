import UIKit
import SwiftUI
import BentoVoiceKit
import BentoSessionKit
import BentoFoundationKit

/// Manages the voice input gesture + recording lifecycle.
/// Added to a pane's terminal view as a long-press gesture recognizer.
///
/// Thin iOS shell over the shared `BentoTerminalCore.VoiceController` state
/// machine (recording, compass-direction routing, preview and error
/// handling). This shell only maps the UIKit gesture onto the shared
/// begin/update/end lifecycle, injects iOS haptics, and adds the iOS-only
/// manual-compose state — the SAME bar as the right-swipe preview, entered by
/// double-tap keyboard. `isManualCompose` just tweaks the copy (输入 placeholder).
///
/// Flow: hold >180ms → start recording → move finger → direction detection →
///       release → inject text based on direction
///
/// The speech engine is chosen per recording from the `speech_engine` setting
/// (see `SpeechEngineKind`).
@MainActor
final class VoiceInputController: VoiceController {
    /// Anchor of the compass overlay in screen points — the host clamps it
    /// against `VoiceCompassView.Metrics` so a press near an edge stays on screen.
    @Published var fingerScreenPosition: CGPoint = .zero

    /// True when the managed bar was opened by double-tap keyboard typing rather
    /// than a voice right-swipe.
    @Published var isManualCompose = false

    /// Measured height of the inline compose bar (content only, excluding its
    /// keyboard offset), published by `ComposeBar` so the pane container can pan
    /// terminal content clear of keyboard + bar — the whole point of the bar is
    /// composing while WATCHING the terminal, so the cursor line must stay
    /// visible above it.
    @Published var composeBarHeight: CGFloat = 0

    /// Escape hatch out of the managed box into the raw keyboard (direct-to-pane
    /// typing), for the minority interactive/TUI case. Set by the pane's VC to
    /// make its surface first responder.
    var onRequestRawKeyboard: (() -> Void)?

    override init() {
        super.init()
        feedback = HapticFeedbackAdapter()
    }

    // MARK: - Gesture Handling

    /// UIKit gesture → shared lifecycle. The compass overlay is anchored at the
    /// press origin and must NOT track the finger — the four arrows sit at fixed
    /// offsets, so they'd move away otherwise; direction is conveyed by the
    /// highlighted arrow, not overlay position.
    func handleLongPress(state: UIGestureRecognizer.State, location: CGPoint) {
        switch state {
        case .began:
            fingerScreenPosition = location
            begin(originScreen: location)

        case .changed:
            update(toScreen: location)

        case .ended, .cancelled:
            end()

        default:
            break
        }
    }

    // MARK: - Manual compose (double-tap keyboard entry)

    /// Open the managed box empty for manual keyboard typing (double-tap entry).
    /// Same surface as voice; the bar auto-focuses so the keyboard comes up at
    /// once. Send is the same atomic paste + CR to the active pane.
    func beginManualCompose() {
        isManualCompose = true
        previewText = ""
        previewLoading = false
        showPreview = true
    }

    /// Leave the managed box and drop straight into the raw keyboard (the pane's
    /// VC wires `onRequestRawKeyboard` to make its surface first responder).
    ///
    /// ORDER MATTERS: hand the first responder off FIRST (the surface takes
    /// over while the bar is still up — UIKit's responder handoff keeps the
    /// keyboard up, the accessory bar appears under the bar), then dismiss the
    /// bar. Reversed, the keyboard collapses and re-expands through the switch.
    func switchToRawKeyboard() {
        onRequestRawKeyboard?()
        showPreview = false
        previewLoading = false
        previewText = ""
        isManualCompose = false
    }

    // Voice's right-swipe preview and the keyboard's manual compose share one
    // bar surface, so every way out of it clears the manual-compose flag.
    override func beginPreview(streamed: String) {
        isManualCompose = false
        super.beginPreview(streamed: streamed)
    }

    override func sendPreview() {
        isManualCompose = false
        super.sendPreview()
    }

    override func cancelPreview() {
        isManualCompose = false
        super.cancelPreview()
    }
}

/// iOS haptics at the shared state machine's feedback moments.
@MainActor
private struct HapticFeedbackAdapter: VoiceFeedbackProviding {
    func prepare() { HapticService.shared.prepare() }
    func recordingStarted() { HapticService.shared.recordingStarted() }
    func directionChanged() { HapticService.shared.directionChanged() }
    func sent() { HapticService.shared.sent() }
    func cancelled() { HapticService.shared.cancelled() }
}

// `TerminalViewModel.handleVoiceResult(_:)` now lives in BentoTerminalCore
// (shared by iOS + macOS).

/// The managed input surface as an INLINE BAR docked above the keyboard (like
/// the quick-keys accessory row) — deliberately NOT a modal: composing is
/// usually done while watching the terminal respond, so the panes stay visible
/// and the container pans them clear of keyboard + bar. Voice's right-swipe
/// preview and double-tap manual compose share it; while the batch model is
/// still re-transcribing, a slim "识别中…" row shows above the field.
///
/// The bar tracks the keyboard frame itself (UIKit notifications, same ground
/// truth as PaneContainerVC) instead of SwiftUI's automatic avoidance — the
/// terminal hierarchy deliberately ignores the keyboard safe area, so relying
/// on propagation here would be fragile. With the keyboard down it rests on
/// the bottom safe inset.
///
/// Lives here (not its own file) so it's picked up by the app target's source
/// list without a project.pbxproj edit.
/// Shared floating bottom bar for both keyboard bars (compose bar + quick-keys
/// bar): sits on the keyboard's top edge — tracked once by the terminal host in
/// global coordinates and passed in — or on the bottom safe inset when the
/// keyboard is down, and reports its rendered height so the viewport can pan
/// content clear of it. One positioning mechanism, one occlusion source.
struct FloatingKeyboardBar<Content: View>: View {
    var keyboardTopGlobal: CGFloat?
    var onHeightChanged: (CGFloat) -> Void
    var content: Content

    init(keyboardTopGlobal: CGFloat?, onHeightChanged: @escaping (CGFloat) -> Void,
         @ViewBuilder content: () -> Content) {
        self.keyboardTopGlobal = keyboardTopGlobal
        self.onHeightChanged = onHeightChanged
        self.content = content()
    }

    var body: some View {
        GeometryReader { geo in
            content
                .background(
                    GeometryReader { barGeo in
                        Color.clear
                            .onAppear { onHeightChanged(barGeo.size.height) }
                            .onChange(of: barGeo.size.height) { _, h in
                                onHeightChanged(h)
                            }
                    }
                )
                .padding(.bottom, bottomPadding(in: geo))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .ignoresSafeArea(.keyboard)
        .onDisappear { onHeightChanged(0) }
    }

    /// Small breathing room between the bar's bottom and the keyboard's top
    /// edge. Computed: static stored properties don't exist on generic types.
    private static var gap: CGFloat { 4 }

    /// Lift the bar to just above the keyboard's top edge, measured in this
    /// view's own global frame so it's correct whatever safe-area context the
    /// overlay lands in. Keyboard down → rest on the bottom safe inset instead.
    private func bottomPadding(in geo: GeometryProxy) -> CGFloat {
        let frame = geo.frame(in: .global)
        guard let keyboardTopGlobal else { return geo.safeAreaInsets.bottom }
        return max(0, frame.maxY - keyboardTopGlobal + Self.gap)
    }
}

struct ComposeBar: View {
    @ObservedObject var controller: VoiceInputController
    /// Keyboard top edge in global (screen) coordinates; nil while hidden.
    /// Tracked once by the terminal host, shared with the quick-keys bar.
    var keyboardTopGlobal: CGFloat?

    var body: some View {
        FloatingKeyboardBar(keyboardTopGlobal: keyboardTopGlobal,
                            onHeightChanged: { controller.composeBarHeight = $0 }) {
            VoiceComposerView(
                controller: controller,
                placeholder: controller.isManualCompose ? "输入并发送" : "输入或修改…",
                submitWithNewline: true
            ) {
                HStack(spacing: 2) {
                    Button { controller.cancelPreview() } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .accessibilityIdentifier("compose.cancel")

                    Button { controller.switchToRawKeyboard() } label: {
                        Image(systemName: "terminal")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .accessibilityIdentifier("compose.raw")
                }
            }
            .padding(.horizontal, 12)
        }
    }
}

/// Liquid-glass chrome for the compose bar's elements on iOS 26+, falling back
/// to the flat bento-surface look on earlier systems (deployment target 17).
/// `tint` colors the glass (the send button's emerald); nil = plain glass.
/// Internal (not private) so the fullscreen floating buttons reuse it.
struct GlassChrome: ViewModifier {
    enum Shape { case circle, capsule, field }
    var shape: Shape
    var tint: Color?

    init(shape: Shape, tint: Color? = nil) {
        self.shape = shape
        self.tint = tint
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            let glass: Glass = tint.map { Glass.regular.tint($0).interactive() }
                ?? Glass.regular.interactive()
            switch shape {
            case .circle:  content.glassEffect(glass, in: .circle)
            case .capsule: content.glassEffect(glass, in: .capsule)
            case .field:   content.glassEffect(glass, in: .rect(cornerRadius: 20))
            }
        } else {
            switch shape {
            case .circle:
                content
                    .background(Circle().fill(tint ?? Color.bentoSurface))
                    .overlay(Circle().strokeBorder(Color.bentoBorder, lineWidth: tint == nil ? 1 : 0))
            case .capsule:
                content
                    .background(Capsule().fill(tint ?? Color.bentoSurface))
                    .overlay(Capsule().strokeBorder(Color.bentoBorder, lineWidth: tint == nil ? 1 : 0))
            case .field:
                content
                    .background(RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.bentoSurface))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.bentoBorder, lineWidth: 1))
            }
        }
    }
}
