import CoreGraphics
import Foundation
import ImageIO
import MilesAI
import MilesCore
import UniformTypeIdentifiers

/// `faces eval`: the evaluation gate of ADR 0019. Reads a folder, finds and groups faces, and reports what it
/// found. Stores nothing in any library and changes no photo. `--export` writes the face crops, one folder per
/// cluster, so the grouping can be judged by eye.
extension CLI {
    static func facesCommand(_ args: inout [String]) throws {
        let usage = "usage: faces eval <folder> [--limit <images>] [--threshold <distance>] [--export <dir>]"
        guard args.first == "eval" else { throw Failure(message: usage) }
        args.removeFirst()
        let limit = try take("--limit", from: &args).map { value -> Int in
            guard let n = Int(value), n > 0 else { throw Failure(message: "--limit needs a positive number") }
            return n
        } ?? 300
        let threshold = try take("--threshold", from: &args).map { value -> Float in
            guard let t = Float(value), t > 0 else { throw Failure(message: "--threshold needs a positive number") }
            return t
        }
        let export = take("--export", from: &args)
        guard let folder = args.first, args.count == 1 else { throw Failure(message: usage) }

        let enumerator = FileManager.default.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var images: [String] = []
        var notDownloaded = 0
        let fs = RealFileSystem()
        while let url = enumerator?.nextObject() as? URL, images.count < limit {
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { continue }
            // Reading an iCloud placeholder would download it. Miles never does that to look at a file.
            if (try? fs.metadata(at: url.path))?.isDataless == true { notDownloaded += 1 } else { images.append(url.path) }
        }
        if notDownloaded > 0 { print("\(notDownloaded) images are in iCloud and not downloaded; skipped (nothing is downloaded)") }
        guard !images.isEmpty else { throw Failure(message: "no local images in \(folder)") }

        let analyzer = FaceAnalyzer()
        let paths = images
        let found = blocking { () async -> [(path: String, face: DetectedFace)] in
            var all: [(String, DetectedFace)] = []
            for (n, path) in paths.enumerated() {
                if let faces = try? await analyzer.faces(inImageAt: path) { all += faces.map { (path, $0) } }
                if (n + 1) % 25 == 0 { FileHandle.standardError.write(Data("  \(n + 1) of \(paths.count) images\n".utf8)) }
            }
            return all
        }
        print("\(images.count) images, \(found.count) faces of at least \(analyzer.minimumFaceSide) pixels")
        guard found.count > 1 else { return }

        // Distances are computed once and reused for every threshold.
        let n = found.count
        var matrix = [Float](repeating: 0, count: n * n)
        var all: [Float] = []
        for a in 0..<n { for b in (a + 1)..<n {
            let d = found[a].face.print.distance(to: found[b].face.print)
            matrix[a * n + b] = d; matrix[b * n + a] = d; all.append(d)
        } }
        all.sort()
        func at(_ q: Double) -> Float { all[min(Int(Double(all.count - 1) * q), all.count - 1)] }
        print(String(format: "pair distances: min %.2f, 5%% %.2f, 25%% %.2f, median %.2f", all[0], at(0.05), at(0.25), at(0.5)))

        func clusters(_ t: Float) -> [[Int]] { FaceClustering.cluster(count: n, threshold: t) { matrix[$0 * n + $1] } }
        print("\nthreshold sweep (a smaller threshold groups less; pick the one whose clusters look like single people):")
        for q in [0.01, 0.02, 0.05, 0.1, 0.2] {
            let t = at(q), groups = clusters(t)
            let multi = groups.filter { $0.count > 1 }
            print(String(format: "  %.2f: %d clusters of 2+ faces (largest %d), %d faces on their own", t, multi.count, multi.first?.count ?? 0, groups.count - multi.count))
        }

        let chosen = threshold ?? at(0.05)
        let groups = clusters(chosen).filter { $0.count > 1 }
        print(String(format: "\nat threshold %.2f:", chosen))
        for (i, group) in groups.prefix(30).enumerated() {
            let files = Set(group.map { found[$0].path }).count
            print("  cluster \(i + 1): \(group.count) faces from \(files) images")
        }
        if let export {
            for (i, group) in groups.enumerated() {
                let dir = "\(export)/cluster-\(String(format: "%02d", i + 1))"
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                for (j, index) in group.enumerated() { try writeJPEG(found[index].face.crop, to: "\(dir)/face-\(j + 1).jpg") }
            }
            print("crops written to \(export), one folder per cluster. Open them and check each folder holds one person.")
        } else {
            print("add --export <dir> to write the face crops per cluster and judge them by eye")
        }
    }

    private static func writeJPEG(_ image: CGImage, to path: String) throws {
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw Failure(message: "could not write \(path)") }
    }
}
