import SwiftUI
import AVFoundation
import AVKit
import Combine

final class Camera: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let audio = AVAudioSession.sharedInstance()
    private let queue = DispatchQueue(label: "cutai.camera")
    private var device: AVCaptureDevice?
    private var recordingStartedAt: Date?
    private var elapsedTimer: Timer?
    @Published var mics: [AVAudioSessionPortDescription] = []
    @Published var mic = "none"
    @Published var recording = false
    @Published var takes: [URL] = []
    @Published var status = ""
    @Published var busy = false
    @Published var quality = "4K"
    @Published var fps = 30
    @Published var flash = false
    @Published var supportedFPS: [Int] = [30]
    @Published var zoom: CGFloat = 1.0
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var takeDurations: [URL: TimeInterval] = [:]
    @Published var takeSizes: [URL: Int64] = [:]
    @Published var currentTakeNumber = 1
    private let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    func start() {
        loadTakes()
        AVCaptureDevice.requestAccess(for: .video) { video in
            AVCaptureDevice.requestAccess(for: .audio) { sound in
                guard video && sound else { return self.say("Allow camera and mic in Settings.") }
                self.queue.async { self.configure() }
            }
        }
    }

    private func configure() {
        do {
            try audio.setCategory(.playAndRecord, mode: .videoRecording, options: [.allowBluetooth, .defaultToSpeaker])
            try audio.setActive(true)
            if let savedUID = UserDefaults.standard.string(forKey: "cutaiPreferredMicUID"),
               let savedInput = audio.availableInputs?.first(where: { $0.uid == savedUID }) {
                try audio.setPreferredInput(savedInput)
            } else if let external = audio.availableInputs?.first(where: {
                [.usbAudio, .bluetoothHFP, .headsetMic, .lineIn].contains($0.portType)
            }) {
                try audio.setPreferredInput(external)
            }

            session.beginConfiguration()
            session.automaticallyConfiguresApplicationAudioSession = false
            if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }
            let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            guard let camera else { throw Failure("No back camera is available.") }
            device = camera
            let videoInput = try AVCaptureDeviceInput(device: camera)
            if session.canAddInput(videoInput) { session.addInput(videoInput) }
            if let audioDevice = AVCaptureDevice.default(for: .audio) {
                let audioInput = try AVCaptureDeviceInput(device: audioDevice)
                if session.canAddInput(audioInput) { session.addInput(audioInput) }
            }
            if session.canAddOutput(output) { session.addOutput(output) }
            session.commitConfiguration()
            applyCaptureSettings()
            session.startRunning()
        } catch {
            say(error.localizedDescription)
        }
        refresh()
    }

    private func applyCaptureSettings() {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let targetWidth = quality == "4K" ? 3840 : 1920
            let targetHeight = quality == "4K" ? 2160 : 1080
            let matching = device.formats.filter { format in
                let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return Int(dimensions.width) >= (quality == "4K" ? 3000 : 1280)
                    && Int(dimensions.height) >= (quality == "4K" ? 2000 : 720)
            }
            let candidates = matching.isEmpty ? device.formats : matching
            let available = Set(candidates.flatMap { format in
                format.videoSupportedFrameRateRanges.flatMap { range in
                    [30, 60, 120].filter { Double($0) >= range.minFrameRate && Double($0) <= range.maxFrameRate }
                }
            })
            let rates = available.sorted()
            let actualFPS = rates.contains(fps) ? fps : (rates.min(by: { abs($0 - fps) < abs($1 - fps) }) ?? 30)
            let chosen = candidates
                .filter { format in format.videoSupportedFrameRateRanges.contains {
                    Double(actualFPS) >= $0.minFrameRate && Double(actualFPS) <= $0.maxFrameRate
                }}
                .min { lhs, rhs in
                    let a = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
                    let b = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
                    let areaA = Int(a.width) * Int(a.height)
                    let areaB = Int(b.width) * Int(b.height)
                    let targetArea = targetWidth * targetHeight
                    return abs(areaA - targetArea) < abs(areaB - targetArea)
                }
            if let chosen {
                device.activeFormat = chosen
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(actualFPS))
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(actualFPS))
                DispatchQueue.main.async {
                    self.supportedFPS = rates.isEmpty ? [30] : rates
                    if self.fps != actualFPS { self.fps = actualFPS }
                }
                let dimensions = CMVideoFormatDescriptionGetDimensions(chosen.formatDescription)
                if Int(dimensions.width) < targetWidth || Int(dimensions.height) < targetHeight {
                    DispatchQueue.main.async { self.status = "This camera cannot provide the selected resolution at \(actualFPS) FPS." }
                }
            }
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            if device.hasTorch {
                if flash { try device.setTorchModeOn(level: 1.0) }
                else if device.isTorchModeSupported(.off) { device.torchMode = .off }
            }
            let clampedZoom = min(max(zoom, 1.0), device.activeFormat.videoMaxZoomFactor)
            device.videoZoomFactor = clampedZoom
            DispatchQueue.main.async { self.zoom = clampedZoom }
        } catch {
            say("Camera setting unavailable: \(error.localizedDescription)")
        }
    }

    func focus(at point: CGPoint) {
        queue.async {
            guard let device = self.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                let p = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = p
                    if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = p
                    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                }
            } catch { self.say("Could not focus camera: \(error.localizedDescription)") }
        }
    }

    func setZoom(_ value: CGFloat) {
        zoom = value
        queue.async {
            guard let device = self.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                let factor = min(max(value, 1.0), device.activeFormat.videoMaxZoomFactor)
                device.videoZoomFactor = factor
            } catch { self.say("Zoom unavailable: \(error.localizedDescription)") }
        }
    }

    var maximumZoom: CGFloat { device?.activeFormat.videoMaxZoomFactor ?? 5.0 }

    func setQuality(_ value: String) {
        guard !recording else { return }
        quality = value
        queue.async { self.applyCaptureSettings() }
    }

    func setFPS(_ value: Int) {
        guard !recording else { return }
        fps = value
        queue.async { self.applyCaptureSettings() }
    }

    func toggleFlash() {
        guard !recording else { return }
        flash.toggle()
        queue.async { self.applyCaptureSettings() }
    }

    func refresh() {
        DispatchQueue.main.async {
            self.mics = self.audio.availableInputs ?? []
            self.mic = self.audio.currentRoute.inputs.first?.portName ?? "none"
        }
    }

    func pick(_ port: AVAudioSessionPortDescription) {
        do {
            try audio.setPreferredInput(port)
            AudioRouteBridge.remember(port)
        } catch { say(error.localizedDescription) }
        refresh()
    }

    func toggle() {
        if output.isRecording { output.stopRecording(); return }
        guard takes.count < 20 else { return say("CutAI supports up to 20 takes per submission. Finish and submit this batch first.") }
        guard session.isRunning else { return say("Camera is not ready.") }
        currentTakeNumber = takes.count + 1
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("Take\(currentTakeNumber)_\(stamp).mov")
        output.connection(with: .video)?.videoRotationAngle = 90
        output.startRecording(to: url, recordingDelegate: self)
        recordingStartedAt = Date()
        elapsedSeconds = 0
        DispatchQueue.main.async { self.recording = true; self.status = "Recording \(self.quality) · \(self.fps) FPS" }
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let start = self.recordingStartedAt else { return }
            DispatchQueue.main.async { self.elapsedSeconds = Date().timeIntervalSince(start) }
        }
    }

    func fileOutput(_ o: AVCaptureFileOutput, didFinishRecordingTo url: URL, from c: [AVCaptureConnection], error: Error?) {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingStartedAt = nil
        DispatchQueue.main.async {
            self.recording = false
            if let error { self.status = error.localizedDescription }
            self.elapsedSeconds = 0
            self.loadTakes()
        }
    }

    func stop() {
        elapsedTimer?.invalidate()
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    private func loadTakes() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let videos = files.filter { $0.pathExtension == "mov" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var durations: [URL: TimeInterval] = [:]
        var sizes: [URL: Int64] = [:]
        for file in videos {
            let asset = AVURLAsset(url: file)
            let seconds = CMTimeGetSeconds(asset.duration)
            durations[file] = seconds.isFinite ? seconds : 0
            let byteCount = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            sizes[file] = Int64(byteCount)
        }
        DispatchQueue.main.async {
            self.takes = videos
            self.takeDurations = durations
            self.takeSizes = sizes
        }
    }

    var totalDuration: TimeInterval { takeDurations.values.reduce(0, +) }

    func formatted(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let minutes = total / 60
        let remainder = total % 60
        if minutes > 0 { return "\(minutes) min & \(remainder) sec" }
        return "\(remainder) sec"
    }

    func removeTake(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        takes.removeAll { $0 == url }
        takeDurations.removeValue(forKey: url)
        takeSizes.removeValue(forKey: url)
        loadTakes()
    }

    func say(_ text: String) { DispatchQueue.main.async { self.status = text } }

    @MainActor
    func upload(to server: URL, autoExport: Bool) async {
        busy = true
        defer { busy = false; loadTakes() }
        do {
            let files = takes
            guard !files.isEmpty else { throw Failure("Record at least one take first.") }
            var ids: [String] = []
            for (i, file) in files.enumerated() {
                status = "Uploading take \(i + 1) of \(files.count)…"
                let id = try await Server.upload(server, file)
                ids.append(id)
            }
            if ids.count == 1 {
                status = "Starting Auto-Cut…"
                _ = try await Server.json(server, "api/clip/\(ids[0])/pipeline",
                                          ["opts": [String: Any](), "auto_export": autoExport])
                for file in files { try? FileManager.default.removeItem(at: file) }
                takes.removeAll()
                status = autoExport ? "Uploaded. Auto-Cut and export started." : "Uploaded. Auto-Cut started (export not requested)."
            } else {
                status = "Submitting \(ids.count) takes in your selected order…"
                let reply = try await Server.json(server, "api/combine", [
                    "ids": ids, "opts": [String: Any](), "auto_pipeline": true,
                    "auto_export": autoExport, "delete_takes": false
                ])
                guard let job = reply["job"] as? String else {
                    throw Failure((reply["error"] as? String) ?? "CutAI did not start stitching your takes.")
                }
                for file in files { try? FileManager.default.removeItem(at: file) }
                takes.removeAll()
                status = "Stitching takes and starting Auto-Cut…"
                var finished = false
                for _ in 0..<900 {
                    let state = try await Server.get(server, "api/job/\(job)")
                    let jobStatus = state["status"] as? String ?? ""
                    if jobStatus == "done" { finished = true; break }
                    if jobStatus == "error" {
                        throw Failure((state["msg"] as? String) ?? "CutAI could not process the takes.")
                    }
                    if let message = state["msg"] as? String, !message.isEmpty { status = message }
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                }
                if !finished { throw Failure("The server is still processing your takes. Check the CutAI queue before submitting again.") }
                status = autoExport ? "All takes stitched. Auto-Cut and export completed." : "All takes stitched. Auto-Cut completed (no export requested)."
            }
        } catch {
            status = "Submit stopped: \(error.localizedDescription)"
        }
    }
}

struct Preview: UIViewRepresentable {
    let session: AVCaptureSession
    let focus: (CGPoint) -> Void
    final class View: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
    func makeUIView(context: Context) -> View {
        let view = View()
        let layer = view.layer as! AVCaptureVideoPreviewLayer
        layer.session = session
        layer.videoGravity = .resizeAspectFill
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        view.addGestureRecognizer(tap)
        return view
    }
    func updateUIView(_ view: View, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(focus: focus) }
    final class Coordinator: NSObject {
        let focus: (CGPoint) -> Void
        init(focus: @escaping (CGPoint) -> Void) { self.focus = focus }
        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let point = gesture.location(in: view)
            let layer = view.layer as! AVCaptureVideoPreviewLayer
            focus(layer.captureDevicePointConverted(fromLayerPoint: point))
        }
    }
}

struct TakeReview: View {
    @Binding var takes: [URL]
    let durations: [URL: TimeInterval]
    let sizes: [URL: Int64]
    let submit: (Bool) -> Void
    let recordMore: () -> Void
    let delete: (URL) -> Void
    @State private var previewURL: URL?
    @State private var originalOrder: [URL] = []

    var body: some View {
        NavigationStack {
            List {
                Section("Review and arrange") {
                    ForEach(Array(takes.enumerated()), id: \.element) { index, file in
                        HStack(spacing: 12) {
                            Button { previewURL = file } label: {
                                Image(systemName: "play.circle.fill").font(.title2)
                            }
                            .buttonStyle(.plain)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Take \(index + 1)  [Prev Take \(previousNumber(for: file))]")
                                    .font(.subheadline.weight(.semibold))
                                Text(file.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                                Text("\(formatDuration(durations[file] ?? 0)) · \(formatSize(sizes[file] ?? 0)) MB")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) { delete(file) } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        .contentShape(Rectangle())
                    }
                    .onMove { takes.move(fromOffsets: $0, toOffset: $1) }
                }
                Section {
                    Text("Your takes will be uploaded in the order shown. Choose whether CutAI should export the result after Auto-Cut.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button { submit(true) } label: {
                        Label("Submit takes · Auto-Cut + Export", systemImage: "scissors")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(takes.isEmpty)
                    .bold()
                    Button { submit(false) } label: {
                        Label("Submit takes · Auto-Cut only", systemImage: "scissors")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(takes.isEmpty)
                }
            }
            .navigationTitle("Confirm your takes")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Record more", action: recordMore) }
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            .onAppear { if originalOrder.isEmpty { originalOrder = takes } }
            .sheet(item: Binding(get: { previewURL.map(PreviewItem.init) }, set: { previewURL = $0?.url })) { item in
                NavigationStack {
                    VideoPlayer(player: AVPlayer(url: item.url))
                        .ignoresSafeArea()
                        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { previewURL = nil } } }
                }
            }
        }
    }

    private func previousNumber(for file: URL) -> Int {
        (originalOrder.firstIndex(of: file) ?? takes.firstIndex(of: file) ?? 0) + 1
    }
    private func formatDuration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
    private func formatSize(_ bytes: Int64) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
}

private struct PreviewItem: Identifiable {
    let url: URL
    var id: URL { url }
    init(_ url: URL) { self.url = url }
}

struct Recorder: View {
    let server: URL
    @StateObject private var camera = Camera()
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing = false

    var body: some View {
        ZStack {
            Preview(session: camera.session, focus: camera.focus(at:)).ignoresSafeArea()
            VStack(spacing: 10) {
                HStack {
                    Button("Close") { camera.stop(); dismiss() }
                    Spacer()
                    Menu("🎙 \(camera.mic)") {
                        ForEach(camera.mics, id: \.uid) { m in Button(m.portName) { camera.pick(m) } }
                    }.disabled(camera.recording)
                }
                HStack {
                    Picker("Quality", selection: Binding(get: { camera.quality }, set: { camera.setQuality($0) })) {
                        Text("HD").tag("HD")
                        Text("4K").tag("4K")
                    }.pickerStyle(.segmented).frame(maxWidth: 135).disabled(camera.recording)
                    Picker("FPS", selection: Binding(get: { camera.fps }, set: { camera.setFPS($0) })) {
                        ForEach(camera.supportedFPS, id: \.self) { Text("\($0)").tag($0) }
                    }.pickerStyle(.segmented).frame(maxWidth: 150).disabled(camera.recording)
                    Button { camera.toggleFlash() } label: {
                        Image(systemName: camera.flash ? "bolt.fill" : "bolt.slash")
                            .foregroundStyle(camera.flash ? .yellow : .white)
                            .padding(9).background(.black.opacity(0.45), in: Circle())
                    }.disabled(camera.recording)
                }
                HStack(spacing: 8) {
                    Image(systemName: "plus.magnifyingglass")
                    Slider(value: Binding(get: { camera.zoom }, set: { camera.setZoom($0) }),
                           in: 1...max(1.01, min(camera.maximumZoom, 8)))
                    Text(String(format: "%.1fx", camera.zoom)).monospacedDigit()
                }
                .padding(8).background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                Spacer()
                if camera.recording {
                    Text("Recording \(camera.quality) · \(camera.fps) FPS")
                        .font(.footnote.weight(.semibold))
                    Text(camera.formatted(camera.elapsedSeconds))
                        .font(.title3.monospacedDigit().weight(.bold))
                        .foregroundStyle(.red)
                } else {
                    Text(camera.status).font(.footnote).multilineTextAlignment(.center)
                }
                Button(camera.recording ? "■ Stop take \(camera.currentTakeNumber)" : "● Record take \(camera.takes.count + 1)") {
                    camera.toggle()
                }
                .font(.title2.bold()).tint(.red).disabled(camera.busy)
                HStack {
                    Text("\(camera.takes.count) take(s) recorded [\(camera.formatted(camera.totalDuration))]")
                        .font(.footnote)
                    Spacer()
                    Button("Finish & review") { reviewing = true }
                        .disabled(camera.recording || camera.takes.isEmpty || camera.busy)
                }
                .padding(.top, 4)
            }
            .padding().buttonStyle(.borderedProminent).foregroundStyle(.white)
        }
        .fullScreenCover(isPresented: $reviewing) {
            TakeReview(takes: $camera.takes, durations: camera.takeDurations, sizes: camera.takeSizes,
                       submit: { autoExport in
                           reviewing = false
                           Task { await camera.upload(to: server, autoExport: autoExport) }
                       },
                       recordMore: { reviewing = false },
                       delete: { camera.removeTake($0) })
        }
        .onAppear { camera.start(); UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { camera.stop(); UIApplication.shared.isIdleTimerDisabled = false }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in camera.refresh() }
    }
}
