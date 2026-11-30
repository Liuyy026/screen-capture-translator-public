import Foundation

extension Reader {
    func savedConnection(_ provider: String) -> TranslationConnection {
        var config = localConfiguration.savedConnection(provider)?.connection
            ?? TranslationConnection(provider: provider, baseURL: TranslationConnection.defaultURL(provider), apiKey: "")
        if let cached = sessionKeys[config.identity] { config.apiKey = cached }
        return config
    }

    func hasRememberedKey(_ config: TranslationConnection) -> Bool {
        guard let saved = localConfiguration.savedConnection(config.provider),
              saved.connection.identity == config.identity else { return false }
        return !saved.apiKey.isEmpty
    }

    func savedModel(provider: String, baseURL: String) -> String {
        guard let saved = localConfiguration.savedConnection(provider), saved.baseURL == baseURL else { return "" }
        return saved.model
    }

    private func persistModel(_ value: String) throws {
        if let configurationLoadError { throw ConnectionError(configurationLoadError) }
        let updated = localConfiguration.updatingModel(value, for: connection)
        guard updated != localConfiguration else { return }
        try connectionConfigStore.save(updated)
        localConfiguration = updated
    }

    func chooseModel(_ value: String) {
        guard !shuttingDown, !busy, availableModels.contains(value), value != model else { return }
        do {
            try persistModel(value)
            releaseModelIfChanging(to: connection, model: value)
            model = value
            defaults.set(value, forKey: "translationModel." + connection.identity)
        } catch { connectionError = error.localizedDescription }
    }

    private func releaseModelIfChanging(to next: TranslationConnection, model nextModel: String) {
        guard connection.identity != next.identity || model != nextModel else { return }
        dismissModelReleaseNotice()
        guard !model.isEmpty else { return }
        enqueueModelRelease(ModelRelease(connection: connection, model: model, explicit: false))
    }

    func releaseCurrentModel() {
        guard !shuttingDown, !busy, !releasingModel, !model.isEmpty else { return }
        enqueueModelRelease(ModelRelease(connection: connection, model: model, explicit: true))
    }

    func retryModelRelease() {
        guard !shuttingDown, !busy, !releasingModel, let failedModelRelease else { return }
        enqueueModelRelease(failedModelRelease)
    }

    private func enqueueModelRelease(_ target: ModelRelease) {
        let previous = modelReleaseTask
        let request = UUID()
        beginModelRelease(request)
        let config = target.connection
        let values: [String: Any] = ["provider": config.provider, "base_url": config.baseURL,
                                     "key": config.apiKey, "model": target.model]
        // Explicit actions are admitted only while idle. Submit now so even
        // an immediate Quit reaches Rust after this request.
        let explicitReply = target.explicit ? nativeCore.submitExplicitUnload(values) : nil
        modelReleaseTask = Task {
            await previous?.value
            defer { finishModelRelease(request) }
            do {
                let released: Bool?
                if let explicitReply {
                    struct Reply: Decodable { let released: Bool }
                    var iterator = explicitReply.makeAsyncIterator()
                    guard let data = try await iterator.next() else { throw CancellationError() }
                    released = try JSONDecoder().decode(Reply.self, from: data).released
                } else {
                    _ = try await nativeCore.requestIfRunning("unload_model", values: values)
                    released = nil
                }
                recordModelRelease(target, released: released)
            } catch {
                recordModelReleaseFailure(target, error: error)
            }
        }
    }

    func chooseProcessingMode(_ value: String) {
        guard cropSession == nil, !busy, ["text", "vision"].contains(value), value != "vision" || connection.provider == "omlx" else { return }
        processingMode = value
        defaults.set(value, forKey: "processingMode")
        if value == "vision", availableModels.contains("Qwen3.8-27B-Uncensored-MLX-4bit") {
            chooseModel("Qwen3.8-27B-Uncensored-MLX-4bit")
        }
        if let selected { select(selected) }
    }

    func applyConnection(_ config: TranslationConnection, model: String, models: [String], rememberKey: Bool) throws {
        guard cropSession == nil, !shuttingDown, !busy else { throw ConnectionError("请等待当前任务结束后再切换接口。") }
        guard models.contains(model) else { throw ConnectionError("请先获取并选择一个模型。") }
        if let configurationLoadError { throw ConnectionError(configurationLoadError) }
        let config = try config.normalized()
        let updated = try localConfiguration.applying(config, model: model, rememberKey: rememberKey)
        try connectionConfigStore.save(updated)
        releaseModelIfChanging(to: config, model: model)
        localConfiguration = updated
        sessionKeys[config.identity] = config.apiKey
        connectionRequest = nil
        connection = config
        availableModels = models
        self.model = model
        connectionError = nil
        engineReady = true
        defaults.set(config.provider, forKey: "translationProvider")
        defaults.set(config.baseURL, forKey: "translationURL." + config.provider)
        defaults.set(model, forKey: "translationModel." + config.identity)
        if config.provider != "omlx", processingMode == "vision" { chooseProcessingMode("text") }
        message = "已连接 " + config.name + " · " + model
        releaseUnusedLocalOllama()
    }

    func discoverModels(_ config: TranslationConnection, allowLocalStart: Bool,
                        requireCurrentConnection: Bool = false) async throws -> [String] {
        let probe = UUID()
        let mayStartLocal = allowLocalStart && config.provider == "ollama" && config.apiKey.isEmpty
            && config.baseURL == TranslationConnection.defaultURL("ollama")
        if mayStartLocal { localOllamaProbes.insert(probe) }
        var completed = false
        defer {
            localOllamaProbes.remove(probe)
            if mayStartLocal && (!completed || Task.isCancelled) { releaseUnusedLocalOllama() }
        }
        guard !requireCurrentConnection || config == connection else { throw CancellationError() }
        let ids = try await nativeModels(config, allowLocalStart: allowLocalStart)
        try Task.checkCancellation()
        guard !requireCurrentConnection || config == connection else { throw CancellationError() }
        completed = true
        return ids
    }

    func releaseUnusedLocalOllama() {
        guard !usesLocalOllama, !shuttingDown else { return }
        let release = modelReleaseTask
        Task {
            await release?.value
            guard !shuttingDown, !usesLocalOllama, localOllamaProbes.isEmpty else { return }
            _ = try? await nativeCore.requestIfRunning("release_engine")
        }
    }

    private func nativeModels(_ connection: TranslationConnection, allowLocalStart: Bool = false) async throws -> [String] {
        struct Models: Decodable { var models: [String] }
        let data = try await nativeCore.request("models", values: ["provider": connection.provider,
            "base_url": connection.baseURL, "key": connection.apiKey, "allow_local_start": allowLocalStart])
        return try JSONDecoder().decode(Models.self, from: data).models
    }

    func startEngine() {
        Task { _ = await refreshModels(allowLocalStart: true) }
    }

    func refreshModels(allowLocalStart: Bool = false) async -> Bool {
        guard configurationLoadError == nil else {
            connectionError = configurationLoadError
            engineReady = false
            return false
        }
        guard !shuttingDown, !busy, connectionRequest == nil else { return engineReady }
        let snapshot = connection
        let request = UUID()
        connectionRequest = request
        defer { if request == connectionRequest { connectionRequest = nil } }
        do {
            let models = try await discoverModels(snapshot, allowLocalStart: allowLocalStart, requireCurrentConnection: true)
            guard request == connectionRequest, snapshot == connection, !busy else { return false }
            let selectedModel = models.contains(model) ? model : (models.first ?? "")
            if !selectedModel.isEmpty { try persistModel(selectedModel) }
            releaseModelIfChanging(to: connection, model: selectedModel)
            availableModels = models
            model = selectedModel
            if !model.isEmpty { defaults.set(model, forKey: "translationModel." + connection.identity) }
            engineReady = !models.isEmpty
            connectionError = models.isEmpty ? "连接成功，但服务没有返回可用模型。" : nil
            return engineReady
        } catch {
            guard request == connectionRequest, snapshot == connection, !busy else { return false }
            engineReady = false
            connectionError = error.localizedDescription
            return false
        }
    }
}
