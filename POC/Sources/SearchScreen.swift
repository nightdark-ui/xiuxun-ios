import SwiftUI
import PhotosUI
import UIKit

/// 系统相册/相机选择器
struct ImagePicker: UIViewControllerRepresentable {
    var sourceType: UIImagePickerController.SourceType = .photoLibrary
    var onPick: (UIImage) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = sourceType
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: ImagePicker
        init(_ parent: ImagePicker) { self.parent = parent }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage { parent.onPick(image) }
            picker.dismiss(animated: true)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
        }
    }
}

/// 搜索状态
final class SearchModel: ObservableObject {
    @Published var busy = false
    @Published var progressText = ""
    @Published var progressValue: Double = 0
    @Published var interrupted = false
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    @Published var elapsed: Double = 0
    /// 上次搜索用时（秒），用于估算本次进度；首次默认 32 秒
    var estimatedSeconds: Double {
        get { UserDefaults.standard.double(forKey: "perf.estimatedSeconds") }
        set { UserDefaults.standard.set(newValue, forKey: "perf.estimatedSeconds") }
    }
    private var ticker: Timer?

    /// 结束后台任务并恢复自动锁屏
    func endBackground() {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        if bgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }
    }

    func startTicker() {
        stopTicker()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.elapsed += 0.1
            let estimate = max(6, self.estimatedSeconds > 0 ? self.estimatedSeconds : 32)
            // 线性推进，最多到 96%，剩下 4% 留给收尾
            self.progressValue = min(0.96, self.elapsed / estimate)
        }
    }

    func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }
    @Published var hits: [SearchHit] = []
    @Published var timings: SearchTimings?
    @Published var note = ""
    @Published var errorText = ""
    @Published var queryThumb: UIImage?
    @Published var lastStep: String = ProbeTrace.last

    var options: SearchOptions { AppSettings.shared.makeOptions() }

    private var cancelRequested = false
    private var encoder: QueryEncoder?
    private var search: GallerySearch?
    private var packageIdentity: UUID?
    private(set) var learningInput: LearningInput?
    private(set) var lastCrop = true

    func cancel() {
        cancelRequested = true
        progressText = "正在取消…"
    }

    func prepare(package: GalleryPackage) {
        if search == nil || packageIdentity != package.generation {
            search = GallerySearch(package: package)
            packageIdentity = package.generation
        }
    }

    func run(image: UIImage, package: GalleryPackage, autoCrop: Bool? = nil, deep: Bool = false) {
        guard !busy else { return }
        let requestStart = ProcessInfo.processInfo.systemUptime
        var snapshot = options
        snapshot.autoCrop = autoCrop ?? lastCrop
        if deep {
            snapshot.deepReview = true
            snapshot.speed = 2
            snapshot.resultCount = 100
        }
        lastCrop = snapshot.autoCrop
        let request = snapshot
        let autoEscalate = UserDefaults.standard.object(forKey: "set.autoEscalate") as? Bool ?? true
        let coarseBoost = AppSettings.shared.coarseBoost
        LearningStore.shared.loadBundled()
        let learningSnapshot = LearningStore.shared.samples
        learningInput = nil
        busy = true
        cancelRequested = false
        errorText = ""
        hits = []
        timings = nil
        note = ""
        progressText = "准备中…"
        progressValue = 0
        elapsed = 0
        interrupted = false

        // 搜索期间屏幕常亮（避免自动锁屏中断）
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }
        // 切到后台时向系统申请约 30 秒的宽限期
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "xiuxun-search") { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                if self.busy {
                    self.interrupted = true
                    self.progressText = "搜索被系统中断"
                }
                self.endBackground()
            }
        }
        queryThumb = image
        lastStep = ""
        ProbeTrace.clear()
        ProbeTrace.mark(.start)
        prepare(package: package)

        startTicker()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("query-\(UUID().uuidString).jpg")
                guard let data = image.jpegData(compressionQuality: 0.95) else {
                    throw InstallError.verify("图片编码失败")
                }
                try data.write(to: tempURL)
                defer { try? FileManager.default.removeItem(at: tempURL) }

                ProbeTrace.mark(.gray)
                self.update("预处理…")
                let enhanced = try ImageOps.loadEnhancedGray(from: tempURL)

                let preprocessMs = (ProcessInfo.processInfo.systemUptime - requestStart) * 1000
                ProbeTrace.mark(.loadSession)
                let encoder = try self.getEncoder()
                guard let search = self.search else { throw InstallError.verify("搜索器未就绪") }

                ProbeTrace.mark(.runModel)
                var outcome = try search.search(
                    enhancedGray: enhanced,
                    options: request,
                    encoder: encoder,
                    learningSnapshot: learningSnapshot,
                    coarseBoost: coarseBoost,
                    progress: { text in self.update(text) },
                    shouldCancel: { self.cancelRequested },
                    queryImage: image,
                    candidateImage: { design in
                        let url = package.thumbURL(for: design)
                        guard let data = try? Data(contentsOf: url) else { return nil }
                        return UIImage(data: data)
                    }
                )

                // 低分自动补角度：极速档结果不够有把握时，用完整档重搜一次
                let topScore = (outcome.hits.first?.score ?? 0) * 100.0
                if autoEscalate, request.speed == 0, topScore < 70.0, !outcome.hits.isEmpty {
                    self.update("把握不足（最佳 \(Int(topScore)) 分），自动补角度重搜…")
                    var detailed = request
                    detailed.speed = 2
                    let second = try search.search(
                        enhancedGray: enhanced,
                        options: detailed,
                        encoder: encoder,
                        learningSnapshot: learningSnapshot,
                        coarseBoost: coarseBoost,
                        progress: { text in self.update("补角度：" + text) },
                        shouldCancel: { self.cancelRequested },
                        queryImage: image,
                        candidateImage: { design in
                            let url = package.thumbURL(for: design)
                            guard let data = try? Data(contentsOf: url) else { return nil }
                            return UIImage(data: data)
                        }
                    )
                    if (second.hits.first?.score ?? 0) > (outcome.hits.first?.score ?? 0) {
                        outcome = second
                    }
                }

                outcome.timings.preprocessMs = preprocessMs
                outcome.timings.totalMs = (ProcessInfo.processInfo.systemUptime - requestStart) * 1000
                let finished = outcome
                DispatchQueue.main.async {
                    self.learningInput = finished.learningInput
                    self.hits = finished.hits
                    self.timings = finished.timings
                    self.note = finished.note
                    self.progressValue = 1.0
            self.stopTicker()
            self.endBackground()
            self.busy = false
                    self.progressText = ""
                    self.queryThumb = image
                    self.lastStep = ""
                    ProbeTrace.clear()
                }
            } catch {
                DispatchQueue.main.async {
                    self.progressValue = 1.0
            self.stopTicker()
            self.endBackground()
            self.busy = false
                    self.progressText = ""
                    if case InstallError.cancelled = error {
                        self.note = "已取消搜索"
                    } else {
                        self.errorText = error.localizedDescription
                        self.lastStep = ProbeTrace.last
                    }
                }
            }
        }
    }

    private func update(_ text: String) {
        DispatchQueue.main.async { self.progressText = text }
        let stages: [(String, Double)] = [
            ("准备", 0.05), ("预处理", 0.10), ("编码", 0.15), ("特征", 0.45),
            ("召回", 0.60), ("局部", 0.72), ("精排", 0.82), ("比对", 0.90), ("整理", 0.97),
        ]
        var value = progressValue
        for (key, v) in stages where text.contains(key) { value = max(value, v) }
        progressValue = min(0.99, value)
    }

    private func getEncoder() throws -> QueryEncoder {
        if let encoder = encoder { return encoder }
        let created = try QueryEncoder(threads: DeviceInfo.savedBestThreads)
        encoder = created
        return created
    }
}

/// 搜索页（结构对齐安卓 AiSearchScreen）
struct SearchView: View {
    @ObservedObject var app: AppState
    @StateObject private var model = SearchModel()
    @ObservedObject private var settings = AppSettings.shared

    @State private var showPicker = false
    @State private var showCamera = false
    @State private var cropImage: UIImage?
    @State private var detail: SearchHit?
    @State private var detailInput: LearningInput?
    @State private var detailImage: UIImage?
    @State private var showScope = false

    /// 自适应列数：iPhone 2 列，iPad 更宽时自动 3–4 列
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: 160, maximum: 260), spacing: 10)]
    }

    private var resultOptions: [String] { ["30", "40", "60"] }
    private var resultIndex: Int {
        get { resultOptions.firstIndex(of: "\(settings.resultCount)") ?? 0 }
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(spacing: 12) {
                BrandHeader()
                heroCard
                queryCard
                Button {
                    showMultiPicker = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.square.on.square")
                            .font(.system(size: 13, weight: .semibold))
                        Text("添加图片（最多 3 张，可分别框选）")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(UI.orange.opacity(0.10))
                    .foregroundColor(UI.orange)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.busy || batchRunning)

                if !pendingBatch.isEmpty {
                    AppCard {
                        HStack {
                            Text("待搜索 \(pendingBatch.count) 张")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Button("清空") { pendingBatch = [] }
                                .font(.system(size: 12))
                                .foregroundColor(UI.textSecondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(Array(pendingBatch.enumerated()), id: \.offset) { index, image in
                                    VStack(spacing: 3) {
                                        ZStack(alignment: .topTrailing) {
                                            Button {
                                                cropBatchIndex = index
                                            } label: {
                                                Image(uiImage: image)
                                                    .resizable()
                                                    .scaledToFill()
                                                    .frame(width: 88, height: 88)
                                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                            .stroke(croppedIndices.contains(index) ? UI.orange : Color.clear,
                                                                    lineWidth: 2)
                                                    )
                                            }
                                            .buttonStyle(.plain)

                                            Button {
                                                pendingBatch.remove(at: index)
                                                croppedIndices = Set(croppedIndices.compactMap { i -> Int? in
                                                    i == index ? nil : (i > index ? i - 1 : i)
                                                })
                                            } label: {
                                                Image(systemName: "xmark.circle.fill")
                                                    .font(.system(size: 18))
                                                    .foregroundColor(.black.opacity(0.55))
                                            }
                                            .buttonStyle(.plain)
                                            .padding(4)
                                        }
                                        Text(croppedIndices.contains(index) ? "已框选" : "点此框选")
                                            .font(.system(size: 10))
                                            .foregroundColor(croppedIndices.contains(index) ? UI.orange : UI.textSecondary)
                                    }
                                }
                            }
                        }
                    }
                }

                startButton
                scopeCard
                codeRangeCard
                if model.busy { progressCard }
                if !model.errorText.isEmpty { errorCard }
                if model.interrupted, !model.busy {
                    AppCard {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(UI.orange)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("搜索被系统中断")
                                    .font(.system(size: 14, weight: .semibold))
                                Text("切到后台太久会被 iOS 挂起，点右侧重新搜索")
                                    .font(.system(size: 11))
                                    .foregroundColor(UI.textSecondary)
                            }
                            Spacer()
                            Button("重搜") {
                                if let img = model.queryThumb, let pkg = app.package {
                                    model.run(image: img, package: pkg)
                                }
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(UI.orange)
                        }
                    }
                }
                if batchMode && (batchRunning || !batchPages.isEmpty) {
                    batchPager
                } else if !batchMode, !model.hits.isEmpty {
                    manualCard
                }
                if !batchMode, let timings = model.timings {
                    LazyVStack(spacing: 12, pinnedViews: [.sectionHeaders]) {
                        // 结果区锚点：搜索完成后滚动到这里
                        Section {
                            resultGrid
                            if !batchMode, !model.hits.isEmpty { deepReviewAgain }
                        } header: {
                            resultHeader(timings)
                                .padding(.vertical, 6)
                                .background(UI.pageBackground)
                        }
                    }
                    .id("resultsAnchor")
                } else if !batchMode {
                    resultGrid
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 24)
            .onChange(of: model.busy) { busy in
                guard !busy, !model.hits.isEmpty else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo("resultsAnchor", anchor: .top)
                    }
                }
            }
            .id("resultsTop")
        }
        .background(UI.pageBackground.ignoresSafeArea())
        .overlay(Group {
            if model.busy && !(batchRunning && !batchPages.isEmpty) { searchOverlay }
        })
        .animation(.easeInOut(duration: 0.2), value: model.busy)
        .sheet(isPresented: $showPicker) {
            ImagePicker(sourceType: .photoLibrary) { cropImage = $0 }
        }
        .sheet(isPresented: $showMultiPicker) {
            MultiImagePicker(limit: 3) { images in
                showMultiPicker = false
                if !images.isEmpty { croppedIndices = []; pendingBatch = Array(images.prefix(3)) }
            }
        }
        .sheet(item: Binding(
            get: { cropBatchIndex.map { BatchCropTarget(index: $0) } },
            set: { cropBatchIndex = $0?.index }
        )) { target in
            if target.index < pendingBatch.count {
                CropScreen(image: pendingBatch[target.index]) { picked, didCrop in
                    if target.index < pendingBatch.count {
                        pendingBatch[target.index] = picked
                        if didCrop { croppedIndices.insert(target.index) } else { croppedIndices.remove(target.index) }
                    }
                    cropBatchIndex = nil
                }
            }
        }
        .sheet(isPresented: $showCamera) {
            CameraView { image in
                cropImage = image
                showCamera = false
            }
        }
        .sheet(isPresented: Binding(
            get: { cropImage != nil },
            set: { if !$0 { cropImage = nil } }
        )) {
            if let image = cropImage {
                CropScreen(image: image) { picked, cropped in
                    pendingImage = picked
                    pendingCropped = cropped
                    cropImage = nil
                }
            }
        }
        .sheet(isPresented: $showScope) {
            ScopeSheet(app: app)
        }
        .sheet(isPresented: Binding(
            get: { detail != nil },
            set: { if !$0 { detail = nil } }
        )) {
            if let hit = detail {
                ResultDetail(hit: hit, package: app.package, queryImage: detailImage, learningInput: detailInput, rank: detailRank)
            }
        }
        }
    }

    // MARK: - 卡片


    /// 搜索中的全屏进度弹窗
    private var searchOverlay: some View {
        ZStack {
            Color.black.opacity(0.28).ignoresSafeArea()

            VStack(spacing: 14) {
                ProgressView(value: model.progressValue)
                    .progressViewStyle(.linear)
                    .tint(UI.orange)
                    .frame(width: 200)

                Text(model.progressText.isEmpty ? "正在搜索…" : model.progressText)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(UI.textPrimary)

                Text("\(Int(model.progressValue * 100))% · 已用 \(String(format: "%.1f", model.elapsed)) 秒")
                    .font(.system(size: 11))
                    .foregroundColor(UI.textSecondary)

                Button {
                    model.cancel()
                } label: {
                    Text("取消搜索")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 20).padding(.vertical, 9)
                        .background(UI.orange.opacity(0.14))
                        .foregroundColor(UI.orange)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(26)
            .frame(width: 260)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 20, y: 8)
        }
        .transition(.opacity)
    }

    private var heroCard: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text("—— PICSEEK / 花型检索")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(UI.orange)
                Text("PicSeek，AI搜图。")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(UI.textPrimary)
                Text("上传客户来图，秒找对应花型")
                    .font(.system(size: 12))
                    .foregroundColor(UI.textSecondary)
            }
            Spacer()
            Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: 34))
                .foregroundColor(UI.orange.opacity(0.85))
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(
                colors: [UI.orange.opacity(0.16), UI.orange.opacity(0.04)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: UI.radius, style: .continuous))
    }

    /// 单图 / 多图共用同一个开始按钮
    private var startButton: some View {
        let batchCount = pendingBatch.count
        let ready = batchCount > 0 || pendingImage != nil
        return Button {
            displayLimit = 100
            if batchCount > 0 {
                startBatch(pendingBatch)
            } else if let pending = pendingImage, let package = app.package {
                // 整图 → 自动裁切开；框选 → 关闭（用户已经框好了）
                model.run(image: pending, package: package, autoCrop: !pendingCropped)
            }
        } label: {
            VStack(spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .semibold))
                    Text(startButtonTitle)
                        .font(.system(size: 15, weight: .bold))
                }
                if batchCount >= 2 {
                    Text("预计约 \(batchCount * 30) 秒")
                        .font(.system(size: 10))
                        .opacity(0.85)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(ready ? UI.orange : UI.orange.opacity(0.35))
            .foregroundColor(.white)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(model.busy || batchRunning || !ready)
    }

    private var startButtonTitle: String {
        let count = pendingBatch.count
        if model.busy { return "搜索中…" }
        if count >= 2 { return "开始搜索（\(count) 张）" }
        return "开始搜图"
    }

    private var queryCard: some View {
        AppCard {
            CardHeader(title: "客户来图")
            DashedBox {
                if let thumb = pendingImage ?? model.queryThumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(height: 130)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    Image(systemName: "magnifyingglass.circle")
                        .font(.system(size: 40))
                        .foregroundColor(UI.orange.opacity(0.75))
                        .padding(.top, 6)
                    Text("上传客户来图")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(UI.textPrimary)
                        .padding(.top, 2)
                    Text("点击选择图片\n相册、拍照、截图都可以")
                        .font(.system(size: 11))
                        .foregroundColor(UI.textSecondary)
                        .multilineTextAlignment(.center)
                    Text("颜色自动忽略 · 局部 / 整图都可")
                        .font(.system(size: 10))
                        .foregroundColor(UI.orange.opacity(0.85))
                }
                HStack(spacing: 10) {
                    Button { showPicker = true } label: {
                        Text("选择图片").font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity).padding(.vertical, 9)
                            .background(UI.orange).foregroundColor(.white).clipShape(Capsule())
                    }
                    Button { showCamera = true } label: {
                        Text("拍照").font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity).padding(.vertical, 9)
                            .background(UI.cardBackground)
                            .foregroundColor(UI.orange)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(UI.orange.opacity(0.6), lineWidth: 1))
                    }
                }
                .disabled(model.busy)
                .padding(.horizontal, 10)
            }
            .contentShape(Rectangle())
            .onTapGesture { if !model.busy { showPicker = true } }

        }
    }

    private var scopeCard: some View {
        AppCard {
            CardHeader(title: "搜索范围", trailing: settings.libraryFilter.isEmpty ? "全部图库" : "已选 \(settings.libraryFilter.count) 个库")
            if !app.libraries.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("按图库筛选").font(.system(size: 13)).foregroundColor(UI.textPrimary)
                        Spacer()
                        Button {
                            settings.libraryFilter = []
                        } label: {
                            Text(settings.libraryFilter.isEmpty ? "全部" : "清空")
                                .font(.system(size: 12))
                                .foregroundColor(UI.orange)
                        }
                        .buttonStyle(.plain)
                        .disabled(settings.libraryFilter.isEmpty)
                    }
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        ForEach(Array(app.libraryInfos.enumerated()), id: \.offset) { pair in
                            libraryChip(pair.element)
                        }
                    }
                    Toggle("快速模式（约 6–10 秒）", isOn: $settings.fastMode)
                        .font(.system(size: 13))
                    Text("开启：极速搜索，把握不足自动补角度；关闭：原版完整模式（约 30 秒，最准）")
                        .font(.system(size: 11))
                        .foregroundColor(UI.textSecondary)
                    Toggle("局部来图优先", isOn: $settings.localFirst)
                        .font(.system(size: 13))
                    Toggle("镜像搜索", isOn: $settings.mirrorEnabled)
                        .font(.system(size: 13))
                }
                .disabled(model.busy)
            }
        }
    }


    /// 单个图库筛选 chip
    private func libraryChip(_ item: LibraryInfo) -> some View {
        let selected = settings.libraryFilter.contains(item.name)
        return Button {
            if selected {
                settings.libraryFilter.remove(item.name)
            } else {
                settings.libraryFilter.insert(item.name)
            }
        } label: {
            HStack {
                Text(item.name)
                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                Spacer()
                Text("\(item.count)")
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(selected ? UI.orange : UI.textSecondary)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundColor(selected ? UI.orange : UI.textSecondary.opacity(0.5))
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(selected ? UI.orange.opacity(0.14) : UI.cardBackground)
                .foregroundColor(selected ? UI.orange : UI.textSecondary)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(selected ? UI.orange.opacity(0.6) : Color.black.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
    }

    private var codeRangeCard: some View {
        AppCard {
            CardHeader(title: "编号范围", trailing: "可留空")
            HStack(spacing: 6) {
                TextField("如 9001", text: $settings.codeFrom)
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.allCharacters)
                    .disableAutocorrection(true)
                Text("—").foregroundColor(UI.textSecondary)
                TextField("如 9099", text: $settings.codeTo)
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.allCharacters)
                    .disableAutocorrection(true)
                Button {
                    settings.codeFrom = ""
                    settings.codeTo = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(UI.textSecondary)
                }
                .buttonStyle(.plain)
                .disabled(settings.codeFrom.isEmpty && settings.codeTo.isEmpty)
                .opacity((settings.codeFrom.isEmpty && settings.codeTo.isEmpty) ? 0.35 : 1)
            }
            Hint(text: "只搜这个编号区间内的款；留空表示不限制")
        }
    }

    private var progressCard: some View {
        AppCard {
            HStack(spacing: 10) {
                ProgressView()
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.progressText.isEmpty ? "搜索中…" : model.progressText)
                        .font(.system(size: 13)).foregroundColor(UI.textPrimary)
                    if !model.lastStep.isEmpty {
                        Text("当前阶段：\(model.lastStep)")
                            .font(.system(size: 10)).foregroundColor(UI.textSecondary)
                    }
                }
                Spacer()
                Button(role: .destructive) { model.cancel() } label: {
                    Text("取消").font(.system(size: 12))
                }
            }
        }
    }

    private var errorCard: some View {
        AppCard {
            Text(model.errorText)
                .font(.system(size: 12))
                .foregroundColor(.red)
            if !model.lastStep.isEmpty {
                Text("中断于：\(model.lastStep)")
                    .font(.system(size: 10)).foregroundColor(UI.textSecondary)
            }
        }
    }

    private func resultHeader(_ timings: SearchTimings) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let query = model.queryThumb {
                HStack(spacing: 12) {
                    Image(uiImage: query)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 132, height: 132)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("客户来图")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(UI.textSecondary)
                        Text("对照下面的第 1 名查看")
                            .font(.system(size: 13))
                            .foregroundColor(UI.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(UI.orange.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            HStack {
                Text(resultCountText)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(UI.textPrimary)
                Spacer()
                Text(String(format: "用时 %.1f 秒", timings.totalMs / 1000))
                    .font(.system(size: 12))
                    .foregroundColor(UI.textSecondary)
            }
            Text(timings.text)
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(UI.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if lastConfirmedSampleID != nil {
                Button { undoLearning() } label: {
                    Text("撤回上次确认").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundColor(UI.orange)
            }
            if !model.note.isEmpty {
                Text(model.note)
                    .font(.system(size: 11))
                    .foregroundColor(UI.textSecondary)
            }
        }
        .padding(.top, 4)
    }

        /// 结果计数：区分"精排"与"粗排参考"
    private var resultCountText: String {
        let refined = model.hits.filter { !$0.isReference }.count
        let total = model.hits.count
        if total > refined {
            return "精排 \(refined) 个 · 参考 \(total - refined) 个"
        }
        return "找到 \(total) 个结果"
    }

@ViewBuilder
    private var resultGrid: some View {
        if model.hits.isEmpty {
            if !model.busy {
                VStack(spacing: 6) {
                    Image(systemName: "rectangle.stack.badge.magnifyingglass")
                        .font(.system(size: 30)).foregroundColor(UI.textSecondary.opacity(0.5))
                    Text("还没有结果").font(.system(size: 12)).foregroundColor(UI.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            }
        } else {
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(Array(model.hits.prefix(displayLimit).enumerated()), id: \.offset) { index, hit in
                    Button {
                        detailImage = model.queryThumb
                        detailInput = model.learningInput
                        detailRank = index + 1
                        detail = hit
                    } label: {
                        resultCell(hit: hit, rank: index + 1)
                    }
                    .buttonStyle(.plain)
                }
            }
            if model.hits.count > displayLimit {
                Button {
                    displayLimit = min(200, displayLimit + 100)
                } label: {
                    Text("查看更早的参考结果（还有 \(model.hits.count - displayLimit) 条）")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(UI.orange.opacity(0.10))
                        .foregroundColor(UI.orange)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
    }

    @State private var lastConfirmedCode: String?
    @State private var lastConfirmedSampleID: String?
    @State private var relatedTarget: RelatedOpen?

    /// 撤回最近一次确认
    private func undoLearning() {
        guard let sampleID = lastConfirmedSampleID else { return }
        _ = LearningStore.shared.removeSample(sampleID: sampleID)
        model.note = "已撤回确认：\(lastConfirmedCode ?? "")"
        lastConfirmedSampleID = nil
        lastConfirmedCode = nil
    }

    @State private var manualCode = ""
    @State private var pendingImage: UIImage?
    @State private var detailRank = 0
    @State private var displayLimit = 100
    @State private var batchPages: [BatchPage] = []
    @State private var batchIndex = 0
    @State private var showMultiPicker = false
    @State private var batchRunning = false
    @State private var pendingBatch: [UIImage] = []
    @State private var croppedIndices: Set<Int> = []
    @State private var cropBatchIndex: Int?
    @State private var pendingCropped = false
    @State private var pendingDesign: DesignRef?

    /// 结果里没有正确款时，手动输入款号确认
    private var manualCard: some View {
        AppCard {
            CardHeader(title: "没找到？手动确认")
            HStack(spacing: 8) {
                TextField("输入款号，如 9008", text: $manualCode)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .keyboardType(.numbersAndPunctuation)
                Button("查图") { lookupManual() }
                    .buttonStyle(.plain)
                    .foregroundColor(UI.orange)
                    .font(.system(size: 13, weight: .semibold))
            }
            if let pending = pendingDesign {
                VStack(alignment: .leading, spacing: 8) {
                    CachedThumb(url: app.package?.imageURL(for: pending), height: 190)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pending.code).font(.system(size: 20, weight: .bold))
                            Text(pending.library).font(.system(size: 12)).foregroundColor(UI.textSecondary)
                        }
                        Spacer()
                        Button {
                            pendingDesign = nil
                            manualCode = ""
                            model.note = ""
                        } label: {
                            Text("清空")
                                .font(.system(size: 12))
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(Color.black.opacity(0.05))
                                .foregroundColor(UI.textSecondary)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Button { confirmPending() } label: {
                        Text("确认是这款")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(UI.orange)
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            if lastConfirmedSampleID != nil {
                Button("撤回上次确认") { undoLearning() }
                    .buttonStyle(.plain)
                    .foregroundColor(UI.orange)
                    .font(.system(size: 12))
            }
            if !model.note.isEmpty {
                Text(model.note).font(.system(size: 11)).foregroundColor(.secondary)
            }
        }
    }

    /// 第一步：按款号查出该款并预览
    private func lookupManual() {
        let code = manualCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        guard let design = app.package?.designs.first(where: { $0.code == code }) else {
            pendingDesign = nil
            model.note = "图库里没有款号 \(code)"
            return
        }
        pendingDesign = design
        model.note = "确认是 \(design.code) 吗？"
    }

    /// 第二步：确认加入学习
    private func confirmPending() {
        guard let design = pendingDesign, let features = model.learningInput else {
            model.note = "请先搜索一次，再手动确认"
            return
        }
        let result = LearningStore.shared.confirm(design.featureUUID, input: features)
        lastConfirmedSampleID = result.id
        guard result.id != nil else {
            model.note = result.message ?? "未新增样本"
            return
        }
        lastConfirmedCode = design.code
        model.note = "已记录学习样本：\(design.code)（可撤回）"
        pendingDesign = nil
        manualCode = ""
    }

    /// 结果不满意时，用深度复核（100 候选 + base336）再搜一次
    private var deepReviewAgain: some View {
        VStack(spacing: 6) {
            Button {
                guard let image = model.queryThumb else { return }
                if let package = app.package {
                    model.run(image: image, package: package, deep: true)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise.circle")
                        .font(.system(size: 14, weight: .semibold))
                    Text(model.busy ? "正在深度复核…" : "结果不满意？用深度复核再搜一次")
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(UI.orange.opacity(0.12))
                .foregroundColor(UI.orange)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(model.busy || model.queryThumb == nil)

            Text("深度复核：候选 100 个，base 336 输入，更准但慢约 40%")
                .font(.system(size: 10))
                .foregroundColor(UI.textSecondary)
        }
        .padding(.top, 6)
    }

    /// 批量搜索：一张接一张，出一张显示一张
    private func startBatch(_ images: [UIImage]) {
        guard !images.isEmpty, let package = app.package else { return }
        let manualCrops = croppedIndices
        croppedIndices = []
        pendingBatch = []
        batchPages = []
        batchIndex = 0
        batchRunning = true
        Task { @MainActor in
            for (position, image) in images.prefix(3).enumerated() {
                guard batchRunning else { return }
                model.run(image: image, package: package, autoCrop: !manualCrops.contains(position))
                while model.busy {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                guard batchRunning else { return }
                let page = BatchPage(
                    image: image,
                    learningInput: model.learningInput,
                    hits: model.hits,
                    timings: model.timings,
                    note: model.note,
                    index: position + 1
                )
                batchPages.append(page)
            }
            batchRunning = false
        }
    }

    /// 是否处于多图模式（1 页也要显示批量视图）
    private var batchMode: Bool {
        batchRunning || !batchPages.isEmpty || !pendingBatch.isEmpty
    }

    private var batchPager: some View {
        VStack(spacing: 8) {
            if batchPages.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text("正在搜索第 1 张…")
                        .font(.system(size: 13))
                        .foregroundColor(UI.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            } else {
            // 顶部固定一行：页码 + 进度 + 清空
            VStack(spacing: 6) {
                HStack {
                    Text("多图结果 \(min(batchIndex + 1, max(1, batchPages.count)))/\(batchPages.count)")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if batchRunning {
                        Text("正在搜第 \(batchPages.count + 1) 张…")
                            .font(.system(size: 11))
                            .foregroundColor(UI.textSecondary)
                    }
                    Button("清空") {
                        batchPages = []
                        batchIndex = 0
                        batchRunning = false
                    }
                    .font(.system(size: 12))
                    .foregroundColor(UI.orange)
                }
                if batchRunning {
                    ProgressView(value: model.progressValue)
                        .progressViewStyle(.linear)
                        .tint(UI.orange)
                }
            }
            .padding(.horizontal, 2)

            TabView(selection: $batchIndex) {
                ForEach(Array(batchPages.enumerated()), id: \.offset) { offset, page in
                    ScrollView {
                        LazyVStack(spacing: 10, pinnedViews: [.sectionHeaders]) {
                            Section {
                                LazyVGrid(columns: columns, spacing: 10) {
                                    ForEach(Array(page.hits.enumerated()), id: \.offset) { index, hit in
                                        Button {
                                            detailImage = page.image
                                            detailInput = page.learningInput
                                            detailRank = index + 1
                                            detail = hit
                                        } label: {
                                            resultCell(hit: hit, rank: index + 1)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            } header: {
                                batchHeader(page)
                            }
                        }
                        .padding(.bottom, 12)
                    }
                    .tag(offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .frame(height: 640)
            }
        }
    }

    /// 多图结果页的吸顶"客户来图"（与单图一致）
    private func batchHeader(_ page: BatchPage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Image(uiImage: page.image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 132, height: 132)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text("客户来图 · 第 \(page.index) 张")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(UI.textSecondary)
                    Text("对照下面的第 1 名查看")
                        .font(.system(size: 13))
                        .foregroundColor(UI.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(UI.orange.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack {
                Text("找到 \(page.hits.count) 个结果")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let timings = page.timings {
                    Text(String(format: "用时 %.1f 秒", timings.totalMs / 1000))
                        .font(.system(size: 12))
                        .foregroundColor(UI.textSecondary)
                }
            }
        }
        .padding(.vertical, 6)
        .background(UI.pageBackground)
    }

    private func resultCell(hit: SearchHit, rank: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topLeading) {
                CachedThumb(url: app.package?.thumbURL(for: hit.design), height: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text(hit.isReference ? "参考" : "\(rank)")
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .background(hit.isReference ? Color.black.opacity(0.45)
                                : (rank == 1 ? UI.orange : Color.black.opacity(0.55)))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .padding(5)
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(String(format: "%.0f%%", hit.score * 100))
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Color.black.opacity(0.55))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                            .padding(5)
                    }
                }
            }
            Text(hit.design.code.isEmpty ? hit.design.title : hit.design.code)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(UI.textPrimary)
                .lineLimit(1)
            Text(hit.design.library)
                .font(.system(size: 10))
                .foregroundColor(UI.textSecondary)
                .lineLimit(1)
        }
        .padding(6)
        .background(UI.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(UI.divider, lineWidth: 0.6)
        )
    }
}

/// 图库筛选弹窗
struct ScopeSheet: View {
    @ObservedObject var app: AppState
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                ForEach(app.libraries, id: \.name) { item in
                    Button {
                        if settings.libraryFilter.contains(item.name) {
                            settings.libraryFilter.remove(item.name)
                        } else {
                            settings.libraryFilter.insert(item.name)
                        }
                    } label: {
                        HStack {
                            Text(item.name).foregroundColor(UI.textPrimary)
                            Spacer()
                            Text("\(item.count)").foregroundColor(UI.textSecondary)
                            if settings.libraryFilter.contains(item.name) {
                                Image(systemName: "checkmark").foregroundColor(UI.orange)
                            }
                        }
                    }
                }
                Section {
                    Button("清空（搜全部图库）") { settings.libraryFilter.removeAll() }
                        .foregroundColor(UI.orange)
                }
            }
            .navigationTitle("按图库筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

extension SearchHit: Identifiable {
    var id: Int { design.index }
}

/// 结果详情（含保存/分享）
/// 详情页里打开的"类似款"
struct RelatedOpen: Identifiable {
    let id: String
    let hit: SearchHit
}

struct ResultDetail: View {
    let hit: SearchHit
    let package: GalleryPackage?
    let queryImage: UIImage?
    let learningInput: LearningInput?
    var rank: Int = 0
    @State private var candidateImage: UIImage?
    @Environment(\.dismiss) private var dismiss
    @State private var shareItem: UIImage?
    @State private var detailNote = ""
    @State private var lastConfirmedSampleID: String?
    @State private var relatedTarget: RelatedOpen?

    /// 类似款（人工整理，仅展示，不影响排序）
    private var relatedHits: [SearchHit] {
        guard let package = package else { return [] }
        let codes = RelatedDesigns.related(to: hit.design.code)
        guard !codes.isEmpty else { return [] }
        var lookup: [String: DesignRef] = [:]
        for design in package.designs { lookup[design.code.uppercased()] = design }
        return codes.compactMap { code in
            guard let design = lookup[code], design.featureUUID != hit.design.featureUUID else { return nil }
            return SearchHit(design: design, score: 0, clsScore: 0, tileScore: 0, baseScore: 0)
        }
    }

    @ViewBuilder
    private var relatedSection: some View {
        let items = relatedHits
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("类似款（人工整理）")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(UI.textSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(items.prefix(6), id: \.design.featureUUID) { item in
                            Button {
                                relatedTarget = RelatedOpen(id: item.design.featureUUID, hit: item)
                            } label: {
                                VStack(spacing: 3) {
                                    CachedThumb(url: package?.thumbURL(for: item.design), height: 84)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    Text(item.design.code)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundColor(UI.textPrimary)
                                }
                                .frame(width: 84)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 108)
            }
            .sheet(item: $relatedTarget) { target in
                ResultDetail(hit: target.hit, package: package, queryImage: queryImage, learningInput: learningInput, rank: 0)
            }
        }
    }

    private func confirmFromDetail() {
        guard let features = learningInput else {
            detailNote = "请先完成一次搜索"
            return
        }
        let result = LearningStore.shared.confirm(hit.design.featureUUID, input: features)
        lastConfirmedSampleID = result.id
        guard result.id != nil else {
            detailNote = result.message ?? "未新增样本"
            return
        }
        detailNote = "已记录学习样本：\(hit.design.code)"
    }

    private func undoFromDetail() {
        guard let id = lastConfirmedSampleID else { return }
        _ = LearningStore.shared.removeSample(sampleID: id)
        lastConfirmedSampleID = nil
        detailNote = "已撤回"
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let package = package {
                        AsyncImage(url: package.imageURL(for: hit.design)) { phase in
                            if let image = phase.image {
                                image.resizable().aspectRatio(contentMode: .fit)
                            } else {
                                AsyncImage(url: package.thumbURL(for: hit.design)) { thumb in
                                    if let image = thumb.image {
                                        image.resizable().aspectRatio(contentMode: .fit)
                                    } else {
                                        ProgressView().frame(height: 220)
                                    }
                                }
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(hit.design.code.isEmpty ? hit.design.title : hit.design.code)
                                .font(.system(size: 18, weight: .bold))
                            Text(hit.design.library)
                                .font(.system(size: 12)).foregroundColor(UI.textSecondary)
                        }
                        Spacer()
                        Text(String(format: "%.1f", hit.score * 100))
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(UI.orange)
                    }

                    AppCard {
                        VStack(spacing: 8) {
                            if rank == 0 || rank > 10 {
                            Button {
                                confirmFromDetail()
                            } label: {
                                Text("确认是这款")
                                    .font(.system(size: 14, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(UI.orange)
                                    .foregroundColor(.white)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            if lastConfirmedSampleID != nil {
                                Button("撤回上次确认") { undoFromDetail() }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 12))
                                    .foregroundColor(UI.orange)
                            }
                            if !detailNote.isEmpty {
                                Text(detailNote)
                                    .font(.system(size: 11))
                                    .foregroundColor(UI.textSecondary)
                            }
                            }
                        }
                    }

                    relatedSection

                    AppCard {
                        row("CLS", String(format: "%.3f", hit.clsScore))
                        row("tile", String(format: "%.3f", hit.tileScore))
                        row("base", hit.baseScore > 0 ? String(format: "%.3f", hit.baseScore) : "未参与")
                    }

                    ScoresPanel(
                        queryImage: queryImage,
                        candidateImage: candidateImage,
                        dinoScore: hit.score
                    )

                    HStack(spacing: 10) {
                        Spacer(minLength: 0)
                        PrimaryButton(title: "分享 / 保存") { loadImage() }
                        Button {
                            loadImage()
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 16, weight: .semibold))
                                .padding(.vertical, 13).padding(.horizontal, 18)
                                .background(UI.orange.opacity(0.12))
                                .foregroundColor(UI.orange)
                                .clipShape(Capsule())
                        }
                        .hidden()
                    }
                }
                .padding(16)
            }
            .background(UI.pageBackground.ignoresSafeArea())
            .navigationTitle("详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                guard let package = package, candidateImage == nil else { return }
                let url = package.imageURL(for: hit.design)
                DispatchQueue.global().async {
                    if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
                        DispatchQueue.main.async { candidateImage = image }
                    }
                }
            }
            .sheet(item: Binding(
                get: { shareItem.map(ShareBox.init) },
                set: { if $0 == nil { shareItem = nil } }
            )) { box in
                ShareSheet(items: [box.image])
            }
        }
    }

    private func loadImage() {
        guard let package = package else { return }
        DispatchQueue.global().async {
            if let data = try? Data(contentsOf: package.imageURL(for: hit.design)),
               let image = UIImage(data: data) {
                DispatchQueue.main.async { shareItem = image }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 12)).foregroundColor(UI.textSecondary)
            Spacer()
            Text(value).font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundColor(UI.textPrimary)
        }
    }
}

struct ShareBox: Identifiable {
    let image: UIImage
    var id: ObjectIdentifier { ObjectIdentifier(image) }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// 多图搜索的一页结果
struct BatchPage: Identifiable {
    let id = UUID()
    let image: UIImage
    let learningInput: LearningInput?
    let hits: [SearchHit]
    let timings: SearchTimings?
    let note: String
    let index: Int
}

/// 多图选择器（最多 3 张）
struct MultiImagePicker: UIViewControllerRepresentable {
    var limit: Int = 3
    var onPick: ([UIImage]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.selectionLimit = limit
        config.filter = .images
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let parent: MultiImagePicker
        init(_ parent: MultiImagePicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            let picks = Array(results.prefix(parent.limit))
            var images = [UIImage?](repeating: nil, count: picks.count)
            let group = DispatchGroup()
            for (index, result) in picks.enumerated() {
                group.enter()
                result.itemProvider.loadObject(ofClass: UIImage.self) { object, _ in
                    DispatchQueue.main.async {
                        images[index] = object as? UIImage
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) {
                self.parent.onPick(images.compactMap { $0 })
            }
        }
    }
}

/// 待框选的批量图片索引（Identifiable 包装）
struct BatchCropTarget: Identifiable {
    let index: Int
    var id: Int { index }
}
