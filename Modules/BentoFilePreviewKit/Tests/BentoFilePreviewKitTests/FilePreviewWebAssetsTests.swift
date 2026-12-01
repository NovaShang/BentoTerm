import Foundation
import JavaScriptCore
import Testing
import BentoFilePreviewKit

/// The web preview is only as good as its bundled assets — these tests load
/// the vendored highlight.js / markdown-it plus our preview.js into a bare
/// JSContext (no WebView) and exercise the render pipeline offline.
@Suite struct FilePreviewWebAssetsTests {
    /// The library ships the PathPreview assets in its own resource bundle
    /// (`BentoFilePreviewKit_BentoFilePreviewKit.bundle`); SwiftPM does not
    /// copy them into the test bundle, so locate that bundle next to the test
    /// runner, falling back to the source tree for other runners.
    private var previewAssetsURL: URL? {
        let sibling = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("BentoFilePreviewKit_BentoFilePreviewKit.bundle")
        if let bundle = Bundle(path: sibling.path) {
            return (bundle.resourceURL ?? bundle.bundleURL)
                .appendingPathComponent("PathPreview")
        }
        // Source-tree fallback (e.g. an Xcode test runner keeps no adjacent
        // bundle). The package is checked out at a fixed relative location.
        let pkg = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/BentoFilePreviewKitTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // package root
        let src = pkg.appendingPathComponent(
            "Sources/BentoFilePreviewKit/Resources/PathPreview")
        return FileManager.default.fileExists(atPath: src.path) ? src : nil
    }

    private func resourceURL(_ name: String) -> URL? {
        previewAssetsURL?.appendingPathComponent(name)
    }

    @Test func bundledAssetsPresent() {
        for name in ["preview.html", "preview.css", "preview.js",
                     "highlight.min.js", "markdown-it.min.js", "purify.min.js",
                     "hljs-github.min.css", "hljs-github-dark.min.css",
                     "LICENSES.txt"] {
            #expect(resourceURL(name) != nil, "missing \(name)")
        }
    }

    private func pipelineContext() throws -> JSContext {
        let ctx = try #require(JSContext())
        var jsError: String?
        ctx.exceptionHandler = { _, exc in jsError = exc?.toString() }
        ctx.evaluateScript("var window = this;")
        for file in ["highlight.min.js", "markdown-it.min.js", "preview.js"] {
            let url = try #require(resourceURL(file))
            ctx.evaluateScript(try String(contentsOf: url, encoding: .utf8))
            #expect(jsError == nil, "\(file): \(jsError ?? "")")
        }
        return ctx
    }

    @Test func swiftCodeHighlights() throws {
        let ctx = try pipelineContext()
        ctx.setObject("let x = 42 // note", forKeyedSubscript: "src" as NSString)
        let html = ctx.evaluateScript("highlightedCode('main.swift', src)")?.toString() ?? ""
        #expect(html.contains("hljs-keyword"))
        #expect(html.contains("hljs-comment"))
    }

    @Test func markdownRenders() throws {
        let ctx = try pipelineContext()
        ctx.setObject("# Title\n\n- item\n\n```swift\nlet a = 1\n```\n![alt](http://x/y.png)",
                      forKeyedSubscript: "src" as NSString)
        let html = ctx.evaluateScript("md.render(src)")?.toString() ?? ""
        #expect(html.contains("<h1>Title</h1>"))
        #expect(html.contains("<li>item</li>"))
        #expect(html.contains("hljs-keyword"))          // fenced code highlighted
        #expect(html.contains("img-stub"))              // images stubbed, not loaded
        #expect(!html.contains("<img"))
    }

    @Test func relativeImagesBecomeFillPlaceholders() throws {
        // File-relative images (markdown semantics: relative to the FILE's
        // directory) render as placeholders the native side fills with data:
        // URIs; remote images stay inert stubs (the page never networks).
        let ctx = try pipelineContext()
        ctx.setObject("![shot](images/screenshot.png)\n\n![remote](https://x/y.png)",
                      forKeyedSubscript: "src" as NSString)
        let html = ctx.evaluateScript("md.render(src)")?.toString() ?? ""
        #expect(html.contains("data-bento-src=\"images/screenshot.png\""))
        #expect(html.contains("img-stub"))          // the https one
        #expect(!html.contains("src=\"https:"))     // never a live remote src
    }

    @Test func embeddedHTMLRendersInMarkdown() throws {
        // html:true — markdown-it now passes embedded HTML through. Safety moves
        // to DOMPurify, a DOM-layer step absent from this bare JSContext, so here
        // we just confirm the passthrough that makes the feature work.
        let ctx = try pipelineContext()
        ctx.setObject("Press <kbd>Esc</kbd>, then <details><summary>more</summary>x</details>",
                      forKeyedSubscript: "src" as NSString)
        let html = ctx.evaluateScript("md.render(src)")?.toString() ?? ""
        #expect(html.contains("<kbd>Esc</kbd>"))
        #expect(html.contains("<details>"))
    }

    @Test func codeViewNeverRendersHTML() throws {
        // Non-markdown files always go through hljs/escape — raw HTML stays inert
        // text regardless of the markdown html setting.
        let ctx = try pipelineContext()
        ctx.setObject("hello <script>alert(1)</script>", forKeyedSubscript: "src" as NSString)
        let code = ctx.evaluateScript("highlightedCode('x.txt', src)")?.toString() ?? ""
        #expect(!code.contains("<script>"))
        #expect(code.contains("&lt;script&gt;"))
    }

    @Test func sanitizePassesThroughWhenNoDOM() throws {
        // The sanitizer is DOM-only (DOMPurify); offline it's a documented no-op
        // so the render pipeline still loads and runs without a DOM.
        let ctx = try pipelineContext()
        let out = ctx.evaluateScript("bentoSanitize('<b>x</b>')")?.toString() ?? ""
        #expect(out == "<b>x</b>")
    }

    @Test func hugeFileFallsBackToPlainText() throws {
        let ctx = try pipelineContext()
        ctx.evaluateScript("var big = 'x = 1;\\n'.repeat(40000);")   // ~280 KB
        let html = ctx.evaluateScript("highlightedCode('big.js', big)")?.toString() ?? ""
        #expect(!html.contains("hljs-"))
    }

    @Test func htmlPreviewInjectsOfflineCSP() {
        let withHead = HTMLPreviewSanitizer.injectOfflineCSP("<!DOCTYPE html><html><head><title>X</title></head><body>Hi</body></html>")
        #expect(withHead.contains("<head>\n" + HTMLPreviewSanitizer.offlineCSPMeta))
        #expect(withHead.contains("<body>Hi</body>"))

        let withDoctypeOnly = HTMLPreviewSanitizer.injectOfflineCSP("<!DOCTYPE html><body>Hi</body>")
        #expect(withDoctypeOnly.contains("<!DOCTYPE html>\n" + HTMLPreviewSanitizer.offlineCSPMeta))

        let fragment = HTMLPreviewSanitizer.injectOfflineCSP("<div>Hello</div>")
        #expect(fragment.hasPrefix(HTMLPreviewSanitizer.offlineCSPMeta + "\n<div>Hello</div>"))
    }
}

#if canImport(WebKit) && os(macOS)
import WebKit

/// End-to-end through a real `FilePreviewWebView`: the JSContext suite above
/// proves the page asks for relative images, this proves the native side
/// actually answers on the path every real preview takes.
@Suite(.serialized) @MainActor struct FilePreviewImageFillTests {

    /// The panel builds ONE WebView per opened file, so `render` always lands
    /// before the template finished loading and gets flushed from `didFinish`.
    /// That flush used to drop the image base, and markdown images never filled.
    @Test func relativeImageFillsWhenRenderPrecedesTemplateLoad() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bento-md-img-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("figures"), withIntermediateDirectories: true)
        let png = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
        try png.write(to: dir.appendingPathComponent("figures/shot.png"))
        defer { try? FileManager.default.removeItem(at: dir) }

        let view = FilePreviewWebView.makePreview()
        view.render(fileName: "doc.md", text: "![图1](figures/shot.png)", line: nil,
                    dark: false,
                    imageBase: .init(directory: dir.path, source: LocalFileSource()))

        var src = ""
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 100_000_000)
            let js = "(function(){var e=document.querySelector('img.md-img');" +
                     "return (e && e.getAttribute('src')) || '';})()"
            src = (try? await view.evaluateJavaScript(js)) as? String ?? ""
            if !src.isEmpty { break }
        }
        #expect(src.hasPrefix("data:image/png;base64,"))
    }

    /// A document with more images than one screenful holds. The fill used to
    /// stop after a fixed 12, and every image past that stayed an <img> with no
    /// src — a blank box, no stub, no error. Now the page requests them as they
    /// approach the viewport, so the tail fills once it's scrolled to.
    @Test func imagesPastTheFirstScreenfulFillWhenScrolledTo() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bento-md-img-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
        let count = 20
        // Filler between images so the document is far taller than one screen —
        // otherwise every image sits inside the observer's margin at once and
        // the lazy path never gets exercised.
        let filler = String(repeating: "lorem ipsum dolor sit amet\n\n", count: 40)
        var text = ""
        for i in 0..<count {
            try png.write(to: dir.appendingPathComponent("img\(i).png"))
            text += "![shot \(i)](img\(i).png)\n\n" + filler
        }

        let view = FilePreviewWebView.makePreview()
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        view.render(fileName: "doc.md", text: text, line: nil, dark: false,
                    imageBase: .init(directory: dir.path, source: LocalFileSource()))

        // Walk down the document a screenful at a time — the way a reader
        // does — counting how many images have been filled in.
        let js = """
        (function () {
          window.scrollBy(0, 400);
          var n = 0;
          document.querySelectorAll('img[data-bento-src]').forEach(function (e) {
            if ((e.getAttribute('src') || '').indexOf('data:image/png') === 0) { n++; }
          });
          return n;
        })()
        """
        var filled = 0
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 100_000_000)
            filled = ((try? await view.evaluateJavaScript(js)) as? NSNumber)?.intValue ?? 0
            if filled == count { break }
        }
        #expect(filled == count)
    }
}
#endif
