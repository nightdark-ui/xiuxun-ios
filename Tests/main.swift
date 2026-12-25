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
