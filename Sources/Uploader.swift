import Foundation
import UIKit
import Combine

/// A batch of takes that was handed over with "Submit takes".
/// The two ways to submit, mirroring the two buttons of the CutAI web app's "Confirm your takes".
enum SubmitMode: String, Codable {
    /// Web "Submit & Cut": stitch the takes under one parent video, then Auto-Cut (+ export) on the server.
    case cut
    /// Web "Stitch & save to phone": stitch the takes under one parent video, no Auto-Cut, then save the
    /// joined video to Photos.
    case stitchSave
}

struct PendingSubmission: Codable {
    var files: [String]                       // file names inside the Uploading folder, in the order shown
    var autoExport: Bool
    var ids: [String: String] = [:]           // file name -> clip ID on the server (finished uploads)
    var uploadIDs: [String: String] = [:]     // file name -> upload slot of the take that is on its way
    var combineJob: String?                   // server job that stitches several takes
    // 1.7.7 (all optional, so a batch saved by 1.7.6 still loads and runs as "cut"):
    var mode: SubmitMode?
    var groupID: String?                      // parent video ("take group") on the server
    var attached: [String]?                   // file names already attached to that parent
    var stitchedID: String?                   // joined video on the server (stitchSave)
    var stitchedName: String?
    var stitchedSize: Int64?

    var submitMode: SubmitMode { mode ?? .cut }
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
    /// True when the takes are already on the server and only the save to Photos is left.
    @Published private(set) var savingStage = false

    /// Batches waiting to be sent, in the order they were handed over. The first one is on its way.
    private var queue: [PendingSubmission] = []
    private var pending: PendingSubmission? {
        get { queue.first }
        set {
            if let newValue {
                if queue.isEmpty { queue.append(newValue) } else { queue[0] = newValue }
            } else if !queue.isEmpty {
                queue.removeFirst()
            }
        }
    }
    private var running = false
    private var lastServer: URL?
    private var lastPercent = -1
    /// Batches after the one on its way. Shown on the home screen and on the camera screen.
    @Published private(set) var waiting = 0
    /// True while the camera screen is open. The screen then stays awake, also when a batch finishes.
    static var recorderOpen = false

    /// 1.9.5 kept one batch under storeKey. 1.9.6 keeps the whole queue under queueKey.
    private static let storeKey = "moeaiPendingSubmission"
    private static let queueKey = "moeaiPendingQueue"

    static var folder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Uploading", isDirectory: true)
    }

    /// Where the joined video waits on this iPhone between the download and the save to Photos.
    static func stitchedFile(_ id: String) -> URL {
        folder.appendingPathComponent("Joined_\(id).mp4")
    }

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Uploader.queueKey),
           let saved = try? JSONDecoder().decode([PendingSubmission].self, from: data) {
            queue = saved
        } else if let data = defaults.data(forKey: Uploader.storeKey),
                  let saved = try? JSONDecoder().decode(PendingSubmission.self, from: data) {
            queue = [saved]                       // a batch saved by 1.9.5
            defaults.removeObject(forKey: Uploader.storeKey)
        }
        persist()
        if let saved = pending {
            savingStage = saved.stitchedID != nil
            phase = .failed
            message = saved.stitchedID != nil
                ? "Saving paused. The joined video is safe on your server. Tap Retry to save it to Photos."
                : "Upload paused. Your takes are safe on this iPhone."
        }
    }

    /// True while a batch is on its way (keeps the screen awake, blocks a second batch).
    var isBusy: Bool { !queue.isEmpty }

    // MARK: - Public

    /// Takes over the takes (they are moved out of the recorder) and queues them to be sent. A batch handed over
    /// while an earlier one is still on its way waits its turn, so the next product can be recorded and submitted
    /// at once. Returns false if the takes could not be taken over.
    func submit(files: [URL], server: URL, autoExport: Bool, mode: SubmitMode = .cut) -> Bool {
        guard !files.isEmpty else { return false }
        let fm = FileManager.default
        var names: [String] = []
        do {
            try fm.createDirectory(at: Uploader.folder, withIntermediateDirectories: true)
            for file in files {
                // A take already waiting in another batch is never replaced: this one gets a new name.
                var target = Uploader.folder.appendingPathComponent(file.lastPathComponent)
                if fm.fileExists(atPath: target.path) {
                    let base = file.deletingPathExtension().lastPathComponent
                    target = Uploader.folder.appendingPathComponent(
                        "\(base)_\(UUID().uuidString.prefix(6)).\(file.pathExtension)")
                }
                try fm.moveItem(at: file, to: target)
                names.append(target.lastPathComponent)
            }
        } catch {
            return false
        }
        let startsNow = queue.isEmpty
        queue.append(PendingSubmission(files: names, autoExport: autoExport, mode: mode))
        persist()
        if startsNow { begin(server: server) }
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
        if let id = batch.stitchedID { try? FileManager.default.removeItem(at: Uploader.stitchedFile(id)) }
        finishCleanup()
        fraction = 0
        if let next = pending {                    // batches still waiting stay paused until Retry
            savingStage = next.stitchedID != nil
            phase = .failed
            message = "Upload paused. Your takes are safe on this iPhone. More takes are waiting; tap Retry."
        } else {
            savingStage = false
            phase = .idle
            message = ""
        }
    }

    // MARK: - Running

    private func begin(server: URL) {
        guard !running, pending != nil else { return }
        running = true
        lastServer = server
        phase = .uploading
        lastPercent = -1
        if message.isEmpty || message.hasPrefix("Upload paused") || message.hasPrefix("Upload stopped")
            || message.hasPrefix("Saving paused") || message.hasPrefix("Could not save") {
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
                if box.id != .invalid { UIApplication.shared.endBackgroundTask(box.id); box.id = .invalid }
                self.updateIdleTimer()
                if self.pending != nil && self.phase != .failed {
                    self.begin(server: server)                 // the next batch in the queue
                } else if self.phase == .done {
                    Task { await self.clearDoneBanner() }
                }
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
        let stitchSave = batch.submitMode == .stitchSave
        var before: Int64 = 0

        // The parent video. Like the web app, the takes are tied to one parent on the server as they arrive,
        // and the stitch then turns that parent into the joined video.
        if multi, await snapshot()?.groupID == nil {
            await show("Creating the parent video…", 0)
            do {
                let group = try await Server.createTakeGroup(server: server)
                await record { $0.groupID = group }
            } catch {
                await fail(error.localizedDescription)
                return
            }
        }

        func attach(_ index: Int) async -> Bool {
            guard multi, let latest = await snapshot(), let group = latest.groupID,
                  let clip = latest.ids[names[index]] else { return true }
            if latest.attached?.contains(names[index]) == true { return true }
            do {
                // false = the parent is gone; the stitch then makes a new parent on its own.
                _ = try await Server.attachTake(server: server, group: group, clip: clip, number: index + 1)
                await record { $0.attached = ($0.attached ?? []) + [names[index]] }
                return true
            } catch is CancellationError {
                return false
            } catch {
                await fail(error.localizedDescription)
                return false
            }
        }

        for (index, name) in names.enumerated() {
            if let done = await snapshot()?.ids[name], !done.isEmpty {
                before += sizes[index]
                guard await attach(index) else { return }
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
                    startPipeline: !multi && !stitchSave,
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
            guard await attach(index) else { return }
        }

        if multi {
            guard let latest = await snapshot() else { return }
            if latest.combineJob == nil {
                await show(stitchSave ? "Joining your takes under one parent video…" : "Handing your takes to CutAI…", 1)
                let ids = names.compactMap { latest.ids[$0] }
                guard ids.count == names.count else { await fail("Some takes did not finish uploading."); return }
                do {
                    // "Submit & Cut" -> Auto-Cut (+ export) after the join. "Stitch & save" -> the join only.
                    let job = try await Server.startCombine(server: server, ids: ids,
                                                            autoPipeline: !stitchSave, autoExport: latest.autoExport)
                    await record { $0.combineJob = job }
                } catch {
                    await fail(error.localizedDescription)
                    return
                }
            }
        }

        if stitchSave {
            await finishStitchAndSave(server: server, names: names, sizes: sizes)
            return
        }

        await MainActor.run {
            for name in names { try? FileManager.default.removeItem(at: Uploader.folder.appendingPathComponent(name)) }
            self.finishCleanup()
            self.phase = .done
            let joined = multi ? " The takes are joined under one parent video;" : ""
            self.message = batch.autoExport
                ? "Sent to CutAI.\(joined) Auto-Cut and export are running on your server."
                : "Sent to CutAI.\(joined) Auto-Cut is running on your server."
            self.fraction = 1
        }
    }

    /// "Stitch & save to phone": wait for the join, then bring the joined video back and put it in Photos.
    private func finishStitchAndSave(server: URL, names: [String], sizes: [Int64]) async {
        guard var latest = await snapshot() else { return }

        // 1. The join on the server.
        if latest.stitchedID == nil {
            if let job = latest.combineJob {
                do {
                    let joined = try await Server.waitForStitch(server: server, job: job) { [weak self] progress, text in
                        let line = text.isEmpty ? "Joining your takes on the server" : text
                        DispatchQueue.main.async { self?.publish("\(line) · \(progress)%", Double(progress) / 100) }
                    }
                    await record { $0.stitchedID = joined.id; $0.stitchedName = joined.name; $0.stitchedSize = joined.size }
                } catch is CancellationError {
                    return
                } catch {
                    await fail(error.localizedDescription)
                    return
                }
            } else if let only = names.first, let clip = latest.ids[only] {
                // One take: nothing to join, the uploaded take itself is the video.
                await record { $0.stitchedID = clip; $0.stitchedName = only; $0.stitchedSize = sizes.first ?? 0 }
            }
            guard let refreshed = await snapshot(), refreshed.stitchedID != nil else {
                await fail("The server did not return the joined video.")
                return
            }
            latest = refreshed
        }
        guard let stitchedID = latest.stitchedID else { return }

        // The server now holds the joined video and every take under its parent: the originals can leave this iPhone.
        await MainActor.run {
            for name in names { try? FileManager.default.removeItem(at: Uploader.folder.appendingPathComponent(name)) }
        }

        // 2. Bring it to the phone.
        let file = Uploader.stitchedFile(stitchedID)
        await MainActor.run { self.savingStage = true }
        do {
            await show("Downloading the joined video · 0%", 0)
            try await Server.downloadStitched(server: server, id: stitchedID, to: file,
                                              expectedSize: latest.stitchedSize ?? 0) { [weak self] have, whole in
                let fraction = whole > 0 ? Double(have) / Double(whole) : 0
                DispatchQueue.main.async { self?.publish("Downloading the joined video · \(Int(fraction * 100))%", fraction) }
            }
            // 3. Photos.
            await show("Saving to Photos…", 1)
            try await PhotoSaver.save(file)
        } catch is CancellationError {
            return
        } catch {
            await failSaving(error.localizedDescription)
            return
        }

        await MainActor.run {
            try? FileManager.default.removeItem(at: file)
            self.finishCleanup()
            self.savingStage = false
            self.phase = .done
            self.message = "Saved to Photos. The joined video is also in CutAI under its parent video, ready for Auto-Cut."
            self.fraction = 1
        }
    }

    private func clearDoneBanner() async {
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

    private func failSaving(_ reason: String) async {
        await MainActor.run {
            self.phase = .failed
            self.message = "Could not save to Photos. \(reason) The joined video is safe on your server."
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
        waiting = max(0, queue.count - 1)
        if queue.isEmpty {
            UserDefaults.standard.removeObject(forKey: Uploader.queueKey)
        } else if let data = try? JSONEncoder().encode(queue) {
            UserDefaults.standard.set(data, forKey: Uploader.queueKey)
        }
    }

    /// The screen stays awake while a batch is on its way or the camera screen is open.
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = Uploader.recorderOpen || !queue.isEmpty
    }

    private func finishCleanup() {
        pending = nil
        persist()
        if let left = try? FileManager.default.contentsOfDirectory(atPath: Uploader.folder.path), left.isEmpty {
            try? FileManager.default.removeItem(at: Uploader.folder)
        }
    }
}
