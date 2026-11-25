import Foundation

/// Groups faces whose prints are close (ADR 0019). Pure: the caller supplies the distance, so the grouping can be
/// tested without Vision and swapped to another embedding later.
public enum FaceClustering {
    /// Connected components over "distance <= threshold". A chain of near neighbours stays together, as for
    /// near-duplicate images. Clusters are returned largest first, each as ascending indices.
    /// O(n²) distance calls: fine for an evaluation run, and the stored version will bucket first.
    public static func cluster(count: Int, threshold: Float, distance: (Int, Int) -> Float) -> [[Int]] {
        var parent = Array(0..<count)
        func find(_ x: Int) -> Int {
            var root = x
            while parent[root] != root { root = parent[root] }
            var node = x
            while parent[node] != root { (parent[node], node) = (root, parent[node]) }
            return root
        }
        for a in 0..<count {
            for b in (a + 1)..<max(count, a + 1) where distance(a, b) <= threshold {
                let (ra, rb) = (find(a), find(b))
                if ra != rb { parent[max(ra, rb)] = min(ra, rb) }
            }
        }
        var groups: [Int: [Int]] = [:]
        for i in 0..<count { groups[find(i), default: []].append(i) }
        return groups.values.sorted { ($0.count, $1[0]) > ($1.count, $0[0]) }
    }
}
