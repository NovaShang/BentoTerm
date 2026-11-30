import SwiftUI
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#endif

/// Shared floating Liquid Glass Composer capsule (`[leading] [field] [mic] [send]`)
/// used across macOS, iPadOS, and iOS.
@MainActor
public struct VoiceComposerView<Leading: View>: View {
    @ObservedObject public var controller: VoiceController
    public var placeholder: String
    public var submitWithNewline: Bool
    public var onHeightChange: ((CGFloat) -> Void)?
    @ViewBuilder public var leading: () -> Leading

    @FocusState private var focused: Bool

    private let emerald = Color(red: 0.30, green: 0.90, blue: 0.62)

    public init(
        controller: VoiceController,
        placeholder: String = "输入或修改…",
        submitWithNewline: Bool = true,
        onHeightChange: ((CGFloat) -> Void)? = nil,
        @ViewBuilder leading: @escaping () -> Leading
    ) {
        self.controller = controller
        self.placeholder = placeholder
        self.submitWithNewline = submitWithNewline
        self.onHeightChange = onHeightChange
        self.leading = leading
    }

    private var isEmpty: Bool {
        controller.previewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if controller.previewLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("识别中…").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .modifier(ComposerGlass(shape: .capsule))
            }

            HStack(alignment: .bottom, spacing: 6) {
                leading()

                TextField(placeholder, text: $controller.previewText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.system(size: 14))
                    .tint(emerald)
                    .focused($focused)
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
                    .onSubmit {
                        if !isEmpty { controller.sendPreview(submit: submitWithNewline) }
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
#endif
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
                .accessibilityIdentifier("compose.dictate")
                .help(controller.isDictating ? "停止录音" : "点击录音")

                Button { controller.sendPreview(submit: submitWithNewline) } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(isEmpty ? Color.secondary.opacity(0.6) : Color.white)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(isEmpty ? Color.primary.opacity(0.08) : emerald))
                }
                .buttonStyle(.plain)
                .disabled(isEmpty)
                .accessibilityIdentifier("compose.send")
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
                .keyboardShortcut(.return, modifiers: .command)
                .help("发送 (⏎ / ⌘⏎)")
#endif
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .modifier(ComposerGlass(shape: .rect(cornerRadius: 22)))
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            if h.isFinite, h > 0 { onHeightChange?(h) }
        }
        .onAppear {
            focused = true
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                focused = true
            }
#endif
        }
    }
}

public extension VoiceComposerView where Leading == EmptyView {
    init(
        controller: VoiceController,
        placeholder: String = "输入或修改…",
        submitWithNewline: Bool = true,
        onHeightChange: ((CGFloat) -> Void)? = nil
    ) {
        self.init(
            controller: controller,
            placeholder: placeholder,
            submitWithNewline: submitWithNewline,
            onHeightChange: onHeightChange,
            leading: { EmptyView() }
        )
    }
}

private struct ComposerGlass: ViewModifier {
    enum Shape { case capsule, rect(cornerRadius: CGFloat) }
    let shape: Shape

    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            let glass = Glass.regular.interactive()
            switch shape {
            case .capsule:     content.glassEffect(glass, in: .capsule)
            case .rect(let r): content.glassEffect(glass, in: .rect(cornerRadius: r))
            }
        } else {
            switch shape {
            case .capsule:
                content.background(.regularMaterial, in: Capsule())
            case .rect(let r):
                content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: r, style: .continuous))
            }
        }
    }
}
