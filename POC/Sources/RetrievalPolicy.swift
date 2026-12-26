import Foundation
import CryptoKit

enum RetrievalPolicy {
    static func angles(rotation: Bool, speed: Int, fast: Bool) -> [Int] {
        guard rotation, speed != 0 else { return [0] }
        if speed == 1 || fast { return [0, 90, 180, 270] }
        return Array(stride(from: 0, to: 360, by: 45))
    }

    // Key the actual input and variant plan, including the automatic second pass.
    static func key(pixels: [UInt8], width: Int, height: Int, angles: [Int],
                    mirror: Bool, repeating: Bool) -> String {
        var hash = SHA256()
        hash.update(data: Data("s14-v2|\(width)x\(height)|\(angles)|\(mirror)|\(repeating)|".utf8))
        hash.update(data: Data(pixels))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // Test only the crop fed to the model. Do not use a global brightness cutoff.
    static func canLearn(_ pixels: [UInt8]) -> Bool {
        guard !pixels.isEmpty else { return false }
        var sum: Int64 = 0, squares: Int64 = 0
        for pixel in pixels {
            let x = Int64(pixel)
            sum += x
            squares += x * x
        }
        let n = Double(pixels.count)
        return Double(squares) * n - Double(sum) * Double(sum) >= n * n
    }

    // Query scale maxima are pooled separately for coverage and peak similarity.
    static func originalEvidence(_ maxima: [Double]) -> (peak: Double, support: Double) {
        let top = maxima.sorted(by: >).prefix(3)
        guard let peak = top.first else { return (0, 0) }
        return (peak, top.reduce(0, +) / Double(top.count))
    }

    static func fusedScore(original: Double, coarse: Double, dense: Double?) -> Double {
        let visual = (original + coarse) * 0.5
        guard let dense else { return max(0, visual - 0.015) }
        return 0.85 * visual + 0.15 * dense
    }

    static func learningBoost(visual: Double, evidence: Double) -> Double {
        visual + 0.15 * max(0, evidence - visual)
    }

    static func pool(original: [Int], coarse: [Int], fine: [Int], base: [Int]) -> Set<Int> {
        var chosen = Set(original.prefix(60))
        chosen.formUnion(coarse.prefix(35))
        chosen.formUnion(fine.prefix(25))
        chosen.formUnion(base.prefix(15))
        return chosen
    }
}
