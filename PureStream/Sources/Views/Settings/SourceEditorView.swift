import SwiftUI

// MARK: - 多源管理列表视图

struct SourceManagementView: View {
    @EnvironmentObject private var sourceManager: SourceManager

    @State private var showAddSheet: Bool = false
    @State private var editingSource: MediaSource?
    @State private var testingSourceId: UUID?
    @State private var testResults: [UUID: SourceTestResult] = [:]

    var body: some View {
        ZStack {
            PureTheme.background.ignoresSafeArea()

            List {
                if sourceManager.sources.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "tray")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("暂未添加任何媒体源")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(sourceManager.sources) { source in
                        sourceRow(source)
                            .listRowBackground(PureTheme.cardBackground)
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            let target = sourceManager.sources[index]
                            sourceManager.deleteSource(id: target.id)
                        }
                        HapticManager.shared.impact()
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("源管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    HapticManager.shared.tap()
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                        .fontWeight(.semibold)
                }
            }
        }
        .sheet(isPresented: $showAddSheet) {
            SourceEditorSheet(existing: nil) { newSource in
                sourceManager.addSource(newSource)
                HapticManager.shared.success()
            }
        }
        .sheet(item: $editingSource) { source in
            SourceEditorSheet(existing: source) { updated in
                sourceManager.updateSource(updated)
                HapticManager.shared.success()
            }
        }
    }

    private func sourceRow(_ source: MediaSource) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(source.type.shortLabel)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(source.type == .m3u ? PureTheme.liveDot : PureTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                (source.type == .m3u ? PureTheme.liveDot : PureTheme.accent).opacity(0.16),
                                in: Capsule()
                            )

                        Text(source.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }

                    Text(source.url)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { source.isEnabled },
                    set: { _ in
                        sourceManager.toggleSource(id: source.id)
                        HapticManager.shared.selection()
                    }
                ))
                .labelsHidden()
            }

            HStack(spacing: 10) {
                if source.enableHLSAdClean {
                    Label("切片清洗", systemImage: "scissors")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if source.type == .cms && source.autoSkipIntroSeconds > 0 {
                    Label("跳片头 \(source.autoSkipIntroSeconds)s", systemImage: "goforward")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !source.customHeaders.isEmpty {
                    Label("自定义 Header", systemImage: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    editingSource = source
                } label: {
                    Text("编辑")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(PureTheme.accent)
                }
                .buttonStyle(.borderless)

                Button {
                    runTest(for: source)
                } label: {
                    if testingSourceId == source.id {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Text("测试连通性")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(testingSourceId == source.id)
            }

            if let result = testResults[source.id] {
                HStack(spacing: 6) {
                    Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result.success ? PureTheme.liveDot : .red)
                        .font(.caption)
                    Text("\(result.message)（\(result.latencyMs)ms）")
                        .font(.caption2)
                        .foregroundStyle(result.success ? PureTheme.liveDot : .red)
                        .lineLimit(2)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }

    private func runTest(for source: MediaSource) {
        testingSourceId = source.id
        HapticManager.shared.tap()
        Task {
            let result = await sourceManager.testConnectivity(for: source)
            testResults[source.id] = result
            testingSourceId = nil
            if result.success {
                HapticManager.shared.success()
            } else {
                HapticManager.shared.error()
            }
        }
    }
}

// MARK: - 新增 / 编辑源表单

struct SourceEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let existing: MediaSource?
    let onSave: (MediaSource) -> Void

    @State private var name: String
    @State private var type: SourceType
    @State private var url: String
    @State private var isEnabled: Bool
    @State private var userAgent: String
    @State private var referer: String
    @State private var enableHLSAdClean: Bool
    @State private var autoSkipIntroSeconds: Int

    @State private var isTesting: Bool = false
    @State private var testResult: SourceTestResult?

    private let skipIntroOptions: [Int] = [0, 10, 15, 20]

    init(existing: MediaSource?, onSave: @escaping (MediaSource) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: existing?.name ?? "")
        _type = State(initialValue: existing?.type ?? .m3u)
        _url = State(initialValue: existing?.url ?? "")
        _isEnabled = State(initialValue: existing?.isEnabled ?? true)
        _userAgent = State(initialValue: existing?.userAgent ?? "")
        _referer = State(initialValue: existing?.referer ?? "")
        _enableHLSAdClean = State(initialValue: existing?.enableHLSAdClean ?? true)
        _autoSkipIntroSeconds = State(initialValue: existing?.autoSkipIntroSeconds ?? 0)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && isValidHTTPURL(url.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    Picker("源类型", selection: $type) {
                        ForEach(SourceType.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("源名称（例如：家庭 IPTV / 私有 CMS）", text: $name)
                        .textInputAutocapitalization(.never)

                    TextField(
                        type == .m3u
                            ? "https://example.com/live.m3u 或 .txt / .m3u8"
                            : "https://example.com/api.php/provide/vod/",
                        text: $url,
                        axis: .vertical
                    )
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .lineLimit(2...4)

                    Toggle("启用此源", isOn: $isEnabled)
                }

                Section {
                    Toggle("开启 HLS 切片清洗", isOn: $enableHLSAdClean)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("自动跳过片头（秒）")
                            Spacer()
                            Text(autoSkipIntroSeconds == 0 ? "关闭" : "\(autoSkipIntroSeconds) 秒")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Picker("自动跳过片头（秒）", selection: $autoSkipIntroSeconds) {
                            ForEach(skipIntroOptions, id: \.self) { seconds in
                                Text(seconds == 0 ? "0s" : "\(seconds)s").tag(seconds)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("本地代理与去广告")
                } footer: {
                    Text("切片清洗会递归代理嵌套 m3u8 并自动剔除片头/片中/片尾异常插播段；自动跳过片头仅对点播影片生效，起播就绪后自动跳转。")
                }

                Section {
                    TextField("自定义 User-Agent（选填）", text: $userAgent)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("自定义 Referer（选填）", text: $referer)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("自定义请求头（可选）")
                } footer: {
                    Text("拉取播放列表、代理请求 .m3u8 及 AVPlayer 直连分片时都会自动携带以上请求头。")
                }

                Section {
                    Button {
                        testDraftSource()
                    } label: {
                        HStack {
                            Spacer()
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Label("测试源连通性", systemImage: "network")
                            }
                            Spacer()
                        }
                    }
                    .disabled(!canSave || isTesting)

                    if let testResult {
                        HStack(spacing: 8) {
                            Image(systemName: testResult.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(testResult.success ? PureTheme.liveDot : .red)
                            Text("\(testResult.message)（\(testResult.latencyMs)ms）")
                                .font(.caption)
                                .foregroundStyle(testResult.success ? PureTheme.liveDot : .red)
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "新增媒体源" : "编辑媒体源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let draft = buildDraft()
                        onSave(draft)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
        }
    }

    private func buildDraft() -> MediaSource {
        MediaSource(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            type: type,
            url: url.trimmingCharacters(in: .whitespacesAndNewlines),
            isEnabled: isEnabled,
            userAgent: userAgent.trimmingCharacters(in: .whitespacesAndNewlines),
            referer: referer.trimmingCharacters(in: .whitespacesAndNewlines),
            enableHLSAdClean: enableHLSAdClean,
            autoSkipIntroSeconds: autoSkipIntroSeconds,
            isBuiltIn: existing?.isBuiltIn ?? false,
            createdAt: existing?.createdAt ?? Date()
        )
    }

    private func testDraftSource() {
        let draft = buildDraft()
        isTesting = true
        testResult = nil
        Task {
            let result = await SourceManager.shared.testConnectivity(for: draft)
            testResult = result
            isTesting = false
        }
    }

    private func isValidHTTPURL(_ string: String) -> Bool {
        let lower = string.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        return URL(string: string) != nil
    }
}
