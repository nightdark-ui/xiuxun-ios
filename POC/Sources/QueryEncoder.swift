import Foundation

/// Per-result learning input. Never retain dense patch tensors on a result page.
struct LearningInput {
    let clsRows: [[Float]]
    let tileRows: [[Float]]
}


/// 查询特征（与 PC/安卓同结构）
struct QueryFeatures {
    /// 每个旋转角度 × 每个尺度的一行 CLS（384 维）
    var clsRows: [[Float]]
    /// 每个旋转角度 × 9 块的 tile 特征（384 维）
    var tileRows: [[Float]]
    /// 第一个尺度（fraction 1.0）的 patch token，每行 384，供 dense 匹配
    var patchRows: [[Float]] = []
    var label: String
    var fromCache: Bool = false
    var learningRows: [Int] = []
}

/// 搜索选项
struct SearchOptions {
    var rotationEnabled = true
    var mirrorEnabled = false        // 镜像快速模式（默认关）
    var fastMode = false             // 快速模式：4 角度
    var deepReview = false           // 深度复核：候选更宽 + base 336
    var resultCount = 30
    var baseInputSize = 336
    var sensitivity = 1.0
    var selectedLibraries: Set<String> = []
    var autoCrop: Bool = true
    /// 循环花型增强（实验，默认关）
    var allowRepeat: Bool = false
    var localFirst: Bool = false
    /// 0=极速（1 个角度、跳过 base 精排与 SIFT） 1=标准（4 角度、base 20） 2=完整（8 角度、base 60）
    var speed: Int = 2
    /// 0 精准 / 1 均衡 / 2 宽松
    var strictness: Int = 1
    /// 诊断：指定款号，搜索后在备注里输出它的排名与分数
    var diagnosticCode: String = ""
    var codeFrom: String = ""
    var codeTo: String = ""
}

/// 查询编码器：CLS（10 尺度）+ tile（3×3），含完整特征的进程内缓存
final class QueryEncoder {
    private let small: DinoEncoder
    private var baseEncoders: [Int: DinoEncoder] = [:]
    private let threads: Int

    init(threads: Int) throws {
        self.threads = threads
        small = try DinoEncoder(variant: .small, inputSize: 224, threads: threads)
    }

    var smallLoadMs: Double { small.loadMs }

    /// 内存查询缓存（含 patchRows，App 重启即清空，不落盘）
    private static var memoryCache: [String: QueryFeatures] = [:]
    private static var memoryOrder: [String] = []
    private static let memoryLock = NSLock()

    private static func memoryGet(_ key: String) -> QueryFeatures? {
        memoryLock.lock()
        defer { memoryLock.unlock() }
        return memoryCache[key]
    }

    private static func memoryPut(_ key: String, _ features: QueryFeatures) {
        memoryLock.lock()
        defer { memoryLock.unlock() }
        memoryCache[key] = features
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
        while memoryOrder.count > 2, let oldest = memoryOrder.first {
            memoryOrder.removeFirst()
            memoryCache.removeValue(forKey: oldest)
        }
    }

    /// 编码一张查询图（内部按 8 旋转 × 10 尺度 + 9 tile 批量推理）
    func encode(
        enhancedGray image: PilImaging.GrayImage,
        options: SearchOptions
    ) throws -> QueryFeatures {
        var base = image
        if options.autoCrop {
            base = ImageOps.autoCropSubject(image)
        }

        let angles = RetrievalPolicy.angles(rotation: options.rotationEnabled,
                                            speed: options.speed, fast: options.fastMode)
        let key = RetrievalPolicy.key(pixels: base.pixels, width: base.width,
                                      height: base.height, angles: angles,
                                      mirror: options.mirrorEnabled, repeating: options.allowRepeat)
        if var cached = Self.memoryGet(key) {
            cached.fromCache = true
            return cached
        }

        var variants: [(label: String, image: PilImaging.GrayImage)] = []
        for angle in angles {
            variants.append(("rot\(angle)", ImageOps.rotate(base, degrees: angle)))
        }
        if options.mirrorEnabled {
            let mirrored = ImageOps.mirror(base)
            for angle in angles {
                variants.append(("mir\(angle)", ImageOps.rotate(mirrored, degrees: angle)))
            }
        }
        // 边条变体：上下左右四条 34% 的条带（PC 的 border strip 思路）
        var borderStrips: [(String, PilImaging.GrayImage)] = []
        let stripFraction = 0.34
        borderStrips.append(("strip-top", ImageOps.cropBand(base, fraction: stripFraction, side: .top)))
        borderStrips.append(("strip-bottom", ImageOps.cropBand(base, fraction: stripFraction, side: .bottom)))
        borderStrips.append(("strip-left", ImageOps.cropBand(base, fraction: stripFraction, side: .left)))
        borderStrips.append(("strip-right", ImageOps.cropBand(base, fraction: stripFraction, side: .right)))

        // 循环花型增强：追加若干"重复单元"变体（只提供 CLS）
        var repeatVariants: [PilImaging.GrayImage] = []
        if options.allowRepeat {
            repeatVariants = RepeatVariants.variants(base)
        }

        var clsRows: [[Float]] = []
        var tileRows: [[Float]] = []
        var patchRows: [[Float]] = []

        var learningRows: [Int] = []
        func inputs(_ gray: PilImaging.GrayImage) -> [(tensor: [Float], usable: Bool)] {
            DinoEncoder.queryFractions.map { fraction in
                let crop = PilImaging.centerCrop(gray, fraction: fraction)
                let image = PilImaging.resizeBicubic(crop, width: 224, height: 224)
                return (PilImaging.toTensor(image), RetrievalPolicy.canLearn(image.pixels))
            }
        }
        for variant in variants {
            // 10 个尺度一批
            let crops = inputs(variant.image)
            let encoded = try small.encode(batch: crops.map { $0.tensor })
            for (index, item) in encoded.enumerated() {
                guard let first = item.first else { continue }
                if crops[index].usable { learningRows.append(clsRows.count) }
                clsRows.append(normalize(first.cls))
                // 只保留第一个尺度（fraction 1.0）的 patch，用于 dense 匹配
                if index == 0, !first.patches.isEmpty {
                    var rows: [[Float]] = []
                    let rowCount = first.patches.count / 384
                    rows.reserveCapacity(rowCount)
                    for r in 0..<rowCount {
                        let start = r * 384
                        rows.append(normalize(Array(first.patches[start..<(start + 384)])))
                    }
                    patchRows.append(contentsOf: rows)
                }
            }

            // PC 的 9 个 tile（位置表 × 0.34）
            let tileTensors = ImageOps.prepareTiles(variant.image, size: 224)
            if !tileTensors.isEmpty {
                let tileEncoded = try small.encode(batch: tileTensors)
                for item in tileEncoded {
                    if let first = item.first {
                        tileRows.append(normalize(first.cls))
                    }
                }
            }
        }

        for variant in borderStrips.map({ $0.1 }) + repeatVariants {
            let crops = inputs(variant)
            if let encoded = try? small.encode(batch: crops.map { $0.tensor }) {
                for (index, item) in encoded.enumerated() {
                    if let first = item.first {
                        if crops[index].usable { learningRows.append(clsRows.count) }
                        clsRows.append(normalize(first.cls))
                    }
                }
            }
        }

        var features = QueryFeatures(clsRows: clsRows, tileRows: tileRows, label: "查询特征")
        features.patchRows = patchRows
        features.learningRows = learningRows
        Self.memoryPut(key, features)
        return features
    }

    // The existing gallery contains five centre crops of the unpadded source.
    // Reuse only the unprojected CLS rows when the same photo is escalated.
    private var originalCache: (key: String, rows: [[Float]])?

    func originalRows(_ image: PilImaging.GrayImage) throws -> [[Float]] {
        guard min(image.width, image.height) >= 32 else { return [] }
        let key = RetrievalPolicy.key(pixels: image.pixels, width: image.width,
                                      height: image.height, angles: [0], mirror: false, repeating: false)
        if let cached = originalCache, cached.key == key { return cached.rows }
        let tensors = DinoEncoder.designFractions.map {
            ImageOps.prepareTensor(image, fraction: $0, size: 224)
        }
        let rows = try small.encode(batch: tensors).compactMap { $0.first?.cls }
        guard rows.count == tensors.count,
              rows.allSatisfy({ $0.count == DinoEncoder.dim && $0.allSatisfy({ $0.isFinite }) })
        else { return [] }
        let normalized = rows.map { normalize($0) }
        originalCache = (key, normalized)
        return normalized
    }

    /// 给候选设计图算 patch token（PC 的 dense 就是实时算这个）
    func designPatches(
        _ image: PilImaging.GrayImage,
        fraction: Double = 1.0
    ) throws -> [[Float]] {
        let tensor = ImageOps.prepareTensor(image, fraction: fraction, size: 224)
        let encoded = try small.encodeOne(tensor)
        var rows: [[Float]] = []
        let rowCount = encoded.patches.count / 384
        rows.reserveCapacity(rowCount)
        for r in 0..<rowCount {
            let start = r * 384
            rows.append(normalize(Array(encoded.patches[start..<(start + 384)])))
        }
        return rows
    }

    /// base 重排用的查询向量（768 维）。size 决定 224（普通）还是 336（深度复核）。
    func encodeBase(
        enhancedGray image: PilImaging.GrayImage,
        size: Int
    ) throws -> [Float] {
        let encoder = try baseEncoder(size: size)
        let tensor = ImageOps.prepareTensor(image, fraction: 1.0, size: size)
        let encoded = try encoder.encode(batch: [tensor])
        guard let first = encoded.first?.first else { return [] }
        return normalize(first.cls)
    }

    /// base 编码器按尺寸复用（224 与 336 各一个，避免每次重建 session）
    private func baseEncoder(size: Int) throws -> DinoEncoder {
        if let existing = baseEncoders[size] { return existing }
        let encoder = try DinoEncoder(variant: .base, inputSize: size, threads: threads)
        baseEncoders[size] = encoder
        return encoder
    }

    // MARK: - 工具

    private func normalize(_ values: [Float]) -> [Float] {
        var result = values
        var norm: Double = 0
        for v in result { norm += Double(v) * Double(v) }
        norm = sqrt(norm)
        if norm > 1e-9 {
            for i in 0..<result.count { result[i] = Float(Double(result[i]) / norm) }
        }
        return result
    }
}
