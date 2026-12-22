import SwiftUI
import Speech
#if canImport(Translation)
import Translation
#endif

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
                            .font(.footnote).foregroundColor(.secondary)
                    }

                    GroupBox {
                        HStack(spacing: 12) {
                            Image(systemName: "character.bubble").font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("将字幕翻译为").font(.body)
                                Text(targetLanguage == "zh-Hant" ? "繁体中文" : "简体中文")
                                    .font(.subheadline).foregroundColor(.orange)
                            }
                            Spacer()
                            Picker("将字幕翻译为", selection: $targetLanguage) {
                                Text("简体中文").tag("zh-Hans")
                                Text("繁体中文").tag("zh-Hant")
                            }
                            .labelsHidden()
                        }
                        Divider().padding(.vertical, 6)
                        Toggle("默认开启翻译", isOn: $defaultTranslateEnabled)
                            .font(.footnote).foregroundColor(.secondary)
                        Divider().padding(.vertical, 6)
                        Toggle("显示源语言字幕", isOn: $showOriginalSubtitle)
                        Divider().padding(.vertical, 6)
                        NavigationLink {
                            PregenSubtitleManageView(bridge: bridge)
                        } label: {
                            HStack {
                                Text("字幕管理").foregroundColor(.primary)
                                Spacer()
                                Text("管理")
                                    .font(.footnote).foregroundColor(.secondary)
                            }
                        }
                        Text("点开管理本机已生成的字幕（模型等级、删除）；预生成只在播放器点「生成字幕」时进行，不会自动生成。")
                            .font(.footnote).foregroundColor(.secondary)
                        Text("关闭后只显示翻译后的中文字幕。")
                            .font(.footnote).foregroundColor(.secondary)
                        Text("打开视频先预热字幕管线并立即播放，字幕随后跟上，不会默认暂停等待。")
                            .font(.footnote).foregroundColor(.secondary)
                        Divider().padding(.vertical, 6)
                        Text("实时字幕：苹果端侧流式识别，边播边出字幕；模型由系统管理。Whisper 只用于预生成字幕。")
                            .font(.footnote).foregroundColor(.secondary)
                        Text("已有本机预生成字幕时优先显示它。")
                            .font(.footnote).foregroundColor(.secondary)
                    }

                    GroupBox {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("分段模型（预生成字幕）").font(.body.weight(.semibold))
                                Text("Whisper 所选模型只用于预生成字幕。")
                                    .font(.footnote).foregroundColor(.secondary)
                                Toggle("任务小窗", isOn: $pregenPiPEnabled)
                                    .onChange(of: pregenPiPEnabled) { _, on in
                                        PregenManager.shared.autoPiPToggleChanged(enabled: on)
                                    }
                                Text("默认开启：只要有活动生成任务就自动浮出任务小窗保活，任务结束/取消后自动关闭。如果关闭此开关，切到后台无法保持生成任务持续运行，任务可能被系统挂起/中断（仍可手动点小窗图标开启保活）。视频小窗始终只能手动开启，且优先于任务小窗。")
                                    .font(.footnote).foregroundColor(.secondary)
                                Picker("预生成引擎", selection: $pregenEngine) {
                                    Text("Whisper.cpp").tag("whispercpp")
                                    Text("WhisperKit").tag("whisperkit")
                                }
                                .pickerStyle(.segmented)
                                Text(pregenEngine == "whisperkit"
                                     ? "WhisperKit（CoreML 神经引擎，v1.2.0）：首次生成自动下载对应模型，整段消失问题已修复；与 Whisper.cpp 二选一，不冲突。"
                                     : "Whisper.cpp：使用下面已下载的 ggml 模型 + CoreML 加速包。")
                                    .font(.footnote).foregroundColor(.secondary)
                                ForEach(WhisperModel.allCases) { model in
                                    HStack(spacing: 10) {
                                        Button {
                                            whisperModelRaw = model.rawValue
                                            WhisperRecognizer.releaseShared()
                                            WhisperRecognizer.prewarm()
                                        } label: {
                                            Image(systemName: whisperModelRaw == model.rawValue
                                                  ? "checkmark.circle.fill" : "circle")
                                                .foregroundColor(whisperModelRaw == model.rawValue
                                                                 ? .accentColor : .secondary)
                                        }
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(model.displayName).font(.body)
                                            Text("\(model.approxSize) · \(model.note)"
                                                 + (whisperModel.downloadedModels.contains(model)
                                                    ? " · 已下载 \(whisperModel.sizeText(for: model))" : ""))
                                                .font(.footnote).foregroundColor(.secondary)
                                            Text(whisperModel.coremlModels.contains(model)
                                                 ? "CoreML 加速：已启用（神经引擎）"
                                                 : "CoreML 加速：未下载（\(model.coremlZipSize)，CPU 识别）")
                                                .font(.footnote)
                                                .foregroundColor(whisperModel.coremlModels.contains(model) ? .green : .secondary)
                                        }
                                        Spacer()
                                        if whisperModel.downloadingModel == model,
                                           let progress = whisperModel.progress {
                                            VStack(spacing: 4) {
                                                ProgressView(value: progress).frame(width: 80)
                                                Text("\(whisperModel.downloadingStage) \(Int(progress * 100))%").font(.caption)
                                            }
                                            Button("取消") { whisperModel.cancelDownload() }.font(.footnote)
                                        } else if whisperModel.downloadedModels.contains(model)
                                                    && !whisperModel.coremlModels.contains(model) {
                                            VStack(spacing: 4) {
                                                Button("下载加速包") { whisperModel.download(model) }
                                                    .font(.footnote.weight(.semibold))
                                                    .disabled(whisperModel.progress != nil)
                                                Button("删除", role: .destructive) {
                                                    whisperModel.deleteModel(model)
                                                }.font(.footnote)
                                            }
                                        } else if whisperModel.downloadedModels.contains(model) {
                                            Button("删除", role: .destructive) {
                                                whisperModel.deleteModel(model)
                                            }.font(.footnote)
                                        } else {
                                            Button("下载") { whisperModel.download(model) }
                                                .font(.footnote.weight(.semibold))
                                                .disabled(whisperModel.progress != nil)
                                        }
                                    }
                                }
                                if !whisperModel.errorText.isEmpty {
                                    Text(whisperModel.errorText).font(.footnote).foregroundColor(.red)
                                }
                                Divider()
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("本机字幕缓存").font(.body)
                                        Text(pregenCacheText).font(.footnote).foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Button("清空缓存", role: .destructive) {
                                        PregenSubtitleCache.clearAll()
                                        pregenCacheText = PregenSubtitleCache.usageText
                                    }.font(.footnote)
                                }
                                Text("模型与 CoreML 加速包从 whisper.cpp 官方 HuggingFace 下载，只存本机；识别在本机运行，不上传音频。CoreML 把编码器放到神经引擎，明显提速；加速包缺失或失败时自动用 CPU。whisper.cpp / Whisper 模型 / SwiftWhisper 均为 MIT 许可。")
                                    .font(.footnote).foregroundColor(.secondary)
                            }
                        }
                        .onAppear { whisperModel.refresh(); pregenCacheText = PregenSubtitleCache.usageText }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("端侧识别与翻译模型").font(.headline)
                        Text("状态来自系统 AssetInventory 与翻译语言可用性；点卡片启用或停用该语言。")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12)], spacing: 12) {
                        ForEach(gridLanguages) { lang in
                            modelCard(lang)
                        }
                    }
                    Text("下载会预留该语言并安装系统模型。已启用语言会自动保持预留；系统模型无法在 App 内删除，长期不用时系统自行清理。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                .padding(20)
            }
            .navigationTitle("AI 字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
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
            HStack(alignment: .top) {
                Text(lang.name).font(.headline)
                Spacer()
                // Green check = downloaded AND enabled only
                // (user 2026-12-22); installed-but-disabled
                // shows no check.
                if enabled && state == .downloaded {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green).font(.title3)
                } else if enabled {
                    Image(systemName: "checkmark.circle")
                        .foregroundColor(.accentColor).font(.title3)
                }
            }
            Text(stateText(state))
                .font(.footnote).foregroundColor(.secondary)
            HStack {
                Text(enabled ? "已启用" : "未启用")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(enabled ? .accentColor : .secondary)
                Spacer()
                if downloading.contains(lang.id) {
                    ProgressView().controlSize(.small)
                    Text("下载中").font(.footnote).foregroundColor(.secondary)
                } else if state == .downloaded {
                    Text("系统管理").font(.footnote).foregroundColor(.secondary)
                } else if state == .notDownloaded {
                    Button("下载") { downloadModel(lang) }
                        .font(.footnote.weight(.semibold))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .stroke(enabled ? Color.accentColor : Color.primary.opacity(0.08),
                    lineWidth: enabled ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture { toggleEnabled(lang.id) }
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
    @State private var localTracks: [PregenSubtitleCache.Entry] = []
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var shareURLs: [URL] = []
    @State private var confirmBatchDelete = false
    @State private var confirmClearAll = false
    @Environment(\.dismiss) private var dismiss

    private var selectedEntries: [PregenSubtitleCache.Entry] {
        localTracks.filter { selected.contains($0.key) }
    }
    private func exitSelecting() {
        selecting = false
        selected = []
        shareURLs = []
    }
    private func refreshShareURLs() {
        shareURLs = selecting
            ? PregenSubtitleCache.exportSRTs(entries: selectedEntries)
            : []
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("字幕不会自动生成：只有在播放器里点「生成字幕」才会暂停播放、用 Whisper 转写完整音频并逐句翻译、显示生成进度。正常播放始终使用苹果流式实时字幕。生成的字幕只保存在本机，不上传服务端。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Section("本机字幕（\(localTracks.count)）") {
                    if localTracks.isEmpty {
                        Text("暂无本机字幕").foregroundColor(.secondary)
                    }
                    ForEach(localTracks) { entry in
                      HStack(spacing: 10) {
                        if selecting {
                            Image(systemName: selected.contains(entry.key)
                                  ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(selected.contains(entry.key)
                                                 ? .accentColor : .secondary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.meta?.title ?? "（旧缓存）").font(.body).lineLimit(2)
                            Text("\(entry.meta.map { $0.model.capitalized + " 模型" } ?? "模型未知") · \(entry.cues) 句 · \(String(format: "%.1f", Double(entry.bytes) / 1_000_000)) MB")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                        Spacer()
                        if !selecting, let srt = PregenSubtitleCache.exportSRT(entry: entry) {
                            ShareLink(item: srt) {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .accessibilityLabel("分享字幕 SRT")
                        }
                      }
                      .contentShape(Rectangle())
                      .onTapGesture {
                          guard selecting else { return }
                          if selected.contains(entry.key) {
                              selected.remove(entry.key)
                          } else {
                              selected.insert(entry.key)
                          }
                          refreshShareURLs()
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
                        Button("清空本机字幕", role: .destructive) {
                            confirmClearAll = true
                        }
                    }
                }
            }
            .navigationTitle("字幕管理")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if selecting {
                        Button("取消") { exitSelecting() }
                    } else {
                        Button("关闭") { dismiss() }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if selecting {
                        Button(selected.count == localTracks.count
                               && !localTracks.isEmpty ? "取消全选" : "全选") {
                            if selected.count == localTracks.count {
                                selected = []
                            } else {
                                selected = Set(localTracks.map(\.key))
                            }
                            refreshShareURLs()
                        }
                    } else if !localTracks.isEmpty {
                        Button("批量操作") { selecting = true }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    HStack(spacing: 16) {
                        Text("已选 \(selected.count) 部")
                            .font(.footnote).foregroundColor(.secondary)
                        Spacer()
                        ShareLink(items: shareURLs) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        .disabled(shareURLs.isEmpty)
                        Button(role: .destructive) {
                            confirmBatchDelete = true
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .disabled(selected.isEmpty)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.bar)
                }
            }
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
    }
}
