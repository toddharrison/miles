import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import MilesCore

/// Thumbnails for video, PDF and documents through Quick Look (VIEW-3), on real files.
@Suite("Quick Look thumbnails")
struct QuickLookRendererTests {
    static func makePDF(at path: String) throws {
        var box = CGRect(x: 0, y: 0, width: 600, height: 800)
        let context = try #require(CGContext(URL(fileURLWithPath: path) as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 100, y: 100, width: 400, height: 600))
        context.endPDFPage()
        context.closePDF()
    }

    static func pixelSize(_ data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return max(props[kCGImagePropertyPixelWidth] as? Int ?? 0, props[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }

    @Test func pdfsAndTextFilesGetAThumbnail() throws {
        let tmp = try TempDir(); defer { tmp.cleanup() }
        let pdf = tmp.path + "/page.pdf"
        try Self.makePDF(at: pdf)
        let text = tmp.path + "/notes.txt"
        try Data(String(repeating: "Notes about the trip.\n", count: 40).utf8).write(to: URL(fileURLWithPath: text))
        let renderer = QuickLookRenderer()
        for path in [pdf, text] {
            let data = try renderer.render(path: path, maxPixelSize: 256)
            let side = try #require(Self.pixelSize(data), "\(path) gives a readable JPEG")
            #expect(side > 0 && side <= 256)
        }
    }

    @Test func theStandardRendererRoutesByKind() {
        let r = StandardThumbnailRenderer()
        for kind in ["image", "video", "document", "text"] { #expect(r.canRender(kind: kind), "\(kind)") }
        for kind in ["audio", "archive", "other", nil] { #expect(!r.canRender(kind: kind), "\(kind ?? "nil")") }
    }

    @Test func aFileQuickLookCannotDrawIsAnErrorNotAHang() throws {
        let tmp = try TempDir(); defer { tmp.cleanup() }
        let junk = tmp.path + "/broken.pdf"
        try Data("not a pdf".utf8).write(to: URL(fileURLWithPath: junk))
        #expect(throws: (any Error).self) { try QuickLookRenderer(timeout: 10).render(path: junk, maxPixelSize: 256) }
    }
}
