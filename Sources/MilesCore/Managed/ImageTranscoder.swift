import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImageFormat: String, Sendable { case jpeg, heic }

/// What standardization needs to know about an image before it decides anything.
public struct ImageInfo: Equatable, Sendable {
    /// Nil for a format Miles does not re-encode (PNG, RAW, TIFF, ...).
    public var format: ImageFormat?
    public var width: Int
    public var height: Int
    /// More than one frame: animated or a multi-image container. Never re-encoded.
    public var frameCount: Int
    public var isRaw: Bool
    public var hasLocation: Bool
    public var longEdge: Int { max(width, height) }

    public init(format: ImageFormat?, width: Int, height: Int, frameCount: Int = 1, isRaw: Bool = false, hasLocation: Bool = false) {
        self.format = format; self.width = width; self.height = height
        self.frameCount = frameCount; self.isRaw = isRaw; self.hasLocation = hasLocation
    }
}

/// Reads and re-encodes image bytes. MilesCore may use ImageIO but not AppKit, and tests need a
/// deterministic stand-in, so the work sits behind this protocol.
public protocol ImageTranscoder: Sendable {
    func inspect(_ data: Data) -> ImageInfo?
    /// Re-encodes in the same format. Scales down so the long edge is at most `maxLongEdge` (never up),
    /// keeps orientation, EXIF and the colour profile, and drops GPS data only if `stripLocation`.
    func encode(_ data: Data, maxLongEdge: Int?, quality: Double, stripLocation: Bool) throws -> Data
    /// Turns the picture by quarter turns clockwise (negative for counter-clockwise) without re-encoding the pixels,
    /// by setting the orientation the file records (ADR 0018). Throws `unsupported` for what cannot be done losslessly.
    func rotated(_ data: Data, quarterTurnsClockwise turns: Int) throws -> Data
}

extension ImageTranscoder {
    public func rotated(_ data: Data, quarterTurnsClockwise turns: Int) throws -> Data { throw TranscodeError.unsupported }
}

/// EXIF orientation values 1...8, and how a turn of the displayed picture changes them.
public enum ImageOrientation {
    /// The orientation after turning the displayed picture `turns` quarter turns clockwise.
    public static func rotated(_ orientation: Int, quarterTurnsClockwise turns: Int) -> Int {
        let clockwise = [1: 6, 2: 7, 3: 8, 4: 5, 5: 2, 6: 3, 7: 4, 8: 1]
        let counter = Dictionary(uniqueKeysWithValues: clockwise.map { ($1, $0) })
        var value = (1...8).contains(orientation) ? orientation : 1
        let n = ((turns % 4) + 4) % 4
        for _ in 0..<(n == 3 ? 1 : n) { value = (n == 3 ? counter : clockwise)[value] ?? value }
        return value
    }
}

public enum TranscodeError: Error, Equatable, LocalizedError, Sendable {
    case unreadable, unsupported, encodingFailed
    public var errorDescription: String? {
        switch self {
        case .unreadable: "the image could not be read"
        case .unsupported: "this image format is not re-encoded"
        case .encodingFailed: "the image could not be re-encoded"
        }
    }
}

/// ImageIO implementation. JPEG and HEIC are re-encoded; everything else is reported as unsupported.
public struct ImageIOTranscoder: ImageTranscoder {
    public init() {}

    public func inspect(_ data: Data) -> ImageInfo? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        guard let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let type = CGImageSourceGetType(source).map { UTType($0 as String) } ?? nil
        let format: ImageFormat? = type == .jpeg ? .jpeg : type == .heic ? .heic : nil
        return ImageInfo(format: format, width: width, height: height, frameCount: CGImageSourceGetCount(source),
                         isRaw: type?.conforms(to: UTType("public.camera-raw-image") ?? .rawImage) ?? false,
                         hasLocation: props[kCGImagePropertyGPSDictionary] != nil)
    }

    public func encode(_ data: Data, maxLongEdge: Int?, quality: Double, stripLocation: Bool) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
              let info = inspect(data) else { throw TranscodeError.unreadable }
        guard let format = info.format else { throw TranscodeError.unsupported }
        let type: UTType = format == .jpeg ? .jpeg : .heic
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { throw TranscodeError.encodingFailed }
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let maxLongEdge, info.longEdge > maxLongEdge { options[kCGImageDestinationImageMaxPixelSize] = maxLongEdge }
        if stripLocation { options[kCGImageMetadataShouldExcludeGPS] = true }
        // From the source, so orientation, EXIF and the colour profile travel with the pixels.
        CGImageDestinationAddImageFromSource(destination, source, 0, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw TranscodeError.encodingFailed }
        return out as Data
    }

    public func rotated(_ data: Data, quarterTurnsClockwise turns: Int) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
              let info = inspect(data) else { throw TranscodeError.unreadable }
        guard !info.isRaw, let type = CGImageSourceGetType(source) else { throw TranscodeError.unsupported }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let current = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let target = ImageOrientation.rotated(current, quarterTurnsClockwise: turns)
        guard target != current else { return data }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type, 1, nil) else { throw TranscodeError.unsupported }
        // Copies the encoded image as it is and changes only the recorded orientation, so there is no quality loss.
        let options: [CFString: Any] = [kCGImageDestinationOrientation: target, kCGImageDestinationMergeMetadata: true]
        var error: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &error) else { throw TranscodeError.unsupported }
        // Checked, not assumed: the copy must read back with the orientation asked for and the same pixels.
        guard let check = CGImageSourceCreateWithData(out as CFData, nil),
              let after = CGImageSourceCopyPropertiesAtIndex(check, 0, nil) as? [CFString: Any],
              (after[kCGImagePropertyOrientation] as? Int) == target,
              after[kCGImagePropertyPixelWidth] as? Int == info.width, after[kCGImagePropertyPixelHeight] as? Int == info.height
        else { throw TranscodeError.unsupported }
        return out as Data
    }
}
