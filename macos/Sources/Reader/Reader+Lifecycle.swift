import Foundation

extension Reader {
    func startup() {
        guard !started else { return }
        started = true
        startEngine()
        modelTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in _ = await self?.refreshModels() }
        }
        if let folder = defaults.string(forKey: "folder") {
            // Older releases stored the full path to the copy of Koma.app that was last opened.
            let sampleSuffix = ".app/Contents/Resources/" + root.lastPathComponent + "/samples"
            let bundledSample = runtimeRoot != nil && (folder == "samples" || folder.hasSuffix(sampleSuffix))
            let url = bundledSample ? samplesDirectory : URL(fileURLWithPath: folder)
            loadFolder(url, restore: true)
        }
    }

    private func prepareForShutdown() {
        shuttingDown = true
        for preview in cropPreviews.values { preview.cancel() }
        cropPreviews.removeAll()
        invalidateConnectionAndFolderRequests()
        pageTask?.cancel(); readingTask?.cancel(); task?.cancel(); modelTimer?.invalidate()
    }

    func shutdown() {
        prepareForShutdown()
        nativeCore.shutdown()
    }

    func shutdownAndWait(_ completion: @escaping @Sendable () -> Void) {
        prepareForShutdown()
        nativeCore.shutdownAndWait(completion)
    }

    func shutdownAndWait() async {
        await withCheckedContinuation { done in shutdownAndWait { done.resume() } }
    }
}
