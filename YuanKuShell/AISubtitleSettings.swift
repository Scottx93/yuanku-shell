import SwiftUI
import Speech
#if canImport(Translation)
import Translation
#endif

/// HIG helpers shared by the AI subtitle settings in this file:
/// every tappable label gets at least a 44×44 pt hit area, and
/// long footnote explanations get readable line spacing.
private extension View {
    func higTouchTarget() -> some View {
        frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
    func higFootnote() -> some View {
        font(.footnote)
            .foregroundStyle(.secondary)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One original-audio recognition language shown in 设置 › AI 字幕.
struct AISubtitleLanguage: Identifiable {
    let id: String          // en / ja / ko / zh / yue / fr / de / es / it / pt / ru
    let name: String
    let localeId: String
    nonisolated static let all: [AISubtitleLanguage] = [
        .init(id: "en", name: "英语", localeId: "en_US"),
        .init(id: "ja", name: "日语", localeId: "ja_JP"),
        .init(id: "ko", name: "韩语", localeId: "ko_KR"),
        .init(id: "zh", name: "中文", localeId: "zh_CN"),
        .init(id: "yue", name: "粤语", localeId: "zh_HK"),
        .init(id: "fr", name: "法语", localeId: "fr_FR"),
        .init(id: "de", name: "德语", localeId: "de_DE"),
        .init(id: "es", name: "西班牙语", localeId: "es_ES"),
        .init(id: "it", name: "意大利语", localeId: "it_IT"),
        .init(id: "pt", name: "葡萄牙语", localeId: "pt_BR"),
        .init(id: "ru", name: "俄语", localeId: "ru_RU"),
    ]
    nonisolated static func name(for id: String) -> String {
        all.first { $0.id == id }?.name ?? id
    }
}


/// Per-component model state: speech recognition and translation are
/// separate system models and must never be conflated into one
/// 未下载 label. Single source used by 设置 › AI 字幕 and the player menu.
enum AIModelComponent: Equatable {
    case installed, notDownloaded, downloading, unsupported, notNeeded
}
struct AIModelStatus: Equatable {
    var speech: AIModelComponent
    var translation: AIModelComponent
    var isReady: Bool {
        (speech == .installed) && (translation == .installed || translation == .notNeeded)
    }
    var isUnsupported: Bool { speech == .unsupported || translation == .unsupported }
    /// Menu label, nil when ready. Distinguishes which model is missing.
    var menuLabel: String? {
        if speech == .downloading || translation == .downloading { return "模型下载中…" }
        if speech == .unsupported { return "此设备不支持该语言识别" }
        if translation == .unsupported { return "此设备不支持翻译该语言" }
        let speechMissing = speech == .notDownloaded
        let translationMissing = translation == .notDownloaded
        if speechMissing && translationMissing { return "识别/翻译模型未下载 · 点选下载" }
        if speechMissing { return "识别模型未下载 · 点选下载" }
        if translationMissing { return "翻译模型未下载 · 点选下载" }
        return nil
    }
    /// Translation source identifier for a recognition language:
    /// 中文原声 is Simplified, 粤语 transcription is Traditional.
    static func translationSourceId(for langId: String) -> String {
        switch langId {
        case "zh", "zh-Hans": return "zh-Hans"
        case "yue", "zh-Hant": return "zh-Hant"
        default: return langId
        }
    }
    /// Recognition locale for a language/card id. 简体中文 card uses
    /// zh_CN recognition, 繁体中文 card uses zh_HK.
    static func localeId(for langId: String) -> String {
        switch langId {
        case "zh-Hans": return "zh_CN"
        case "zh-Hant": return "zh_HK"
        default:
            return AISubtitleLanguage.all.first { $0.id == langId }?.localeId
                ?? LiveTranslateController.localeId(for: langId)
        }
    }
    /// Model state for translation into `target` (zh-Hans/zh-Hant,
    /// persisted as aiSubtitleTarget). Same-script Chinese needs no
    /// translation model; 中文原声→繁体 checks zh-Hans→zh-Hant.
    static func fetch(langId: String, target: String? = nil) async -> AIModelStatus {
        let target = target ?? UserDefaults.standard.string(forKey: "aiSubtitleTarget") ?? "zh-Hans"
        let localeId = Self.localeId(for: langId)
        var speech: AIModelComponent
        if #available(iOS 26, *), SpeechTranscriber.isAvailable {
            if let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale(identifier: localeId)) {
                let installed = await SpeechTranscriber.installedLocales
                if installed.contains(where: {
                    $0.identifier(.bcp47) == locale.identifier(.bcp47)
                }) {
                    speech = .installed
                } else {
                    let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
                    switch await AssetInventory.status(forModules: [transcriber]) {
                    case .installed: speech = .installed
                    case .downloading: speech = .downloading
                    case .supported: speech = .notDownloaded
                    case .unsupported: speech = .unsupported
                    @unknown default: speech = .notDownloaded
                    }
                }
            } else { speech = .unsupported }
        } else if let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)),
                  recognizer.isAvailable {
            speech = recognizer.supportsOnDeviceRecognition ? .installed : .notDownloaded
        } else { speech = .unsupported }
        var translation: AIModelComponent = .notNeeded
        #if canImport(Translation)
        let sourceId = translationSourceId(for: langId)
        if sourceId != target {
            switch await LanguageAvailability().status(
                from: Locale.Language(identifier: sourceId),
                to: Locale.Language(identifier: target)) {
            case .installed: translation = .installed
            case .supported: translation = .notDownloaded
            case .unsupported: translation = .unsupported
            @unknown default: translation = .notDownloaded
            }
        }
        #endif
        return AIModelStatus(speech: speech, translation: translation)
    }
    /// Reserve + download the iOS 26+ speech model (system-managed).
    static func downloadSpeech(langId: String) async {
        guard #available(iOS 26, *), SpeechTranscriber.isAvailable else { return }
        let localeId = Self.localeId(for: langId)
        guard let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: localeId)) else { return }
        _ = try? await AssetInventory.reserve(locale: locale)
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let request = try? await AssetInventory.assetInstallationRequest(
            supporting: [transcriber]) {
            try? await request.downloadAndInstall()
        }
    }
}

enum AIModelState: String {
    case checking, downloaded, notDownloaded, unsupported
}

/// 设置 › AI 字幕, modelled on the system AI subtitles settings:
/// target language, auto-enable toggle, and the original-audio model
/// grid with real downloaded / not-downloaded state.
///
/// Models are system-managed and run locally only. State comes from the
/// real APIs this app uses: SFSpeechRecognizer on-device support plus
/// Translation LanguageAvailability (installed / supported), and on
/// iOS 26+ AssetInventory for the SpeechTranscriber model. 下载 prepares
/// the translation model (system prompt) and, on iOS 26+, downloads the
/// speech model via AssetInventory. There is no API to delete a system
/// translation model from inside an app, so 删除 releases this app's
/// AssetInventory reservation (iOS 26+) and explains that the system
/// manages/removes the model itself — it never fakes a deletion.
struct AISubtitleSettingsView: View {
    var bridge: WebBridge?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("defaultTranslateEnabled") private var defaultTranslateEnabled: Bool = true
    @AppStorage("aiSubtitleLanguages") private var enabledLanguagesRaw: String = "en,ja,ko,zh"
    @AppStorage("aiSubtitleTarget") private var targetLanguage: String = "zh-Hans"
     @AppStorage("showOriginalSubtitle") private var showOriginalSubtitle: Bool = true
    @AppStorage("whisperModel") private var whisperModelRaw: String = "base"
    @AppStorage("pregenEngine") private var pregenEngine: String = "whispercpp"
    @AppStorage("pregenPiPEnabled") private var pregenPiPEnabled: Bool = true
    @State private var pregenCacheText = PregenSubtitleCache.usageText
    @ObservedObject private var whisperModel = WhisperModelManager.shared
    @State private var states: [String: AIModelState] = [:]
    @State private var downloading: Set<String> = []
    @State private var alertMessage: String?
    @State private var confirmClearCache = false
    @State private var modelPendingDeletion: WhisperModel?
    #if canImport(Translation)
    @State private var prepareConfig: TranslationSession.Configuration?
    @State private var preparingLanguage: String?
    #endif

    /// Model grid cards: 中文 split into 简体中文 / 繁体中文 with
    /// separate installed + enabled state.
    private var gridLanguages: [AISubtitleLanguage] {
        var list: [AISubtitleLanguage] = []
        for lang in AISubtitleLanguage.all {
            if lang.id == "zh" {
                list.append(.init(id: "zh-Hans", name: "简体中文", localeId: "zh_CN"))
                list.append(.init(id: "zh-Hant", name: "繁体中文", localeId: "zh_HK"))
            } else if lang.id != "yue" {
                list.append(lang)
            }
        }
        return list
    }
    private var enabledLanguages: Set<String> {
        var set = Set(enabledLanguagesRaw.split(separator: ",").map(String.init))
        // Migrate old single 中文 (zh) enablement to both cards.
        if set.contains("zh") { set.insert("zh-Hans"); set.insert("zh-Hant") }
        return set
    }
    private func toggleEnabled(_ id: String) {
        var set = enabledLanguages
        if set.contains(id) { set.remove(id) } else { set.insert(id) }
        // Keep canonical order; never store an empty selection.
        let ordered = gridLanguages.map(\.id).filter { set.contains($0) }
        enabledLanguagesRaw = (ordered.isEmpty ? ["en", "ja"] : ordered).joined(separator: ",")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("AI 字幕", systemImage: "sparkles")
                            .font(.title2.weight(.semibold))
                        Text("端侧语音识别与翻译模型由系统管理，只在本机运行。")
                            .higFootnote()
                    }

                    GroupBox {
                        HStack(spacing: 12) {
                            Image(systemName: "character.bubble")
                                .font(.title3)
                                .accessibilityHidden(true)
                            Text("将字幕翻译为").font(.body)
                            Spacer()
                            // The picker itself shows the selected
                            // language; no second value label.
                            Picker("将字幕翻译为", selection: $targetLanguage) {
                                Text("简体中文").tag("zh-Hans")
                                Text("繁体中文").tag("zh-Hant")
                            }
                            .labelsHidden()
                            .frame(minHeight: 44)
                            .accessibilityLabel("将字幕翻译为")
                        }
                        Divider().padding(.vertical, 6)
                        Toggle("默认开启翻译", isOn: $defaultTranslateEnabled)
                            .font(.body)
                            .frame(minHeight: 44)
                        Text("打开视频先预热字幕管线并立即播放，字幕随后跟上，不会默认暂停等待。")
                            .higFootnote()
                        Divider().padding(.vertical, 6)
                        Toggle("显示源语言字幕", isOn: $showOriginalSubtitle)
                            .font(.body)
                            .frame(minHeight: 44)
                        Text("关闭后只显示翻译后的中文字幕。")
                            .higFootnote()
                        Divider().padding(.vertical, 6)
                        NavigationLink {
                            PregenSubtitleManageView(bridge: bridge, isPushed: true)
                        } label: {
                            HStack {
                                Text("字幕管理")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Spacer()
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .accessibilityHint("管理本机已生成的字幕")
                        VStack(alignment: .leading, spacing: 6) {
                            Text("点开管理本机已生成的字幕（模型等级、删除）。")
                            Text("预生成只在播放器点「生成字幕」时进行，不会自动生成。")
                        }
                        .higFootnote()
                        Divider().padding(.vertical, 6)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("实时字幕：苹果端侧流式识别，边播边出字幕；模型由系统管理。")
                            Text("Whisper 只用于预生成字幕；已有本机预生成字幕时优先显示它。")
                        }
                        .higFootnote()
                    }

                    GroupBox {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("分段模型（预生成字幕）").font(.body.weight(.semibold))
                                Text("Whisper 所选模型只用于预生成字幕。")
                                    .higFootnote()
                                Toggle("任务小窗", isOn: $pregenPiPEnabled)
                                    .font(.body)
                                    .frame(minHeight: 44)
                                    .onChange(of: pregenPiPEnabled) { _, on in
                                        PregenManager.shared.autoPiPToggleChanged(enabled: on)
                                    }
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("默认开启：只要有活动生成任务就自动浮出任务小窗保活，任务结束/取消后自动关闭。")
                                    Text("如果关闭此开关，切到后台无法保持生成任务持续运行，任务可能被系统挂起/中断（仍可手动点小窗图标开启保活）。")
                                    Text("视频小窗始终只能手动开启，且优先于任务小窗。")
                                }
                                .higFootnote()
                                Text("预生成引擎").font(.body)
                                Picker("预生成引擎", selection: $pregenEngine) {
                                    Text("Whisper.cpp").tag("whispercpp")
                                    Text("WhisperKit").tag("whisperkit")
                                }
                                .pickerStyle(.segmented)
                                .frame(minHeight: 44)
                                .accessibilityLabel("预生成引擎")
                                Text(pregenEngine == "whisperkit"
                                     ? "WhisperKit（CoreML 神经引擎，v1.2.0）：首次生成自动下载对应模型，整段消失问题已修复；与 Whisper.cpp 二选一，不冲突。"
                                     : "Whisper.cpp：使用下面已下载的 ggml 模型 + CoreML 加速包。")
                                    .higFootnote()
                                ForEach(WhisperModel.allCases) { model in
                                    HStack(spacing: 10) {
                                        Button {
                                            whisperModelRaw = model.rawValue
                                            WhisperRecognizer.releaseShared()
                                            WhisperRecognizer.prewarm()
                                        } label: {
                                            Image(systemName: whisperModelRaw == model.rawValue
                                                  ? "checkmark.circle.fill" : "circle")
                                                .font(.title3)
                                                .foregroundStyle(whisperModelRaw == model.rawValue
                                                                 ? Color.accentColor : Color.secondary)
                                                .higTouchTarget()
                                        }
                                        .accessibilityLabel("选择 \(model.displayName) 模型")
                                        .accessibilityHint(whisperModelRaw == model.rawValue
                                                           ? "当前已选择" : "点按选择此模型")
                                        .accessibilityAddTraits(whisperModelRaw == model.rawValue
                                                                ? AccessibilityTraits.isSelected
                                                                : AccessibilityTraits())
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(model.displayName).font(.body)
                                            Text("\(model.approxSize) · \(model.note)"
                                                 + (whisperModel.downloadedModels.contains(model)
                                                    ? " · 已下载 \(whisperModel.sizeText(for: model))" : ""))
                                                .higFootnote()
                                            Label {
                                                Text(whisperModel.coremlModels.contains(model)
                                                     ? "CoreML 加速：已启用（神经引擎）"
                                                     : "CoreML 加速：未下载（\(model.coremlZipSize)，CPU 识别）")
                                                    .foregroundStyle(.primary)
                                            } icon: {
                                                Image(systemName: whisperModel.coremlModels.contains(model)
                                                      ? "checkmark.circle.fill" : "arrow.down.circle")
                                                    .foregroundStyle(whisperModel.coremlModels.contains(model)
                                                                     ? Color.green : Color.secondary)
                                                    .accessibilityHidden(true)
                                            }
                                            .font(.footnote)
                                            .lineSpacing(3)
                                        }
                                        Spacer()
                                        if whisperModel.downloadingModel == model,
                                           let progress = whisperModel.progress {
                                            VStack(alignment: .trailing, spacing: 4) {
                                                ProgressView(value: progress)
                                                    .frame(minWidth: 80)
                                                    .accessibilityLabel("正在下载 \(model.displayName) 模型")
                                                    .accessibilityValue("\(Int(progress * 100))%")
                                                Text("\(whisperModel.downloadingStage) \(Int(progress * 100))%")
                                                    .font(.footnote)
                                                    .foregroundStyle(.secondary)
                                                    .multilineTextAlignment(.trailing)
                                            }
                                            Button {
                                                whisperModel.cancelDownload()
                                            } label: {
                                                Text("取消")
                                                    .font(.footnote)
                                                    .higTouchTarget()
                                            }
                                            .accessibilityLabel("取消下载 \(model.displayName) 模型")
                                        } else if whisperModel.downloadedModels.contains(model)
                                                    && !whisperModel.coremlModels.contains(model) {
                                            VStack(spacing: 0) {
                                                Button {
                                                    whisperModel.download(model)
                                                } label: {
                                                    Text("下载加速包")
                                                        .font(.footnote.weight(.semibold))
                                                        .higTouchTarget()
                                                }
                                                .disabled(whisperModel.progress != nil)
                                                .accessibilityLabel("下载 \(model.displayName) 的 CoreML 加速包，\(model.coremlZipSize)")
                                                Button(role: .destructive) {
                                                    modelPendingDeletion = model
                                                } label: {
                                                    Text("删除")
                                                        .font(.footnote)
                                                        .higTouchTarget()
                                                }
                                                .accessibilityLabel("删除 \(model.displayName) 模型")
                                            }
                                        } else if whisperModel.downloadedModels.contains(model) {
                                            Button(role: .destructive) {
                                                modelPendingDeletion = model
                                            } label: {
                                                Text("删除")
                                                    .font(.footnote)
                                                    .higTouchTarget()
                                            }
                                            .accessibilityLabel("删除 \(model.displayName) 模型")
                                        } else {
                                            Button {
                                                whisperModel.download(model)
                                            } label: {
                                                Text("下载")
                                                    .font(.footnote.weight(.semibold))
                                                    .higTouchTarget()
                                            }
                                            .disabled(whisperModel.progress != nil)
                                            .accessibilityLabel("下载 \(model.displayName) 模型，\(model.approxSize)")
                                        }
                                    }
                                }
                                if !whisperModel.errorText.isEmpty {
                                    Label {
                                        Text(whisperModel.errorText)
                                            .foregroundStyle(.primary)
                                    } icon: {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.red)
                                            .accessibilityHidden(true)
                                    }
                                    .font(.footnote)
                                    .lineSpacing(3)
                                }
                                Divider()
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("本机字幕缓存").font(.body)
                                        Text(pregenCacheText).higFootnote()
                                    }
                                    Spacer()
                                    Button(role: .destructive) {
                                        confirmClearCache = true
                                    } label: {
                                        Text("清空缓存")
                                            .font(.footnote)
                                            .higTouchTarget()
                                    }
                                    .accessibilityHint("删除全部本机预生成字幕")
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("模型与 CoreML 加速包从 whisper.cpp 官方 HuggingFace 下载，只存本机；识别在本机运行，不上传音频。")
                                    Text("CoreML 把编码器放到神经引擎，明显提速；加速包缺失或失败时自动用 CPU。")
                                    Text("whisper.cpp / Whisper 模型 / SwiftWhisper 均为 MIT 许可。")
                                }
                                .higFootnote()
                            }
                        }
                        .onAppear { whisperModel.refresh(); pregenCacheText = PregenSubtitleCache.usageText }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("端侧识别与翻译模型").font(.headline)
                        Text("状态来自系统 AssetInventory 与翻译语言可用性；点卡片启用或停用该语言。")
                            .higFootnote()
                    }
                    // One column at accessibility Dynamic Type
                    // sizes so card text never squeezes.
                    LazyVGrid(columns: dynamicTypeSize.isAccessibilitySize
                              ? [GridItem(.flexible(), spacing: 12)]
                              : [GridItem(.adaptive(minimum: 160), spacing: 12)],
                              spacing: 12) {
                        ForEach(gridLanguages) { lang in
                            modelCard(lang)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("下载会预留该语言并安装系统模型；已启用语言会自动保持预留。")
                        Text("系统模型无法在 App 内删除，长期不用时系统自行清理。")
                    }
                    .higFootnote()
                }
                .padding(20)
            }
            .navigationTitle("AI 字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sensoryFeedback(.selection, trigger: enabledLanguagesRaw)
            .sensoryFeedback(.selection, trigger: whisperModelRaw)
            .task { await refreshStates() }
            .onChange(of: targetLanguage) { _ in
                // Translation-model state is per target script.
                states = [:]
                Task { await refreshStates() }
            }
            .alert("AI 字幕模型", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
            .confirmationDialog(
                "清空本机字幕缓存？",
                isPresented: $confirmClearCache, titleVisibility: .visible) {
                Button("清空缓存", role: .destructive) {
                    PregenSubtitleCache.clearAll()
                    pregenCacheText = PregenSubtitleCache.usageText
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("当前缓存：\(pregenCacheText)。将删除全部本机预生成字幕，之后需在播放器里重新生成；不影响视频本身、服务端和已下载的模型。")
            }
            .confirmationDialog(
                "删除 Whisper 模型？",
                isPresented: Binding(
                    get: { modelPendingDeletion != nil },
                    set: { if !$0 { modelPendingDeletion = nil } }),
                titleVisibility: .visible,
                presenting: modelPendingDeletion) { model in
                Button("删除 \(model.displayName)", role: .destructive) {
                    whisperModel.deleteModel(model)
                    modelPendingDeletion = nil
                }
                Button("取消", role: .cancel) { modelPendingDeletion = nil }
            } message: { model in
                Text("将删除 \(model.displayName) 模型"
                     + (whisperModel.coremlModels.contains(model)
                        ? "及 CoreML 加速包" : "")
                     + "。再次使用需重新下载模型（\(model.approxSize)）"
                     + (whisperModel.coremlModels.contains(model)
                        ? "和加速包（\(model.coremlZipSize)）" : "")
                     + "；已生成的本机字幕不受影响。")
            }
            #if canImport(Translation)
            .translationTask(prepareConfig) { session in
                // System download prompt for the translation model.
                try? await session.prepareTranslation()
                await MainActor.run {
                    if let lang = preparingLanguage { downloading.remove(lang) }
                    preparingLanguage = nil
                    prepareConfig = nil
                }
                await refreshStates()
            }
            #endif
        }
    }

    @ViewBuilder
    private func modelCard(_ lang: AISubtitleLanguage) -> some View {
        let state = states[lang.id] ?? .checking
        let enabled = enabledLanguages.contains(lang.id)
        VStack(alignment: .leading, spacing: 8) {
            // The toggle area is a real Button (VoiceOver selected
            // trait); the 下载 button below stays separate so the
            // two actions never nest.
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    toggleEnabled(lang.id)
                }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top) {
                        Text(lang.name).font(.headline)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        Spacer()
                        // Green check = downloaded AND enabled only
                        // (user 2026-12-22); installed-but-disabled
                        // shows no check.
                        if enabled && state == .downloaded {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green).font(.title3)
                                .accessibilityHidden(true)
                        } else if enabled {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(Color.accentColor).font(.title3)
                                .accessibilityHidden(true)
                        }
                    }
                    Text(stateText(state))
                        .font(.footnote).foregroundStyle(.secondary)
                    Text(enabled ? "已启用" : "未启用")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(enabled ? Color.primary : Color.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(lang.name)，\(stateText(state))，\(enabled ? "已启用" : "未启用")")
            .accessibilityHint(enabled ? "点按停用该语言" : "点按启用该语言")
            .accessibilityAddTraits(enabled
                                    ? AccessibilityTraits.isSelected
                                    : AccessibilityTraits())
            HStack {
                Spacer()
                if downloading.contains(lang.id) {
                    ProgressView().controlSize(.small)
                        .accessibilityHidden(true)
                    Text("下载中").font(.footnote).foregroundStyle(.secondary)
                        .accessibilityLabel("正在下载\(lang.name)系统模型")
                } else if state == .downloaded {
                    Text("系统管理").font(.footnote).foregroundStyle(.secondary)
                } else if state == .notDownloaded {
                    Button {
                        downloadModel(lang)
                    } label: {
                        Text("下载")
                            .font(.footnote.weight(.semibold))
                            .higTouchTarget()
                    }
                    .accessibilityLabel("下载\(lang.name)系统模型")
                }
            }
            .frame(minHeight: 44)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .stroke(enabled ? Color.accentColor : Color.primary.opacity(0.08),
                    lineWidth: enabled ? 1.5 : 1))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: enabled)
    }

    private func stateText(_ state: AIModelState) -> String {
        switch state {
        case .checking: return "检查中…"
        case .downloaded: return "已安装"
        case .notDownloaded: return "可下载"
        case .unsupported: return "此设备不支持"
        }
    }

    // MARK: - Real system model state

    private func refreshStates() async {
        await ensureEnabledReservations()
        for lang in gridLanguages {
            states[lang.id] = await modelState(lang)
        }
        // Downloaded alone does not enable (user 2026-12-22):
        // player menu shows only downloaded AND checked.
    }

    /// Keep enabled languages reserved/installed. AssetInventory
    /// reservations are capped (maximumReservedLocales) and
    /// release(reservedLocale:) on current iOS can drop every
    /// locale back to 可下载, so this app never releases; instead
    /// it re-reserves enabled languages (in grid order, within the
    /// cap) and reinstalls any that went missing.
    private func ensureEnabledReservations() async {
        guard #available(iOS 26, *), SpeechTranscriber.isAvailable else { return }
        let enabled = gridLanguages.filter { enabledLanguages.contains($0.id) }
        var reserved = await AssetInventory.reservedLocales
        for lang in enabled {
            guard let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale(identifier: lang.localeId)) else { continue }
            let already = reserved.contains {
                $0.identifier(.bcp47) == locale.identifier(.bcp47)
            }
            if !already {
                if reserved.count >= AssetInventory.maximumReservedLocales {
                    AppLog.write("subtitle", "reservation cap reached max=\(AssetInventory.maximumReservedLocales) skip=\(lang.id)")
                    continue
                }
                _ = try? await AssetInventory.reserve(locale: locale)
                reserved = await AssetInventory.reservedLocales
                AppLog.write("subtitle", "re-reserved lang=\(lang.id) reserved=\(reserved.count)")
            }
            // Reinstall if the asset vanished (e.g. after a release).
            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            if await AssetInventory.status(forModules: [transcriber]) == .supported,
               let request = try? await AssetInventory.assetInstallationRequest(
                   supporting: [transcriber]) {
                AppLog.write("subtitle", "reinstalling speech model lang=\(lang.id)")
                try? await request.downloadAndInstall()
            }
        }
    }

    private func modelState(_ lang: AISubtitleLanguage) async -> AIModelState {
        // 简体/繁体 cards: judge the card by its own script, not by
        // translation into the currently selected target (zh-Hans ->
        // zh-Hant may be unsupported and must not mark 简体中文
        // unsupported when its recognition model is installed).
        let cardTarget = (lang.id == "zh-Hans" || lang.id == "zh-Hant")
            ? lang.id : targetLanguage
        let status = await AIModelStatus.fetch(langId: lang.id, target: cardTarget)
        // Recognition and translation are separate components: if
        // either works, the card is usable, never 此设备不支持.
        if status.speech == .installed { return .downloaded }
        if status.translation == .installed || status.translation == .notNeeded {
            return status.speech == .unsupported ? .downloaded : .notDownloaded
        }
        if status.speech == .unsupported && status.translation == .unsupported {
            return .unsupported
        }
        return .notDownloaded
    }

    @available(iOS 26, *)
    private static func assetState(localeId: String) async -> String? {
        guard SpeechTranscriber.isAvailable else { return nil }
        guard let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: localeId)) else { return "unsupported" }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return "installed"
        case .downloading: return "downloading"
        case .supported: return "supported"
        case .unsupported: return "unsupported"
        @unknown default: return nil
        }
    }

    // MARK: - Download / delete (system-managed, never faked)

    private func downloadModel(_ lang: AISubtitleLanguage) {
        guard !downloading.contains(lang.id) else { return }
        downloading.insert(lang.id)
        if !enabledLanguages.contains(lang.id) { toggleEnabled(lang.id) }
        // Warm the recognizer this app actually uses.
        _ = SFSpeechRecognizer(locale: Locale(identifier: lang.localeId))?
            .supportsOnDeviceRecognition
        Task {
            if #available(iOS 26, *) {
                await Self.downloadAsset(localeId: lang.localeId)
            }
            await MainActor.run {
                #if canImport(Translation)
                let sourceId = AIModelStatus.translationSourceId(for: lang.id)
                if sourceId == targetLanguage {
                    // Same script (e.g. 中文原声→简体): no model needed.
                    downloading.remove(lang.id)
                    Task { await refreshStates() }
                } else {
                    // Triggers the system translation-model download
                    // prompt for this target script.
                    preparingLanguage = lang.id
                    prepareConfig = TranslationSession.Configuration(
                        source: Locale.Language(identifier: sourceId),
                        target: Locale.Language(identifier: targetLanguage))
                }
                #else
                downloading.remove(lang.id)
                Task { await refreshStates() }
                #endif
            }
        }
    }

    @available(iOS 26, *)
    private static func downloadAsset(localeId: String) async {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale(identifier: localeId)) else { return }
        _ = try? await AssetInventory.reserve(locale: locale)
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let request = try? await AssetInventory.assetInstallationRequest(
            supporting: [transcriber]) {
            try? await request.downloadAndInstall()
        }
    }

}

/// 设置 › 字幕管理: manage page only (no auto switch).
/// Generation happens solely from the player's 生成字幕 button;
/// normal playback always uses Apple streaming realtime.
/// Build 40: renamed from 预生成字幕; batch select for
/// multi-file SRT share + batch delete (local tracks only).
struct PregenSubtitleManageView: View {
    var bridge: WebBridge? = nil
    /// True when pushed from 设置 › AI 字幕 (the outer
    /// NavigationStack provides the back button); false when
    /// presented directly as a sheet, which needs its own stack
    /// and 关闭 button.
    var isPushed: Bool = false
    @State private var localTracks: [PregenSubtitleCache.Entry] = []
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var shareURLs: [URL] = []
    @State private var confirmBatchDelete = false
    @State private var confirmClearAll = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedEntries: [PregenSubtitleCache.Entry] {
        localTracks.filter { selected.contains($0.key) }
    }
    private func exitSelecting() {
        withAnimation(reduceMotion ? nil : .default) {
            selecting = false
            selected = []
            shareURLs = []
        }
    }
    private func refreshShareURLs() {
        shareURLs = selecting
            ? PregenSubtitleCache.exportSRTs(entries: selectedEntries)
            : []
    }
    private func toggleSelection(_ entry: PregenSubtitleCache.Entry) {
        withAnimation(reduceMotion ? nil : .default) {
            if selected.contains(entry.key) {
                selected.remove(entry.key)
            } else {
                selected.insert(entry.key)
            }
        }
        refreshShareURLs()
    }
    private func trackTitle(_ entry: PregenSubtitleCache.Entry) -> String {
        entry.meta?.title ?? "（旧缓存）"
    }
    private func trackDetail(_ entry: PregenSubtitleCache.Entry) -> String {
        "\(entry.meta.map { $0.model.capitalized + " 模型" } ?? "模型未知") · \(entry.cues) 句 · \(String(format: "%.1f", Double(entry.bytes) / 1_000_000)) MB"
    }

    var body: some View {
        // No inner NavigationStack when pushed: the outer stack
        // shows the back button and this view's toolbar items.
        if isPushed {
            content
        } else {
            NavigationStack {
                content
            }
        }
    }

    private var content: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("字幕不会自动生成：只有在播放器里点「生成字幕」才会暂停播放、用 Whisper 转写完整音频并逐句翻译、显示生成进度。")
                    Text("正常播放始终使用苹果流式实时字幕。")
                    Text("生成的字幕只保存在本机，不上传服务端。")
                }
                .higFootnote()
            }
            Section("本机字幕（\(localTracks.count)）") {
                if localTracks.isEmpty {
                    ContentUnavailableView {
                        Label("暂无本机字幕", systemImage: "captions.bubble")
                    } description: {
                        Text("在播放器中点「生成字幕」后，生成的字幕会保存在本机并显示在这里。")
                    } actions: {
                        Button {
                            dismiss()
                        } label: {
                            Text(isPushed ? "返回" : "关闭")
                                .higTouchTarget()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                    .listRowSeparator(.hidden)
                }
                ForEach(localTracks) { entry in
                    Group {
                        if selecting {
                            Button {
                                toggleSelection(entry)
                            } label: {
                                trackRow(entry)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(trackTitle(entry))，\(trackDetail(entry))")
                            .accessibilityHint(selected.contains(entry.key)
                                               ? "点按取消选择" : "点按选择")
                            .accessibilityAddTraits(selected.contains(entry.key)
                                                    ? AccessibilityTraits.isSelected
                                                    : AccessibilityTraits())
                        } else {
                            trackRow(entry)
                        }
                    }
                    .swipeActions {
                        if !selecting {
                            Button("删除", role: .destructive) {
                                PregenSubtitleCache.delete(key: entry.key)
                                localTracks = PregenSubtitleCache.listLocal()
                            }
                        }
                    }
                }
                if !localTracks.isEmpty && !selecting {
                    Button(role: .destructive) {
                        confirmClearAll = true
                    } label: {
                        Text("清空本机字幕")
                            .frame(maxWidth: .infinity, minHeight: 44,
                                   alignment: .leading)
                            .contentShape(Rectangle())
                    }
                }
            }
        }
        .navigationTitle("字幕管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if selecting || !isPushed {
                ToolbarItem(placement: .cancellationAction) {
                    if selecting {
                        Button("取消") { exitSelecting() }
                    } else {
                        Button("关闭") { dismiss() }
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if selecting {
                    Button(selected.count == localTracks.count
                           && !localTracks.isEmpty ? "取消全选" : "全选") {
                        withAnimation(reduceMotion ? nil : .default) {
                            if selected.count == localTracks.count {
                                selected = []
                            } else {
                                selected = Set(localTracks.map(\.key))
                            }
                        }
                        refreshShareURLs()
                    }
                } else if !localTracks.isEmpty {
                    Button("批量操作") {
                        withAnimation(reduceMotion ? nil : .default) {
                            selecting = true
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                HStack(spacing: 16) {
                    Text("已选 \(selected.count) 部")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    ShareLink(items: shareURLs) {
                        Label("分享", systemImage: "square.and.arrow.up")
                            .higTouchTarget()
                    }
                    .disabled(shareURLs.isEmpty)
                    .accessibilityLabel("分享所选 \(selected.count) 部字幕 SRT")
                    Button(role: .destructive) {
                        confirmBatchDelete = true
                    } label: {
                        Label("删除", systemImage: "trash")
                            .higTouchTarget()
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("删除所选 \(selected.count) 部字幕")
                }
                .padding(.horizontal, 16).padding(.vertical, 4)
                .background(.bar)
            }
        }
        .sensoryFeedback(.selection, trigger: selected)
        .confirmationDialog(
            "删除所选 \(selected.count) 部本机字幕？",
            isPresented: $confirmBatchDelete, titleVisibility: .visible) {
            Button("删除 \(selected.count) 部", role: .destructive) {
                for key in selected {
                    PregenSubtitleCache.delete(key: key)
                }
                localTracks = PregenSubtitleCache.listLocal()
                exitSelecting()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除本机保存的字幕文件，不影响视频本身和服务端。")
        }
        .confirmationDialog(
            "清空全部 \(localTracks.count) 部本机字幕？",
            isPresented: $confirmClearAll, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                PregenSubtitleCache.clearAll()
                localTracks = []
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除本机保存的字幕文件，不影响视频本身和服务端。")
        }
        .task { localTracks = PregenSubtitleCache.listLocal() }
    }

    @ViewBuilder
    private func trackRow(_ entry: PregenSubtitleCache.Entry) -> some View {
        HStack(spacing: 10) {
            if selecting {
                Image(systemName: selected.contains(entry.key)
                      ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected.contains(entry.key)
                                     ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(trackTitle(entry)).font(.body).lineLimit(2)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Text(trackDetail(entry))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if !selecting, let srt = PregenSubtitleCache.exportSRT(entry: entry) {
                ShareLink(item: srt) {
                    Image(systemName: "square.and.arrow.up")
                        .higTouchTarget()
                }
                .accessibilityLabel("分享字幕 SRT")
                .accessibilityHint(trackTitle(entry))
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}
