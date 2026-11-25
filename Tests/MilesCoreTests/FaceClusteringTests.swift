import Testing
@testable import MilesCore

@Suite("Face clustering (ADR 0019)")
struct FaceClusteringTests {
    /// Points on a line: distance is the gap between them.
    func cluster(_ points: [Float], threshold: Float) -> [[Int]] {
        FaceClustering.cluster(count: points.count, threshold: threshold) { abs(points[$0] - points[$1]) }
    }

    @Test func closePointsJoinAndFarOnesStayApart() {
        #expect(cluster([0, 0.1, 5, 5.1, 5.2, 20], threshold: 0.5) == [[2, 3, 4], [0, 1], [5]])
    }

    @Test func aChainOfNeighboursStaysTogether() {
        #expect(cluster([0, 1, 2, 3], threshold: 1) == [[0, 1, 2, 3]])
    }

    @Test func aSmallerThresholdNeverGroupsMore() {
        let points: [Float] = [0, 0.4, 0.9, 3, 3.3, 8]
        #expect(cluster(points, threshold: 0.35).count >= cluster(points, threshold: 0.5).count)
    }

    @Test func emptyAndSingleInputs() {
        #expect(cluster([], threshold: 1).isEmpty)
        #expect(cluster([4], threshold: 1) == [[0]])
    }
}
