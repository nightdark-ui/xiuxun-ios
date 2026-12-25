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
}
