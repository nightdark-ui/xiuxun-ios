import Foundation

/// 读取 heavy.bin 里候选款的重特征（tiles5 + 全局描述子），只读需要的部分。
///
/// 安卓/PC 的记录布局（小端 float32）：
///   tiles5[25 × 384]
///   edge[6400]                  （80×80 边缘图）
///   fm[256]  lbp[20]  ori[14]  radial[28]  hu[7]  stats[4]
///   siftCount:int32
///   kp[siftCount × 5]  desc[siftCount × 128]   ← iOS 暂不读
final class HeavyStore {
    static let tileRows = 25
    static let dim = 384
    /// edge 在文件里是 160×160 uint8 = 25,600 字节，
    /// 占 6400 个 float 的存储位置（偏移计算不变）
    static let edgeBytes = 160 * 160
    static let edgeSize = 6400   // 仅用于偏移：edgeBytes / 4
    static let fmCount = 256
    static let lbpCount = 20
    static let oriCount = 14
    static let radialCount = 28
    static let huCount = 7
    static let statsCount = 4

    /// 固定头部（不含 SIFT）
    static let headerFloats = tileRows * dim + edgeSize
        + fmCount + lbpCount + oriCount + radialCount + huCount + statsCount

    struct DesignFeatures {
        var tiles5: [Float]
        var edge: [Float]
        var fm: [Float]
        var lbp: [Float]
        var ori: [Float]
        var radial: [Float]
        var hu: [Float]
        var stats: [Float]
        var siftKeypoints: [Float] = []
        var siftDescriptors: [Float] = []
    }

    private let data: Data
    private var cache: [Int: DesignFeatures] = [:]
    private let lock = NSLock()

    init?(root: URL) {
        let url = root.appendingPathComponent("heavy.bin")
        guard let mapped = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        data = mapped
    }

    var byteSize: Int { data.count }

    /// 读取某个设计的重特征（按 heavyOffset）
    // MARK: - 局部向量预加载（tiles5：每款 25×384）

    /// 展平的 tiles5：count × 25 × 384 个 Float（约 133 MB）
    private var tiles5Flat: [Float]?
    private var tiles5Order: [Int64] = []
    private var tiles5Lock = NSLock()

    /// 预加载所有款的 25 个局部向量（只做一次）
    @discardableResult
    func preloadTiles5(offsets: [Int64]) -> Bool {
        tiles5Lock.lock()
        defer { tiles5Lock.unlock() }
        if tiles5Flat != nil { return true }

        let rows = Self.tileRows
        let dim = Self.dim
        let perDesign = rows * dim
        var flat = [Float](repeating: 0, count: offsets.count * perDesign)

        let bytesPerDesign = perDesign * 4
        flat.withUnsafeMutableBufferPointer { out in
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: Float.self) else { return }
                for (index, offset) in offsets.enumerated() {
                    guard offset >= 0, offset % 4 == 0, offset <= Int64(data.count - bytesPerDesign) else { continue }
                    let src = base.advanced(by: Int(offset) / 4)
                    let dst = out.baseAddress!.advanced(by: index * perDesign)
                    dst.update(from: src, count: perDesign)
                }
            }
        }

        tiles5Flat = flat
        tiles5Order = offsets
        return true
    }

    /// 读取预加载的某款局部向量（未预加载返回 nil）
    func preloadedTiles5(at index: Int) -> [Float]? {
        tiles5Lock.lock()
        defer { tiles5Lock.unlock() }
        guard let flat = tiles5Flat, index >= 0, index < tiles5Order.count else { return nil }
        let perDesign = Self.tileRows * Self.dim
        let start = index * perDesign
        guard start + perDesign <= flat.count else { return nil }
        return Array(flat[start..<(start + perDesign)])
    }

    /// 直接给出指针区间，避免拷贝（内部使用）
    func withPreloadedTiles5<R>(_ body: (UnsafeBufferPointer<Float>, Int) -> R) -> R? {
        tiles5Lock.lock()
        defer { tiles5Lock.unlock() }
        guard let flat = tiles5Flat else { return nil }
        let perDesign = Self.tileRows * Self.dim
        return flat.withUnsafeBufferPointer { buffer in
            body(buffer, perDesign)
        }
    }

    /// 展平数组（COW 引用，不复制内存）
    var tiles5FlatCopy: [Float]? {
        tiles5Lock.lock()
        defer { tiles5Lock.unlock() }
        return tiles5Flat
    }

    var hasPreloadedTiles5: Bool {
        tiles5Lock.lock()
        defer { tiles5Lock.unlock() }
        return tiles5Flat != nil
    }

    func features(at offset: Int64) -> DesignFeatures? {
        let key = Int(offset)
        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let headerBytes = Self.headerFloats * 4
        guard offset >= 0, offset % 4 == 0, offset <= Int64(data.count - headerBytes) else { return nil }

        var result = DesignFeatures(
            tiles5: [], edge: [], fm: [], lbp: [], ori: [], radial: [], hu: [], stats: []
        )
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let floats = base.advanced(by: Int(offset)).assumingMemoryBound(to: Float.self)
            var cursor = 0
            func take(_ count: Int) -> [Float] {
                let slice = Array(UnsafeBufferPointer(start: floats + cursor, count: count))
                cursor += count
                return slice
            }
            result.tiles5 = take(Self.tileRows * Self.dim)
            // edge：25600 字节 uint8 → Float（0…255）
            let edgeByteOffset = Int(offset) + Self.tileRows * Self.dim * 4
            if edgeByteOffset + Self.edgeBytes <= data.count {
                data.withUnsafeBytes { raw in
                    guard let ptr = raw.baseAddress?.advanced(by: edgeByteOffset) else { return }
                    let bytes = ptr.assumingMemoryBound(to: UInt8.self)
                    var values = [Float](repeating: 0, count: Self.edgeBytes)
                    for i in 0..<Self.edgeBytes { values[i] = Float(bytes[i]) }
                    result.edge = values
                }
            }
            cursor += Self.edgeSize   // 跳过 6400 个 float 位置（=25600 字节）
            result.fm = take(Self.fmCount)
            result.lbp = take(Self.lbpCount)
            result.ori = take(Self.oriCount)
            result.radial = take(Self.radialCount)
            result.hu = take(Self.huCount)
            result.stats = take(Self.statsCount)

            // SIFT：siftCount(int32) + kp[count×5] + desc[count×128]
            let siftCountOffset = Int(offset) + Self.headerFloats * 4
            if siftCountOffset + 4 <= data.count {
                let count = Int(data.withUnsafeBytes { raw -> Int32 in
                    raw.baseAddress!.advanced(by: siftCountOffset).assumingMemoryBound(to: Int32.self).pointee
                })
                if count > 0, count < 20000 {
                    let valueStart = siftCountOffset + 4
                    let kpBytes = count * 5 * 4
                    let descBytes = count * 128 * 4
                    if valueStart + kpBytes + descBytes <= data.count {
                        data.withUnsafeBytes { raw in
                            guard let fbase = raw.baseAddress else { return }
                            let kpPointer = fbase.advanced(by: valueStart).assumingMemoryBound(to: Float.self)
                            result.siftKeypoints = Array(UnsafeBufferPointer(start: kpPointer, count: count * 5))
                            let descPointer = fbase.advanced(by: valueStart + kpBytes).assumingMemoryBound(to: Float.self)
                            result.siftDescriptors = Array(UnsafeBufferPointer(start: descPointer, count: count * 128))
                        }
                    }
                }
            }
        }

        lock.lock()
        if cache.count > 160 { cache.removeAll() }
        cache[key] = result
        lock.unlock()
        return result
    }
}

/// PC 的 dense 局部匹配（`ai_features.dense_similarity` 的 Swift 版）
enum DenseMatch {
    /// - Parameters:
    ///   - queryPatches: 查询图的 patch token（每行 384，已 L2 归一化）
    ///   - designTiles: 图库款的 tiles5（25 行 × 384，已归一化）
    /// - Returns: 0…1，`0.70 × max_mean + 0.30 × mutual_mean`
    static func similarity(queryPatches: [[Float]], designTiles: [Float]) -> Double {
        let queryCount = queryPatches.count
        let designCount = designTiles.count / 384
        guard queryCount > 0, designCount > 0 else { return 0 }

        // bestDesign[i] = argmax_j cosine(q_i, d_j)，bestValues[i] = 该最大相似度
        var bestDesign = [Int](repeating: 0, count: queryCount)
        var bestValues = [Double](repeating: 0, count: queryCount)
        // bestQuery[j] = argmax_i cosine(q_i, d_j)
        var bestQuery = [Int](repeating: -1, count: designCount)
        var bestQueryValue = [Double](repeating: -1, count: designCount)

        for i in 0..<queryCount {
            let q = queryPatches[i]
            for j in 0..<designCount {
                let cosine = dot(q, designTiles, j * 384)
                if cosine > bestValues[i] {
                    bestValues[i] = cosine
                    bestDesign[i] = j
                }
                if cosine > bestQueryValue[j] {
                    bestQueryValue[j] = cosine
                    bestQuery[j] = i
                }
            }
        }

        var mutualSum = 0.0
        var mutualCount = 0
        for i in 0..<queryCount where bestQuery[bestDesign[i]] == i {
            mutualSum += bestValues[i]
            mutualCount += 1
        }
        let mutualMean = mutualCount > 0 ? mutualSum / Double(mutualCount) : 0
        let maxMean = bestValues.reduce(0, +) / Double(queryCount)
        return min(1.0, max(0.0, 0.70 * maxMean + 0.30 * mutualMean))
    }

    static let DesignTileRows = 25

    private static func dot(_ query: [Float], _ tiles: [Float], _ offset: Int) -> Double {
        var dot = 0.0, na = 0.0, nb = 0.0
        let count = min(384, query.count)
        for i in 0..<count {
            let x = Double(query[i])
            let y = Double(tiles[offset + i])
            dot += x * y
            na += x * x
            nb += y * y
        }
        guard na > 0, nb > 0 else { return 0 }
        return dot / (sqrt(na) * sqrt(nb))
    }
}
