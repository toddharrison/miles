import Foundation
import QuickLookThumbnailing
import ImageIO
import UniformTypeIdentifiers

/// The cached sizes (longest edge in pixels). Each is a separate file under `thumbnails/<pixels>/` (ADR 0011).
/// One size is kept: the app only ever read 256 (ADR 0016).
public enum ThumbnailSize: Int, CaseIterable, Sendable {
    case medium = 256
}

public enum ThumbnailRenderError: Error, Equatable, Sendable {
    case unreadable(String)
    case encodingFailed
}

/// Turns a local file into JPEG thumbnail bytes. MilesCore cannot use AppKit, so richer renderers
/// (Quick Look for video and PDF, say) can be supplied by the app through this protocol.
/// A renderer reads the file's content, so it must only ever be given a file that is on disk.
public protocol ThumbnailRenderer: Sendable {
    func canRender(kind: String?) -> Bool
    func render(path: String, maxPixelSize: Int) throws -> Data
}

/// Images through ImageIO (JPEG, PNG, HEIC, RAW and so on).
public struct ImageIORenderer: ThumbnailRenderer {
    public init() {}

    public func canRender(kind: String?) -> Bool { kind == FileKind.image.rawValue }

    public func render(path: String, maxPixelSize: Int) throws -> Data {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
            throw ThumbnailRenderError.unreadable(path)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ThumbnailRenderError.unreadable(path)
        }
        return try Self.jpeg(image)
    }

    /// The cached thumbnail format: JPEG at quality 0.8.
    static func jpeg(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ThumbnailRenderError.encodingFailed
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ThumbnailRenderError.encodingFailed }
        return data as Data
    }
}

/// Video, PDF and other documents through Quick Look (VIEW-3), including packages such as Keynote and Pages files.
/// Like every renderer it is only handed a file the thumbnail service has just checked is on disk, so it never
/// causes a download (ADR 0011). A file Quick Look cannot draw is an error, and a stuck request gives up.
public struct QuickLookRenderer: ThumbnailRenderer {
    public static let kinds: Set<String> = [FileKind.video.rawValue, FileKind.document.rawValue, FileKind.text.rawValue]
    let timeout: TimeInterval

    public init(timeout: TimeInterval = 20) { self.timeout = timeout }

    public func canRender(kind: String?) -> Bool { kind.map(Self.kinds.contains) ?? false }

    public func render(path: String, maxPixelSize: Int) throws -> Data {
        let request = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: maxPixelSize, height: maxPixelSize),
                                                   scale: 1, representationTypes: .thumbnail)
        let result = ImageBox()
        let done = DispatchSemaphore(value: 0)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            result.set(representation?.cgImage)
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            QLThumbnailGenerator.shared.cancel(request)
            throw ThumbnailRenderError.unreadable(path)
        }
        guard let image = result.get() else { throw ThumbnailRenderError.unreadable(path) }
        return try ImageIORenderer.jpeg(image)
    }

    /// Hands the image from Quick Look's callback to the waiting caller.
    private final class ImageBox: @unchecked Sendable {
        private let lock = NSLock()
        private var image: CGImage?
        func set(_ image: CGImage?) { lock.withLock { self.image = image } }
        func get() -> CGImage? { lock.withLock { image } }
    }
}

/// Images through ImageIO, everything else Quick Look can draw through Quick Look. The default renderer.
public struct StandardThumbnailRenderer: ThumbnailRenderer {
    let images = ImageIORenderer()
    let quickLook: QuickLookRenderer

    public init(quickLook: QuickLookRenderer = QuickLookRenderer()) { self.quickLook = quickLook }

    public func canRender(kind: String?) -> Bool { images.canRender(kind: kind) || quickLook.canRender(kind: kind) }

    public func render(path: String, maxPixelSize: Int) throws -> Data {
        try images.canRender(kind: FileKind.Classifier().kind(forFileName: path).rawValue)
            ? images.render(path: path, maxPixelSize: maxPixelSize)
            : quickLook.render(path: path, maxPixelSize: maxPixelSize)
    }
}
