import SwiftUI
import Foundation
import Combine

/// 用户设置（UserDefaults 持久化）
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var deepReview: Bool {
        didSet { UserDefaults.standard.set(deepReview, forKey: "set.deepReview") }
    }
    @Published var rotationEnabled: Bool {
        didSet { UserDefaults.standard.set(rotationEnabled, forKey: "set.rotation") }
    }
    @Published var mirrorEnabled: Bool {
        didSet { UserDefaults.standard.set(mirrorEnabled, forKey: "set.mirror") }
    }
    @Published var coarseBoost: Bool {
        didSet { UserDefaults.standard.set(coarseBoost, forKey: "set.coarseBoost") }
    }

    @Published var base336: Bool {
        didSet { UserDefaults.standard.set(base336, forKey: "set.base336") }
    }
    @Published var diagnosticCode: String = ""
    @Published var allowRepeat: Bool {
        didSet { UserDefaults.standard.set(allowRepeat, forKey: "set.allowRepeat") }
    }
    @Published var autoCrop: Bool {
        didSet { UserDefaults.standard.set(autoCrop, forKey: "set.autoCrop") }
    }
    @Published var localFirst: Bool {
        didSet { UserDefaults.standard.set(localFirst, forKey: "set.localFirst") }
    }
    @Published var autoEscalate: Bool {
        didSet { UserDefaults.standard.set(autoEscalate, forKey: "set.autoEscalate") }
    }

    @Published var searchSpeed: Int {
        didSet { UserDefaults.standard.set(searchSpeed, forKey: "set.searchSpeed") }
    }

    @Published var strictness: Int {
        didSet { UserDefaults.standard.set(strictness, forKey: "set.strictness") }
    }
    @Published var libraryFilter: Set<String> {
        didSet { UserDefaults.standard.set(Array(libraryFilter), forKey: "set.libraryFilter") }
    }
    @Published var codeFrom: String {
        didSet { UserDefaults.standard.set(codeFrom, forKey: "set.codeFrom") }
    }
    @Published var codeTo: String {
        didSet { UserDefaults.standard.set(codeTo, forKey: "set.codeTo") }
    }
    @Published var resultCount: Int {
        didSet { UserDefaults.standard.set(resultCount, forKey: "set.resultCount") }
    }

    private init() {
        let defaults = UserDefaults.standard
        deepReview = defaults.bool(forKey: "set.deepReview")
        rotationEnabled = defaults.object(forKey: "set.rotation") as? Bool ?? true
        mirrorEnabled = defaults.bool(forKey: "set.mirror")
        base336 = defaults.object(forKey: "set.base336") as? Bool ?? true
        coarseBoost = defaults.object(forKey: "set.coarseBoost") as? Bool ?? true
        allowRepeat = defaults.bool(forKey: "set.allowRepeat")
        autoCrop = defaults.object(forKey: "set.autoCrop") as? Bool ?? true
        localFirst = defaults.bool(forKey: "set.localFirst")
        strictness = defaults.object(forKey: "set.strictness") as? Int ?? 1
        searchSpeed = defaults.object(forKey: "set.searchSpeed") as? Int ?? 1
        autoEscalate = defaults.object(forKey: "set.autoEscalate") as? Bool ?? true
        libraryFilter = Set(defaults.stringArray(forKey: "set.libraryFilter") ?? [])
        codeFrom = defaults.string(forKey: "set.codeFrom") ?? ""
        codeTo = defaults.string(forKey: "set.codeTo") ?? ""
        let count = defaults.integer(forKey: "set.resultCount")
        resultCount = count > 0 ? count : 60
    }

    func makeOptions() -> SearchOptions {
        var options = SearchOptions()
        options.rotationEnabled = true
        options.mirrorEnabled = mirrorEnabled
        options.fastMode = false   // 已移除快速模式：只转 4 角度会影响精度
        options.deepReview = deepReview
        options.resultCount = deepReview ? 100 : 60
        options.baseInputSize = 336
        options.selectedLibraries = libraryFilter
        options.diagnosticCode = diagnosticCode
        options.allowRepeat = false   // 功能已下线
        options.autoCrop = autoCrop
        options.localFirst = localFirst
        options.strictness = strictness
        options.speed = searchSpeed
        options.codeFrom = codeFrom.trimmingCharacters(in: .whitespaces)
        options.codeTo = codeTo.trimmingCharacters(in: .whitespaces)
        return options
    }
}

struct SettingsView: View {
    @ObservedObject var app: AppState
    @ObservedObject private var settings = AppSettings.shared
    @State private var showProbe = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                BrandHeader()

                group("搜索") {
                    Toggle("base 输入 336（PC 原口径）", isOn: $settings.base336)
                        .font(.system(size: 15))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    Toggle("搜索增强", isOn: Binding(
                        get: { PairHead.shared.enabled },
                        set: { PairHead.shared.enabled = $0 }
                    ))
                    .font(.system(size: 15))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    Text("用确认过的来图学习后的特征，客户实拍更容易搜到。关闭则回到原始特征。")
                        .font(.system(size: 11))
                        .foregroundColor(UI.textSecondary)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }

                group("搜索速度") {
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { index in
                            Button {
                                settings.searchSpeed = index
                            } label: {
                                Text(["极速", "标准", "完整"][index])
                                    .font(.system(size: 14, weight: settings.searchSpeed == index ? .semibold : .regular))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(settings.searchSpeed == index ? UI.orange.opacity(0.16) : Color.clear)
                                    .foregroundColor(settings.searchSpeed == index ? UI.orange : UI.textSecondary)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    Text("极速：单角度、跳过 base 精排（约 6–10 秒）；标准：4 角度 + 精简 base（约 15–20 秒）；完整：8 角度（约 30 秒，最准）")
                        .font(.system(size: 11))
                        .foregroundColor(UI.textSecondary)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }

                group("自动补角度") {
                    Toggle("把握不足时自动补角度（推荐）", isOn: $settings.autoEscalate)
                        .font(.system(size: 15))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    Text("极速档搜完若最佳分 < 70，会自动用完整档重搜一次，斜拍图不容易漏。")
                        .font(.system(size: 11))
                        .foregroundColor(UI.textSecondary)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }

                group("排序") {
                    Toggle("粗排保底（粗排前 3 名保证进入前 20）", isOn: $settings.coarseBoost)
                        .font(.system(size: 15))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    Text("把「粗排很高但没有进前 20」的款补回前列。实测可让前 20 命中率提升约 10 个百分点。")
                        .font(.system(size: 11))
                        .foregroundColor(UI.textSecondary)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }

                group("参考学习") { LearningSection(app: app) }

                group("诊断") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("诊断款号").font(.system(size: 15)).foregroundColor(UI.textPrimary)
                        TextField("如 10464（留空关闭）", text: $settings.diagnosticCode)
                            .font(.system(size: 14))
                            .textFieldStyle(.plain)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.characters)
                        Text("填入后，搜索结果下方会显示该款的召回与最终排名")
                            .font(.system(size: 11))
                            .foregroundColor(UI.textSecondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    Divider().padding(.leading, 14)

                    Button { showProbe = true } label: {
                        row("性能诊断", value: "线程数 \(DeviceInfo.savedBestThreads)")
                    }
                    .buttonStyle(.plain)
                }

                group("关于") {
                    row("版本", value: "\(AppInfo.version) · 构建 \(AppInfo.build)")
                    Divider().padding(.leading, 14)
                    row("设备", value: "\(DeviceInfo.machine) · \(DeviceInfo.coreCount) 核")
                }

                GalleryLocationSection()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
        }
        .background(UI.pageBackground.ignoresSafeArea())
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showProbe) { ProbePanelView() }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(UI.textSecondary)
                .padding(.leading, 4)
            VStack(spacing: 0) { content() }
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func row(_ title: String, value: String? = nil) -> some View {
        HStack {
            Text(title).font(.system(size: 15)).foregroundColor(UI.textPrimary)
            Spacer()
            if let value {
                Text(value).font(.system(size: 13)).foregroundColor(UI.textSecondary)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(UI.textSecondary.opacity(0.55))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }
}


/// 学习包：导入 / 导出 / 统计
struct LearningSection: View {
    @ObservedObject var app: AppState
    @State private var message = ""
    @State private var importing = false
    @State private var showShare = false
    @State private var exportURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            NavigationLink {
                LearningSamplesView(app: app)
            } label: {
                HStack {
                    Text("学习样本").font(.system(size: 15)).foregroundColor(UI.textPrimary)
                    Spacer()
                    Text("本地 \(LearningStore.shared.totalSamples) 条 · 共 \(LearningStore.shared.uuidCount) 款")
                        .font(.system(size: 13))
                        .foregroundColor(UI.textSecondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(UI.textSecondary.opacity(0.55))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider().padding(.leading, 14)

            Button { doExport() } label: {
                rowLabel("导出学习包", icon: "square.and.arrow.up")
            }
            .buttonStyle(.plain)
            .disabled(LearningStore.shared.totalSamples == 0)

            Divider().padding(.leading, 14)

            Button { importing = true } label: {
                rowLabel("导入学习包", icon: "square.and.arrow.down")
            }
            .buttonStyle(.plain)

            if !message.isEmpty {
                Divider().padding(.leading, 14)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundColor(UI.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }

            Divider().padding(.leading, 14)

            Text("内置 \(LearningStore.shared.bundledCount) 条；命中时按 max(AI, 学习分) 抬升，不降权。")
                .font(.system(size: 11))
                .foregroundColor(UI.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [.zip, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let outcome = try LearningStore.shared.importPack(from: url)
                    message = outcome.message
                } catch {
                    message = "导入失败：\(error.localizedDescription)"
                }
            case .failure(let error):
                message = "选择文件失败：\(error.localizedDescription)"
            }
        }
        .sheet(isPresented: $showShare) {
            if let url = exportURL {
                ShareSheet(items: [url])
            }
        }
    }

    private func rowLabel(_ title: String, icon: String) -> some View {
        HStack {
            Text(title).font(.system(size: 15)).foregroundColor(UI.textPrimary)
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundColor(UI.textSecondary.opacity(0.7))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    private func doExport() {
        let documents = (try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let url = documents.appendingPathComponent("PicSeek-Learning.zip")
        do {
            let count = try LearningStore.shared.exportPack(to: url)
            exportURL = url
            message = "已导出 \(count) 个样本"
            showShare = true
        } catch {
            message = "导出失败：\(error.localizedDescription)"
        }
    }
}

struct GalleryLocationSection: View {
    @State private var picking = false
    @State private var message = ""

    private var currentPath: String {
        if let url = GalleryInstaller.customRoot { return url.lastPathComponent }
        return "默认（PicSeek/Gallery）"
    }

    var body: some View {
        AppCard {
            CardHeader(title: "图库文件夹")
            Text(currentPath).font(.system(size: 12)).foregroundStyle(.secondary)
            Button("选择图库文件夹") { picking = true }
                .buttonStyle(.plain)
                .foregroundStyle(UI.orange)
            if !message.isEmpty {
                Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Hint(text: "图库文件夹放在「文件 → 我的 iPad（iPhone）→ PicSeek」下面即可，文件夹名字不限，App 会自动查找（需含 index.json / recall.bin / heavy.bin / images）。\niPad 手动选文件夹时：先返回上一级、点选文件夹（变灰）再点右上角「打开」。")
        }
        .fileImporter(
            isPresented: $picking,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let index = url.appendingPathComponent("index.json")
                guard FileManager.default.fileExists(atPath: index.path) else {
                    message = "该文件夹里没有 index.json"
                    return
                }
                GalleryInstaller.customRoot = url
                GalleryInstaller.beginCustomAccess()
                NotificationCenter.default.post(name: .galleryRootChanged, object: nil)
                message = "已设为：\(url.lastPathComponent)"
            case .failure(let error):
                message = "选择失败：\(error.localizedDescription)"
            }
        }
    }
}


extension Notification.Name {
    static let galleryRootChanged = Notification.Name("galleryRootChanged")
}


/// 诊断：输入款号，搜索时输出该款在召回/最终排序中的位置
struct DiagnoseSection: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        AppCard {
            CardHeader(title: "诊断")
            TextField("输入款号，如 10464", text: $settings.diagnosticCode)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
            Hint(text: "填了款号后，搜索结果备注里会显示该款的召回排名/最终排名和各项分数；留空即关闭")
        }
    }
}

/// 文件夹选择器：iPad 上强制 formSheet（避免 popover 把"打开"按钮挤掉）
struct FolderPicker: UIViewControllerRepresentable {
    var onPick: (URL?) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        picker.modalPresentationStyle = .formSheet
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: FolderPicker
        private var picked = false
        init(_ parent: FolderPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            picked = true
            parent.onPick(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            if !picked { parent.onPick(nil) }
        }
    }
}

/// 图库增量更新：填 PC 地址 → 检查 → 只下载新增的款
struct GalleryUpdateSection: View {
    @ObservedObject var app: AppState
    @ObservedObject private var settings = AppSettings.shared
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("电脑地址").font(.system(size: 15)).foregroundColor(UI.textPrimary)
            TextField("如 http://192.168.1.10:8779", text: $app.serverAddress)
                .font(.system(size: 14))
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            Text("先在电脑上双击「3-启动更新服务.bat」，把窗口显示的地址填到这里")
                .font(.system(size: 11))
                .foregroundColor(UI.textSecondary)

            HStack(spacing: 10) {
                Button {
                    app.checkUpdate()
                } label: {
                    Text(app.updating ? "检查中…" : "检查更新")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(UI.orange.opacity(0.15))
                        .foregroundColor(UI.orange)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(app.updating)

                Button {
                    app.applyUpdate()
                } label: {
                    Text("立即更新")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(app.updateReady ? UI.orange : UI.orange.opacity(0.25))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!app.updateReady || app.updating)
            }

            if !app.updateSummary.isEmpty {
                Text(app.updateSummary).font(.system(size: 12)).foregroundColor(UI.textSecondary)
            }
            if app.updating {
                ProgressView(value: min(1, max(0, app.progress.fraction)))
                Text(app.progress.phase).font(.system(size: 11)).foregroundColor(UI.textSecondary)
            }
            if !app.errorText.isEmpty {
                Text(app.errorText).font(.system(size: 11)).foregroundColor(.red)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}
