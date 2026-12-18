import Foundation
import UIKit
import Combine

/// A batch of takes that was handed over with "Submit takes".
struct PendingSubmission: Codable {
    var files: [String]                       // file names inside the Uploading folder, in the order shown
    var autoExport: Bool
    var ids: [String: String] = [:]           // file name -> clip ID on the server (finished uploads)
    var uploadIDs: [String: String] = [:]     // file name -> upload slot of the take that is on its way
    var combineJob: String?                   // server job that stitches several takes
}

private final class BackgroundTaskBox {
    var id: UIBackgroundTaskIdentifier = .invalid
}

/// Sends submitted takes to the server on its own, so the camera can close right after "Submit takes".
/// Takes are moved into the Uploading folder first, so they never show up as new takes again. An upload
/// that is interrupted (connection lost, app closed) carries on where it stopped.
///
/// All state is changed on the main thread.
final class Uploader: ObservableObject {
    static let shared = Uploader()

    enum Phase { case idle, uploading, done, failed }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message = ""
    @Published private(set) var fraction: Double = 0

    private var pending: PendingSubmission?
    private var running = false
    private var lastServer: URL?
    private var lastPercent = -1

    private static let storeKey = "moeaiPendingSubmission"

    static var folder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Uploading", isDirectory: true)
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Uploader.storeKey),
           let saved = try? JSONDecoder().decode(PendingSubmission.self, from: data) {
            pending = saved
            phase = .failed
            message = "Upload paused. Your takes are safe on this iPhone."
        }
    }

    /// True while a batch is on its way (keeps the screen awake, blocks a second batch).
    var isBusy: Bool { pending != nil }

    // MARK: - Public

    /// Takes over the takes (they are moved out of the recorder) and starts sending. Returns false if
    /// another batch is still on its way.
    func submit(files: [URL], server: URL, autoExport: Bool) -> Bool {
        guard pending == nil, !files.isEmpty else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: Uploader.folder, withIntermediateDirectories: true)
            var names: [String] = []
            for file in files {
                let target = Uploader.folder.appendingPathComponent(file.lastPathComponent)
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.moveItem(at: file, to: target)
                names.append(file.lastPathComponent)
            }
            pending = PendingSubmission(files: names, autoExport: autoExport)
        } catch {
            return false
        }
        persist()
        begin(server: server)
        return true
    }

    /// App start / back on screen: carry on with a batch that was interrupted.
    func resumeIfNeeded(server: URL) {
        guard pending != nil, !running, phase != .failed || lastServer == nil else { return }
        begin(server: server)
    }

    /// The Retry button.
    func retry(server: URL) {
        guard pending != nil, !running else { return }
        begin(server: server)
    }

    /// The Discard button: deletes the takes that could not be sent.
    func discard() {
        guard !running, let batch = pending else { return }
        for name in batch.files { try? FileManager.default.removeItem(at: Uploader.folder.appendingPathComponent(name)) }
        finishCleanup()
        phase = .idle
        message = ""
        fraction = 0
    }

    // MARK: - Running

    private func begin(server: URL) {
        guard !running, pending != nil else { return }
        running = true
        lastServer = server
        phase = .uploading
        lastPercent = -1
        if message.isEmpty || message.hasPrefix("Upload paused") || message.hasPrefix("Upload stopped") {
            message = "Starting upload…"
        }
        UIApplication.shared.isIdleTimerDisabled = true
        let box = BackgroundTaskBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: "MoeAIUpload") {
            // iOS is about to suspend the app. Chunks already sent are kept by the server, so coming back
            // to the app simply continues.
            if box.id != .invalid { UIApplication.shared.endBackgroundTask(box.id); box.id = .invalid }
        }
        Task { [weak self] in
            guard let self else { return }
            await self.runAll(server: server)
            await MainActor.run {
                self.running = false
                UIApplication.shared.isIdleTimerDisabled = false
                if box.id != .invalid { UIApplication.shared.endBackgroundTask(box.id); box.id = .invalid }
            }
        }
    }

    private func runAll(server: URL) async {
        guard let batch = await MainActor.run(body: { self.pending }) else { return }
        let names = batch.files
        let urls = names.map { Uploader.folder.appendingPathComponent($0) }
        let sizes: [Int64] = urls.map { Int64((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let total = max(1, sizes.reduce(0, +))
        let count = names.count
        let multi = count > 1
        var before: Int64 = 0

        for (index, name) in names.enumerated() {
            if let done = await snapshot()?.ids[name], !done.isEmpty {
                before += sizes[index]
                continue
            }
            guard FileManager.default.fileExists(atPath: urls[index].path) else {
                await fail("A take file is missing on this iPhone.")
                return
            }
            await show("Uploading take \(index + 1) of \(count) · \(Int(Double(before) / Double(total) * 100))%",
                       Double(before) / Double(total))
            let base = before
            let startingID = await snapshot()?.uploadIDs[name]
            do {
                let clip = try await Server.uploadTake(
                    server: server, file: urls[index],
                    deferProxy: multi,
                    startPipeline: !multi,
                    autoExport: batch.autoExport,
                    uploadID: startingID,
                    onUploadID: { uid in await self.record { $0.uploadIDs[name] = uid } },
                    progress: { [weak self] bytes in
                        let fraction = Double(base + bytes) / Double(total)
                        let text = "Uploading take \(index + 1) of \(count) · \(Int(fraction * 100))%"
                        DispatchQueue.main.async { self?.publish(text, fraction) }
                    })
                await record { $0.ids[name] = clip; $0.uploadIDs[name] = nil }
            } catch is CancellationError {
                return
            } catch {
                await fail(error.localizedDescription)
                return
            }
            before += sizes[index]
        }

        if multi {
            guard var latest = await snapshot() else { return }
            if latest.combineJob == nil {
                await show("Handing your takes to CutAI…", 1)
                let ids = names.compactMap { latest.ids[$0] }
                guard ids.count == names.count else { await fail("Some takes did not finish uploading."); return }
                do {
                    let job = try await Server.startCombine(server: server, ids: ids, autoExport: latest.autoExport)
                    await record { $0.combineJob = job }
                    latest.combineJob = job
                } catch {
                    await fail(error.localizedDescription)
                    return
                }
            }
        }

        await MainActor.run {
            for name in names { try? FileManager.default.removeItem(at: Uploader.folder.appendingPathComponent(name)) }
            self.finishCleanup()
            self.phase = .done
            self.message = batch.autoExport
                ? "Sent to CutAI. Auto-Cut and export are running on your server."
                : "Sent to CutAI. Auto-Cut is running on your server."
            self.fraction = 1
        }
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        await MainActor.run {
            if self.phase == .done { self.phase = .idle; self.message = ""; self.fraction = 0 }
        }
    }

    // MARK: - State helpers (main thread)

    private func snapshot() async -> PendingSubmission? {
        await MainActor.run { self.pending }
    }

    private func record(_ change: @escaping (inout PendingSubmission) -> Void) async {
        await MainActor.run {
            guard var current = self.pending else { return }
            change(&current)
            self.pending = current
            self.persist()
        }
    }

    private func show(_ text: String, _ value: Double) async {
        await MainActor.run { self.publish(text, value) }
    }

    private func fail(_ reason: String) async {
        await MainActor.run {
            self.phase = .failed
            self.message = "Upload stopped: \(reason). Your takes are safe on this iPhone."
        }
    }

    private func publish(_ text: String, _ value: Double) {
        let percent = Int(value * 100)
        guard percent != lastPercent || text != message else { return }
        lastPercent = percent
        phase = .uploading
        message = text
        fraction = min(1, max(0, value))
    }

    private func persist() {
        if let pending, let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: Uploader.storeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Uploader.storeKey)
        }
    }

    private func finishCleanup() {
        pending = nil
        persist()
        if let left = try? FileManager.default.contentsOfDirectory(atPath: Uploader.folder.path), left.isEmpty {
            try? FileManager.default.removeItem(at: Uploader.folder)
        }
    }
}
