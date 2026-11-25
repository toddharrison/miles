import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// One face found in an image, with a print for comparing it to other faces (ADR 0019).
public struct DetectedFace: Sendable {
    /// The face rectangle in pixels of the oriented image, origin at the top left.
    public var rect: CGRect
    public var print: FacePrint
    /// The cropped face (with a margin), for showing a person and for judging clusters.
    public var crop: CGImage
}

/// A comparable description of a face. Smaller distance means more alike.
public struct FacePrint: @unchecked Sendable {
    let observation: FeaturePrintObservation
    public func distance(to other: FacePrint) -> Float {
        Float((try? observation.distance(to: other.observation)) ?? .infinity)
    }
}

/// Finds faces with Vision and describes each with a feature print of its crop. On-device only (ADR 0003, 0019).
/// Vision has no face-recognition embedding, so a print describes the crop, not the person: expect weaker grouping
/// than a dedicated face model. The evaluation command exists to measure that on real photos.
public struct FaceAnalyzer: Sendable {
    public var minimumFaceSide = 64
    /// Extra room around the face rectangle, as a fraction of its size.
    public var margin: CGFloat = 0.3
    /// The longest edge the image is decoded at. Faces in a very large photo stay big enough at this size.
    public var maximumDimension = 2048

    public init() {}

    /// Detects faces in a local image file. Throws if the image cannot be read.
    public func faces(inImageAt path: String) async throws -> [DetectedFace] {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { throw FaceError.unreadable }
        // Decoded with its orientation applied, so rectangles and crops match what the user sees.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maximumDimension]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw FaceError.unreadable }
        let size = CGSize(width: image.width, height: image.height)

        var result: [DetectedFace] = []
        for observation in try await DetectFaceRectanglesRequest().perform(on: image) {
            let box = observation.boundingBox.toImageCoordinates(size, origin: .upperLeft)
            guard min(box.width, box.height) >= CGFloat(minimumFaceSide) else { continue }
            let padded = box.insetBy(dx: -box.width * margin, dy: -box.height * margin)
                .intersection(CGRect(origin: .zero, size: size)).integral
            guard let crop = image.cropping(to: padded) else { continue }
            let print = try await GenerateImageFeaturePrintRequest().perform(on: crop)
            result.append(DetectedFace(rect: box, print: FacePrint(observation: print), crop: crop))
        }
        return result
    }
}

public enum FaceError: Error, LocalizedError, Sendable {
    case unreadable
    public var errorDescription: String? { "the image could not be read" }
}
