import BentoVoiceKit
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import Combine
import SwiftUI
import BentoSessionKit
import BentoFoundationKit

/// macOS hold-to-talk voice controller — a thin shell over the shared
/// `BentoTerminalCore.VoiceController` state machine (recording, compass-
/// direction routing, preview, error handling). Its only job here is
/// the platform seam: macOS screen coords are y-up, the shared controller works
/// in y-down point space, so both entry points flip y. One per terminal window,
/// owned by `GhosttyTiledPaneHost`; the shared published state drives
/// `MacVoiceOverlay` / `MacVoicePreviewView` below.
@MainActor
public final class MacVoiceController: VoiceController {
    public override func begin(originScreen p: CGPoint) {
        super.begin(originScreen: CGPoint(x: p.x, y: -p.y))
    }

    public override func update(toScreen p: CGPoint) {
        super.update(toScreen: CGPoint(x: p.x, y: -p.y))
    }

    // prewarm / end / preview send+cancel / onResult / readScreenText inherited
}

/// macOS floating Liquid Glass Composer capsule docked at the bottom of the
/// terminal host — one continuous capsule (`[xmark] [field] [send]`), modeled
/// after `palo-ally`'s `ComposerView`. ⏎ sends, ⎋ cancels.
struct MacVoicePreviewView: View {
    @ObservedObject var controller: MacVoiceController
    var onHeightChange: ((CGFloat) -> Void)? = nil
    @FocusState private var focused: Bool

    private let emerald = Color(red: 0.30, green: 0.90, blue: 0.62)

    private var isEmpty: Bool {
        controller.previewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if controller.previewLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("识别中…").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .modifier(MacComposerGlass(shape: .capsule))
            }

            HStack(alignment: .bottom, spacing: 6) {
                Button { controller.cancelPreview() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("取消 (⎋)")

                TextField("输入或修改…", text: $controller.previewText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.system(size: 14))
                    .tint(emerald)
                    .focused($focused)
                    .onSubmit {
                        if !isEmpty { controller.sendPreview(submit: true) }
                    }
                    .onChange(of: focused) { _, isFocused in
                        guard isFocused else { return }
                        // AppKit's NSTextField selects all text on focus; move
                        // the caret to the end so typing appends to dictation.
                        DispatchQueue.main.async {
                            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                                let end = (editor.string as NSString).length
                                editor.setSelectedRange(NSRange(location: end, length: 0))
                            }
                        }
                    }
                    .padding(.vertical, 7)

                Button { controller.toggleDictation() } label: {
                    Image(systemName: controller.isDictating ? "mic.fill" : "mic")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(controller.isDictating ? Color.white : Color.secondary)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(controller.isDictating ? Color.red : Color.clear))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(controller.isDictating ? "停止录音" : "点击录音")

                Button { controller.sendPreview(submit: true) } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(isEmpty ? Color.secondary.opacity(0.6) : Color.white)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(isEmpty ? Color.primary.opacity(0.08) : emerald))
                }
                .buttonStyle(.plain)
                .disabled(isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
                .help("发送 (⏎ / ⌘⏎)")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .modifier(MacComposerGlass(shape: .rect(cornerRadius: 22)))
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            if h.isFinite, h > 0 { onHeightChange?(h) }
        }
        .onAppear {
            focused = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                focused = true
            }
        }
    }
}

private struct MacComposerGlass: ViewModifier {
    enum Shape { case circle, capsule, rect(cornerRadius: CGFloat) }
    let shape: Shape
    var tint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let glass: Glass = tint.map { Glass.regular.tint($0).interactive() }
                ?? Glass.regular.interactive()
            switch shape {
            case .circle:      content.glassEffect(glass, in: .circle)
            case .capsule:     content.glassEffect(glass, in: .capsule)
            case .rect(let r): content.glassEffect(glass, in: .rect(cornerRadius: r))
            }
        } else {
            switch shape {
            case .circle:
                content
                    .background(tint ?? Color.clear, in: Circle())
                    .background(.regularMaterial, in: Circle())
            case .capsule:
                content.background(.regularMaterial, in: Capsule())
            case .rect(let r):
                content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: r, style: .continuous))
            }
        }
    }
}

/// Compass + transcript overlay, rendered in SwiftUI (materials, shadows, smooth
/// highlight) and hosted in AppKit. The host sizes/positions and shows/hides it;
/// it never intercepts the mouse (the recording drag belongs to the surface).
///
/// The root view observes the controller directly, so the SwiftUI view tree is
/// created ONCE — state changes flow through `@ObservedObject` and the
/// animations (bubble growing line by line, discs morphing) actually run.
/// (Rebuilding the root view on every transcript update threw the animation
/// state away: the bubble jumped straight to full size instead of growing.)
@MainActor
public final class MacVoiceOverlay: NSView {
    private let hosting: NSHostingView<VoiceCompassView>
    private let controller: MacVoiceController

    /// Where the transcript bubble sits relative to the anchor. Set by the host
    /// when it positions the overlay — i.e. BEFORE the recording (and the
    /// compass's entrance animation) begins, which is why replacing the root
    /// view here is safe: mid-recording it would cancel the animation.
    public var placement = VoiceCompassView.Placement() {
        didSet {
            guard placement != oldValue else { return }
            hosting.rootView = VoiceCompassView(controller: controller, placement: placement)
        }
    }

    public init(controller: MacVoiceController, frame frameRect: NSRect) {
        self.controller = controller
        hosting = NSHostingView(rootView: VoiceCompassView(controller: controller))
        super.init(frame: frameRect)
        wantsLayer = true
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

#endif
