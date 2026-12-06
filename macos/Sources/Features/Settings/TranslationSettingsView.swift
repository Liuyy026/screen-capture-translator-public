import SwiftUI
import Foundation

private typealias FormState<Value> = SwiftUI.State<Value>

struct TranslationSettingsView: View {
    private enum Field { case address, apiKey }

    @ObservedObject var reader: Reader
    @FocusState private var focusedField: Field?
    @FormState private var provider: String
    @FormState private var address: String
    @FormState private var apiKey: String
    @FormState private var keyAddress: String
    @FormState private var models: [String] = []
    @FormState private var selectedModel: String
    @FormState private var testing = false
    @FormState private var error: String?
    @FormState private var testedConnection: TranslationConnection?
    @FormState private var rememberKey = true
    @FormState private var connectionTask: Task<Void, Never>?

    init(reader: Reader) {
        self.reader = reader
        _provider = FormState(initialValue: reader.connection.provider)
        _address = FormState(initialValue: reader.connection.baseURL)
        _apiKey = FormState(initialValue: reader.connection.apiKey)
        _keyAddress = FormState(initialValue: reader.connection.baseURL)
        _selectedModel = FormState(initialValue: reader.model)
        _rememberKey = FormState(initialValue: reader.hasRememberedKey(reader.connection))
    }

    private var draft: TranslationConnection {
        TranslationConnection(provider: provider, baseURL: address, apiKey: apiKey)
    }
    private var isConnected: Bool {
        guard !testing, let testedConnection else { return false }
        return testedConnection == (try? draft.normalized())
    }
    private var canSave: Bool {
        isConnected && models.contains(selectedModel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("翻译接口设置").font(.title2.bold())
            Picker("翻译服务", selection: $provider) {
                Text("Ollama").tag("ollama")
                Text("oMLX").tag("omlx")
            }.pickerStyle(.segmented).labelsHidden()
            VStack(alignment: .leading, spacing: 5) {
                Text("接口地址").font(.caption).foregroundStyle(ReaderPalette.secondary)
                TextField("http://127.0.0.1:11439", text: $address)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .focused($focusedField, equals: .address)
                    .readerFieldSurface(focused: focusedField == .address)
                    .accessibilityLabel("接口地址")
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("API Key（按需填写）").font(.caption).foregroundStyle(ReaderPalette.secondary)
                SecureField("按需填写", text: $apiKey)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .focused($focusedField, equals: .apiKey)
                    .readerFieldSurface(focused: focusedField == .apiKey)
                    .accessibilityLabel("API Key")
            }
            VStack(alignment: .leading, spacing: 5) {
                Toggle("将 API Key 保存在本地配置文件", isOn: $rememberKey)
                    .toggleStyle(.checkbox)
                Text("开发期间使用本地明文配置，仅当前用户可读写；不勾选时密钥仅在本次运行中使用。")
                    .font(.caption).foregroundStyle(ReaderPalette.secondary)
                Text(reader.connectionConfigURL.path)
                    .font(.caption2).foregroundStyle(ReaderPalette.secondary).textSelection(.enabled)
            }
            if let configurationError = reader.configurationLoadError {
                ReaderWarningBanner(text: configurationError)
            }
            Text(provider == "omlx" ? "连接已启动的 oMLX。Koma 会在切换模型和退出时请求释放用过的模型。" :
                 "使用本机或其他设备上的 Ollama。默认本机地址可由应用自动启动。")
                .font(.caption).foregroundStyle(ReaderPalette.secondary)
            HStack(spacing: 10) {
                Button(testing ? "正在连接…" : "连接并获取模型") { testConnection() }
                    .buttonStyle(ReaderControlButtonStyle())
                    .accessibilityIdentifier("translation-connect")
                    .disabled(testing)
                if testing { ProgressView().controlSize(.small) }
                if isConnected {
                    Text("已连接 · \(models.count) 个模型").font(.caption).foregroundStyle(ReaderPalette.secondary)
                }
            }
            if !models.isEmpty {
                Picker("翻译模型", selection: $selectedModel) {
                    ForEach(models, id: \.self) { Text($0).tag($0) }
                }
            }
            if let error {
                ReaderWarningBanner(text: error)
            }
            HStack(spacing: 10) {
                Spacer()
                Button("取消") { reader.showConnectionSettings = false }
                    .buttonStyle(ReaderControlButtonStyle())
                    .accessibilityIdentifier("translation-cancel").keyboardShortcut(.cancelAction)
                Button("保存并使用") {
                    do {
                        try reader.applyConnection(try draft.normalized(), model: selectedModel,
                                                   models: models, rememberKey: rememberKey)
                        reader.showConnectionSettings = false
                    } catch { self.error = error.localizedDescription }
                }
                .buttonStyle(ReaderPrimaryButtonStyle())
                .accessibilityIdentifier("translation-save").keyboardShortcut(.defaultAction).disabled(!canSave)
            }
        }
        .padding(24).frame(width: 530)
        .foregroundStyle(ReaderPalette.text)
        .background(ReaderPalette.bar)
        .tint(ReaderPalette.accent)
            .onChange(of: provider) { _, value in
                cancelConnectionTest()
                let saved = reader.savedConnection(value)
                keyAddress = saved.baseURL
                address = saved.baseURL
                apiKey = saved.apiKey
                rememberKey = reader.hasRememberedKey(saved)
                selectedModel = reader.savedModel(provider: value, baseURL: address)
                models = []; testedConnection = nil; error = nil
            }
            .onChange(of: address) { old, value in
                if old != value {
                    cancelConnectionTest()
                    if keyAddress != value { apiKey = ""; keyAddress = value }
                    models = []; testedConnection = nil
                }
            }
            .onChange(of: apiKey) { _, _ in
                cancelConnectionTest()
                models = []; testedConnection = nil
            }
            .onDisappear { cancelConnectionTest() }
    }

    private func cancelConnectionTest() {
        connectionTask?.cancel()
        connectionTask = nil
        testing = false
        reader.releaseUnusedLocalOllama()
    }

    private func testConnection() {
        connectionTask?.cancel()
        testing = true; error = nil; testedConnection = nil
        let snapshot = draft
        connectionTask = Task { @MainActor in
            defer { if !Task.isCancelled { testing = false } }
            do {
                let normalized = try snapshot.normalized()
                let ids = try await reader.discoverModels(normalized, allowLocalStart: true)
                guard !Task.isCancelled, snapshot == draft else { return }
                models = ids
                if !ids.contains(selectedModel) { selectedModel = ids.first ?? "" }
                testedConnection = normalized
                if ids.isEmpty { error = "连接成功，但服务没有返回可用模型。" }
            } catch {
                guard !Task.isCancelled, snapshot == draft else { return }
                models = []; self.error = error.localizedDescription
            }
        }
    }
}
