import SwiftUI
import Speech
import UniformTypeIdentifiers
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
        // 更多 (Scott 2026-12-24): every other language the
        // system may support; actual support/download state
        // is judged per device by LanguageAvailability +
        // SpeechTranscriber (AIModelStatus), unsupported
        // ones are hidden in the 更多 list.
        .init(id: "nl", name: "荷兰语", localeId: "nl_NL"),
        .init(id: "pl", name: "波兰语", localeId: "pl_PL"),
        .init(id: "tr", name: "土耳其语", localeId: "tr_TR"),
        .init(id: "ar", name: "阿拉伯语", localeId: "ar_SA"),
        .init(id: "hi", name: "印地语", localeId: "hi_IN"),
        .init(id: "th", name: "泰语", localeId: "th_TH"),
        .init(id: "vi", name: "越南语", localeId: "vi_VN"),
        .init(id: "id", name: "印尼语", localeId: "id_ID"),
        .init(id: "uk", name: "乌克兰语", localeId: "uk_UA"),
        .init(id: "sv", name: "瑞典语", localeId: "sv_SE"),
        .init(id: "da", name: "丹麦语", localeId: "da_DK"),
        .init(id: "nb", name: "挪威语", localeId: "nb_NO"),
        .init(id: "fi", name: "芬兰语", localeId: "fi_FI"),
        .init(id: "cs", name: "捷克语", localeId: "cs_CZ"),
        .init(id: "el", name: "希腊语", localeId: "el_GR"),
        .init(id: "he", name: "希伯来语", localeId: "he_IL"),
        .init(id: "ms", name: "马来语", localeId: "ms_MY"),
        .init(id: "ro", name: "罗马尼亚语", localeId: "ro_RO"),
        .init(id: "hu", name: "匈牙利语", localeId: "hu_HU"),
        .init(id: "ca", name: "加泰罗尼亚语", localeId: "ca_ES"),
        .init(id: "hr", name: "克罗地亚语", localeId: "hr_HR"),
        .init(id: "sk", name: "斯洛伐克语", localeId: "sk_SK"),
        .init(id: "sl", name: "斯洛文尼亚语", localeId: "sl_SI"),
        .init(id: "bg", name: "保加利亚语", localeId: "bg_BG"),
        .init(id: "lt", name: "立陶宛语", localeId: "lt_LT"),
        .init(id: "lv", name: "拉脱维亚语", localeId: "lv_LV"),
        .init(id: "et", name: "爱沙尼亚语", localeId: "et_EE"),
        .init(id: "fa", name: "波斯语", localeId: "fa_IR"),
        .init(id: "ur", name: "乌尔都语", localeId: "ur_PK"),
        .init(id: "bn", name: "孟加拉语", localeId: "bn_IN"),
        .init(id: "ta", name: "泰米尔语", localeId: "ta_IN"),
        .init(id: "te", name: "泰卢固语", localeId: "te_IN"),
        .init(id: "mr", name: "马拉地语", localeId: "mr_IN"),
        .init(id: "gu", name: "古吉拉特语", localeId: "gu_IN"),
        .init(id: "kn", name: "卡纳达语", localeId: "kn_IN"),
        .init(id: "ml", name: "马拉雅拉姆语", localeId: "ml_IN"),
        .init(id: "pa", name: "旁遮普语", localeId: "pa_IN"),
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
    @AppStorage("aiSubtitleLanguages") private var enabledLanguagesRaw: String = "en,ja,ko,zh"
    @AppStorage("aiSubtitleTarget") private var targetLanguage: String = "zh-Hans"
    @AppStorage("whisperModel") private var whisperModelRaw: String = "base"
    @State private var states: [String: AIModelState] = [:]
    @State private var downloading: Set<String> = []
    @State private var alertMessage: String?
    @State private var showMoreLanguages = false
    @ObservedObject private var kitModels = WhisperKitModelManager.shared
    @State private var kitDeleteCandidate: WhisperModel?
    #if canImport(Translation)
    @State private var prepareConfig: TranslationSession.Configuration?
    @State private var preparingLanguage: String?
    #endif

    /// Model grid cards: 中文 split into 简体中文 / 繁体中文 with
    /// separate installed + enabled state.
    /// All candidate cards (中文 split, 粤语 folded into
    /// 繁体 card as before).
    private var allCards: [AISubtitleLanguage] {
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
    /// Scott 2026-12-24: only enabled languages show
    /// directly; everything not enabled (common or
    /// extra) folds into 更多 at the end. Enabling moves
    /// a card up here; disabling returns it to 更多.
    /// Unsupported-on-this-device extras are hidden.
    private var gridLanguages: [AISubtitleLanguage] {
        allCards.filter { enabledLanguages.contains($0.id) }
    }
    private var moreLanguages: [AISubtitleLanguage] {
        allCards.filter {
            !enabledLanguages.contains($0.id)
                && states[$0.id] != .unsupported
        }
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
        let ordered = allCards.map(\.id).filter { set.contains($0) }
        enabledLanguagesRaw = (ordered.isEmpty ? ["en", "ja"] : ordered).joined(separator: ",")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("AI 字幕", systemImage: "sparkles")
                            .font(.title2.weight(.semibold))
                        Text("模型只在本机运行。")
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
                    }

                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("分段模型（预生成字幕）").font(.body.weight(.semibold))
                            Text("WhisperKit：神经引擎，首次生成自动下载模型。")
                                .higFootnote()
                            ForEach(WhisperModel.allCases) { model in
                                HStack(spacing: 10) {
                                    Button {
                                        whisperModelRaw = model.rawValue
                                        UserDefaults.standard.set(
                                            true, forKey: "whisperModelChosen")
                                    } label: {
                                        Image(systemName: whisperModelRaw == model.rawValue
                                              ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(whisperModelRaw == model.rawValue
                                                             ? AppTheme.accent : Color.secondary)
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
                                        Text("\(model.approxSize) · \(model.note)")
                                            .higFootnote()
                                        kitModelStatus(model)
                                    }
                                    Spacer()
                                    kitModelAction(model)
                                }
                            }
                            Text("模型优先从镜像源下载，失败自动切官方源，只存本机；MIT 许可。")
                                .higFootnote()
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("端侧识别与翻译模型").font(.headline)
                        Text("点卡片启用或停用该语言。")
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
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            showMoreLanguages.toggle()
                        }
                    } label: {
                        HStack {
                            Text("更多").font(.headline)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .rotationEffect(.degrees(showMoreLanguages ? 90 : 0))
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多语言")
                    .accessibilityValue(showMoreLanguages ? "已展开" : "已收起")
                    if showMoreLanguages {
                        LazyVGrid(columns: dynamicTypeSize.isAccessibilitySize
                                  ? [GridItem(.flexible(), spacing: 12)]
                                  : [GridItem(.adaptive(minimum: 160), spacing: 12)],
                                  spacing: 12) {
                            ForEach(moreLanguages) { lang in
                                modelCard(lang)
                            }
                        }
                    }
                    Text("系统模型无法在 App 内删除，由系统自行清理。")
                        .higFootnote()
                }
                .padding(20)
            }
            .navigationTitle("AI 字幕")
            .yuankuPageBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sensoryFeedback(.selection, trigger: enabledLanguagesRaw)
            .sensoryFeedback(.selection, trigger: whisperModelRaw)
            .task { await refreshStates(); kitModels.refresh() }
            .bottomConfirmationDialog(
                kitDeleteCandidate.map { "删除 \($0.displayName) 模型？" } ?? "",
                isPresented: Binding(
                    get: { kitDeleteCandidate != nil },
                    set: { if !$0 { kitDeleteCandidate = nil } }),
                titleVisibility: .visible) {
                Button("删除模型", role: .destructive) {
                    if let model = kitDeleteCandidate {
                        Task { await kitModels.deleteModel(model) }
                    }
                    kitDeleteCandidate = nil
                }
                Button("取消", role: .cancel) { kitDeleteCandidate = nil }
            } message: {
                if let model = kitDeleteCandidate {
                    Text(kitDeleteMessage(model))
                }
            }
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


    // MARK: - WhisperKit model management (build 51)

    private func kitDeleteMessage(_ model: WhisperModel) -> String {
        var size = model.approxSize
        if case .downloaded(let bytes) = kitModels.states[model] {
            size = ByteCountFormatter.string(
                fromByteCount: bytes, countStyle: .file)
        }
        if whisperModelRaw == model.rawValue {
            return "这是当前选中的模型。删除后释放约 \(size)，下次生成字幕会重新下载。"
        }
        return "删除后释放约 \(size)，需要时可重新下载。"
    }

    @ViewBuilder
    private func kitModelStatus(_ model: WhisperModel) -> some View {
        switch kitModels.states[model] ?? .notDownloaded {
        case .notDownloaded:
            Text("未下载").higFootnote()
        case .downloading(let percent, let speed, let host):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: Double(percent), total: 100)
                Text("下载中 \(percent)% · \(String(format: "%.1f", speed)) MB/s · \(host == "hf-mirror.com" ? "镜像源" : "官方源")")
                    .higFootnote()
            }
        case .downloaded(let bytes):
            Text("已下载 · 占用 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                .higFootnote()
        case .failed(let reason):
            Text("下载失败：\(reason)").higFootnote()
        }
    }

    @ViewBuilder
    private func kitModelAction(_ model: WhisperModel) -> some View {
        switch kitModels.states[model] ?? .notDownloaded {
        case .notDownloaded:
            Button("下载") { kitModels.startDownload(model) }
                .higTouchTarget()
        case .downloading:
            // Build 52: plain button (no .cancel role, whose
            // semantics belong to dialogs) with its own hit
            // area beside the selection button; the manager
            // resets the row to 未下载 immediately on tap.
            Button("取消") {
                kitModels.cancelDownload(model)
            }
            .buttonStyle(.borderless)
            .higTouchTarget()
        case .downloaded:
            Button("删除", role: .destructive) {
                kitDeleteCandidate = model
            }
            .higTouchTarget()
        case .failed:
            Button("重试") { kitModels.startDownload(model) }
                .higTouchTarget()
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
                                .foregroundStyle(AppTheme.accent).font(.title3)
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
            .stroke(enabled ? AppTheme.accent : Color.primary.opacity(0.08),
                    lineWidth: enabled ? 1.5 : 1))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: enabled)
    }

    private func stateText(_ state: AIModelState) -> String {
        switch state {
        case .checking: return "检查中…"
        case .downloaded: return "已安装"
        case .notDownloaded: return "未下载"
        case .unsupported: return "此设备不支持"
        }
    }

    // MARK: - Real system model state

    private func refreshStates() async {
        await ensureEnabledReservations()
        for lang in allCards {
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
        let enabled = allCards.filter { enabledLanguages.contains($0.id) }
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

/// Build 51 (user): first-generation model choice. Shown
/// when the user taps 生成字幕 having never picked a tier,
/// or the picked tier is not downloaded yet -- instead of
/// silently downloading the default. Each tier shows size,
/// speed/accuracy note and real download state; confirming
/// remembers the pick (Settings syncs via whisperModel) and
/// generation starts, downloading first if needed. Cancel
/// generates nothing.
struct WhisperModelChoiceView: View {
    var initial: WhisperModel
    var onChoose: (WhisperModel) -> Void
    var onCancel: () -> Void
    /// Build 57: true when hosted in the player's floating
    /// panel (panel provides title/close); false keeps the
    /// root sheet's own NavigationStack + 取消.
    var embedded: Bool = false
    @State private var picked: WhisperModel
    @ObservedObject private var kitModels = WhisperKitModelManager.shared

    init(initial: WhisperModel,
         onChoose: @escaping (WhisperModel) -> Void,
         onCancel: @escaping () -> Void,
         embedded: Bool = false) {
        self.initial = initial
        self.onChoose = onChoose
        self.onCancel = onCancel
        self.embedded = embedded
        _picked = State(initialValue: initial)
    }

    private func statusText(_ model: WhisperModel) -> String {
        switch kitModels.states[model] ?? .notDownloaded {
        case .notDownloaded: return "未下载"
        case .downloading(let percent, _, _):
            return "下载中 \(percent)%"
        case .downloaded(let bytes):
            return "已下载 · 占用 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        case .failed: return "下载失败，可重试"
        }
    }
    private var pickedDownloaded: Bool {
        if case .downloaded = kitModels.states[picked] { return true }
        return false
    }

    var body: some View {
        if embedded {
            choiceContent
        } else {
            NavigationStack {
                choiceContent
                    .navigationTitle("选择字幕模型")
                    .yuankuPageBackground()
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { onCancel() }
                        }
                    }
            }
        }
    }

    private var choiceContent: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("生成字幕需要先把识别模型下载到本机，只下载一次。模型越大精度越高，生成越慢、越耗电。")
                        .higFootnote()
                    ForEach(WhisperModel.allCases) { model in
                        Button {
                            picked = model
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: picked == model
                                      ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(picked == model
                                                     ? AppTheme.accent
                                                     : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.displayName)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Text("\(model.approxSize) · \(model.note)")
                                        .higFootnote()
                                    Text(statusText(model))
                                        .higFootnote()
                                }
                                Spacer()
                            }
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color.secondary.opacity(
                                        picked == model ? 0.16 : 0.08)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("选择 \(model.displayName) 模型，\(model.approxSize)，\(statusText(model))")
                        .accessibilityAddTraits(picked == model
                                                ? AccessibilityTraits.isSelected
                                                : AccessibilityTraits())
                    }
                    Button {
                        onChoose(picked)
                    } label: {
                        Text(pickedDownloaded
                             ? "用此模型生成"
                             : "下载并生成（\(picked.approxSize)）")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    Text("选定后记住，之后点生成字幕直接生成；可在设置 › AI 字幕更改或删除模型。")
                        .higFootnote()
                }
                .padding(20)
            }
            .sensoryFeedback(.selection, trigger: picked)
            .task { kitModels.refresh() }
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
    @State private var cacheUsageText = ""
    private func refreshLocal() {
        localTracks = PregenSubtitleCache.listLocal()
        cacheUsageText = PregenSubtitleCache.usageText
    }
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var shareURLs: [URL] = []
    @State private var confirmBatchDelete = false
    @State private var confirmClearAll = false
    // Build 51: subtitle archive backup/import.
    @ObservedObject private var archiveStore =
        SubtitleArchiveStore.shared
    @State private var importingArchive = false
    @State private var assignTrack: SubtitleArchiveTrack?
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
                Text("字幕只在播放器点「生成字幕」时生成，保存在本机。")
                    .higFootnote()
            }
            Section {
                if !localTracks.isEmpty,
                   let backup = SubtitleArchiveIO.export(
                    entries: localTracks,
                    name: "源库字幕备份") {
                    ShareLink(item: backup) {
                        Label {
                            Text("备份全部字幕（\(localTracks.count) 部）")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "archivebox")
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                    .tint(.primary)
                }
                Button {
                    importingArchive = true
                } label: {
                    Label {
                        Text("导入字幕存档 / SRT")
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "square.and.arrow.down")
                            .foregroundStyle(AppTheme.accent)
                    }
                }
                .tint(.primary)
            } header: {
                Text("备份与分享")
            } footer: {
                Text("存档自带视频指纹，分享给其他源库用户可自动匹配视频；也可以从文件、微信、隔空投送分享进源库。")
            }
            if !archiveStore.unmatched.isEmpty {
                Section("未匹配字幕（\(archiveStore.unmatched.count)）") {
                    ForEach(archiveStore.unmatched) { track in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.fingerprint.title)
                                    .lineLimit(2)
                                Text("\(track.cues.count) 句 · 待配视频")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("配视频") {
                                assignTrack = track
                            }
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) {
                                archiveStore.deleteUnmatched(track)
                            }
                        }
                    }
                }
            }
            Section {
                if localTracks.isEmpty {
                    ContentUnavailableView {
                        Label("暂无本机字幕", systemImage: "captions.bubble")
                    } description: {
                        Text("生成的字幕会保存在本机并显示在这里。")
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
                                refreshLocal()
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
            } header: {
                Text("本机字幕（\(localTracks.count)）")
            } footer: {
                if !localTracks.isEmpty {
                    Text("占用 \(cacheUsageText)")
                }
            }
        }
        .navigationTitle("字幕管理")
        .yuankuPageBackground()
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
                        Label("分享 SRT", systemImage: "square.and.arrow.up")
                            .higTouchTarget()
                    }
                    .disabled(shareURLs.isEmpty)
                    .accessibilityLabel("分享所选 \(selected.count) 部字幕 SRT")
                    if let archive = SubtitleArchiveIO.export(
                        entries: selectedEntries,
                        name: "源库字幕存档") {
                        ShareLink(item: archive) {
                            Label("存档", systemImage: "archivebox")
                                .higTouchTarget()
                        }
                        .accessibilityLabel("分享所选 \(selected.count) 部字幕存档")
                    }
                    Button(role: .destructive) {
                        confirmBatchDelete = true
                    } label: {
                        Label("删除", systemImage: "trash").foregroundStyle(.red)
                            .higTouchTarget()
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("删除所选 \(selected.count) 部字幕")
                }
                .padding(.horizontal, 16).padding(.vertical, 4)
                .yuankuBarBackground()
            }
        }
        .sensoryFeedback(.selection, trigger: selected)
        .bottomConfirmationDialog(
            "删除所选 \(selected.count) 部本机字幕？",
            isPresented: $confirmBatchDelete, titleVisibility: .visible) {
            Button("删除 \(selected.count) 部", role: .destructive) {
                for key in selected {
                    PregenSubtitleCache.delete(key: key)
                }
                refreshLocal()
                exitSelecting()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除本机字幕文件，不影响视频和服务端。")
        }
        .bottomConfirmationDialog(
            "清空全部 \(localTracks.count) 部本机字幕？",
            isPresented: $confirmClearAll, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                PregenSubtitleCache.clearAll()
                refreshLocal()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除本机字幕文件，不影响视频和服务端。")
        }
        .task {
            refreshLocal()
            await archiveStore.rematchUnmatched(reason: "page-open")
            refreshLocal()
        }
        .fileImporter(
            isPresented: $importingArchive,
            allowedContentTypes: [.yuankuSubtitles, .data],
            allowsMultipleSelection: false) { result in
            if case .success(let urls) = result,
               let url = urls.first {
                archiveStore.handle(url: url)
            }
        }
        .sheet(item: $assignTrack) { track in
            SubtitleManualAssignView(track: track)
        }
        .onChange(of: archiveStore.unmatched.count) {
            refreshLocal()
        }
    }

    @ViewBuilder
    private func trackRow(_ entry: PregenSubtitleCache.Entry) -> some View {
        HStack(spacing: 10) {
            if selecting {
                Image(systemName: selected.contains(entry.key)
                      ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected.contains(entry.key)
                                     ? AppTheme.accent : Color.secondary)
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
                .contextMenu {
                    if let archive = SubtitleArchiveIO.export(
                        entries: [entry],
                        name: trackTitle(entry)) {
                        ShareLink(item: archive) {
                            Label("分享源库存档（带指纹）",
                                  systemImage: "archivebox")
                        }
                    }
                    ShareLink(item: srt) {
                        Label("分享 SRT",
                              systemImage: "doc.text")
                    }
                }
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}
