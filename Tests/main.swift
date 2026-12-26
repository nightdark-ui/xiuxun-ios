import Foundation

let quick = RetrievalPolicy.angles(rotation: true, speed: 0, fast: false)
let full = RetrievalPolicy.angles(rotation: true, speed: 2, fast: false)
precondition(quick == [0])
precondition(full == [0,45,90,135,180,225,270,315])
precondition(RetrievalPolicy.angles(rotation: false, speed: 2, fast: false) == quick)
precondition(RetrievalPolicy.angles(rotation: true, speed: 1, fast: false).count == 4)
func cache(_ angles: [Int], _ mirror: Bool = false, _ x: UInt8 = 3) -> String {
    RetrievalPolicy.key(pixels: [1, 2, x, 4], width: 2, height: 2, angles: angles,
                        mirror: mirror, repeating: false)
}
precondition(cache(quick) != cache(full))
precondition(cache(full) == cache(full))
precondition(cache(full) != cache(full, true))
precondition(cache(full) != cache(full, false, 4))
precondition(!RetrievalPolicy.canLearn([]))
precondition(!RetrievalPolicy.canLearn([UInt8](repeating: 247, count: 224*224)))
precondition(!RetrievalPolicy.canLearn([247,248,247,248]))
precondition(RetrievalPolicy.canLearn([246,248,246,248]))
precondition(RetrievalPolicy.canLearn([250,255,252,254]))
print("Retrieval checks passed")

let votes = RetrievalPolicy.originalEvidence([0.2, 0.7, 0.9, 0.8, 0.5])
precondition(votes.peak == 0.9 && abs(votes.support - 0.8) < 1e-8)
precondition(RetrievalPolicy.originalEvidence([]).support == 0)
precondition(RetrievalPolicy.learningBoost(visual: 0.8, evidence: 0.6) == 0.8)
precondition(abs(RetrievalPolicy.learningBoost(visual: 0.4, evidence: 1) - 0.49) < 1e-8)
precondition(abs(RetrievalPolicy.fusedScore(original: 0.9, coarse: 0.7, dense: nil) - 0.785) < 1e-8)
precondition(abs(RetrievalPolicy.fusedScore(original: 0.9, coarse: 0.7, dense: 0.6) - 0.77) < 1e-8)
let pool = RetrievalPolicy.pool(original: Array(0..<100), coarse: Array(50..<150),
                                fine: Array(150..<200), base: Array(200..<230))
precondition(pool.count == 125 && pool.contains(214) && !pool.contains(215))
func makeRow(_ i: Int) -> [Float] {
    var row = [Float](repeating: 0, count: 384)
    row[i % 384] = 0.6
    row[(i * 7 + 3) % 384] = 0.8
    return row
}
let bank = (0..<256).flatMap { makeRow($0) }
let stored = bank.withUnsafeBufferPointer { Data(buffer: $0) as NSData }
for count in [1, 98, 128] {
    let q = (0..<count).map { makeRow($0 * 3) }
    let slow = DenseMatch.similarity(queryPatches: q, designTiles: bank)
    let fast = DenseMatch.normalized(query: q.flatMap { $0 }, design: stored)
    precondition(abs(slow - fast) < 0.00001)
}
precondition(DenseMatch.normalized(query: [], design: stored) == 0)
precondition(DenseMatch.normalized(query: makeRow(0), design: NSData()) == 0)
print("Dual-view retrieval and accelerated dense tests passed")
