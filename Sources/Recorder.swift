import SwiftUI
import AVFoundation
import AVKit

final class Camera: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let audio = AVAudioSession.sharedInstance()
    private let queue = DispatchQueue(label: "cutai.camera")
    private var device: AVCaptureDevice?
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
            if device.hasTorch {
                if flash { try device.setTorchModeOn(level: 1.0) }
                else if device.isTorchModeSupported(.off) { device.torchMode = .off }
            }
        } catch {
            say("Camera setting unavailable: \(error.localizedDescription)")
        }
    }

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
        let url = folder.appendingPathComponent("take_\(Int(Date().timeIntervalSince1970 * 1000)).mov")
        output.connection(with: .video)?.videoRotationAngle = 90
        output.startRecording(to: url, recordingDelegate: self)
        DispatchQueue.main.async { self.recording = true; self.status = "Recording \(self.quality) · \(self.fps) FPS" }
    }

    func fileOutput(_ o: AVCaptureFileOutput, didFinishRecordingTo url: URL, from c: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async {
            self.recording = false
            if let error { self.status = error.localizedDescription }
            self.loadTakes()
        }
    }

    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    private func loadTakes() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        DispatchQueue.main.async {
            self.takes = files.filter { $0.pathExtension == "mov" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
    }

    func removeTake(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        takes.removeAll { $0 == url }
    }

    func say(_ text: String) { DispatchQueue.main.async { self.status = text } }

    @MainActor
    func upload(to server: URL) async {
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
                                          ["opts": [String: Any](), "auto_export": true])
                for file in files { try? FileManager.default.removeItem(at: file) }
                takes.removeAll()
                status = "Uploaded. Auto-Cut started."
            } else {
                status = "Submitting \(ids.count) takes in your selected order…"
                let reply = try await Server.json(server, "api/combine", [
                    "ids": ids,
                    "opts": [String: Any](),
                    "auto_pipeline": true,
                    "auto_export": true,
                    "delete_takes": false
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
                    if jobStatus == "done" {
                        finished = true
                        break
                    }
                    if jobStatus == "error" {
                        throw Failure((state["msg"] as? String) ?? "CutAI could not process the takes.")
                    }
                    if let message = state["msg"] as? String, !message.isEmpty { status = message }
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                }
                if !finished { throw Failure("The server is still processing your takes. Check the CutAI queue before submitting again.") }
                status = "All takes stitched. Auto-Cut and export completed."
            }
        } catch {
            status = "Submit stopped: \(error.localizedDescription)"
        }
    }
}

struct Preview: UIViewRepresentable {
    let session: AVCaptureSession
    final class View: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
    func makeUIView(context: Context) -> View {
        let view = View()
        let layer = view.layer as! AVCaptureVideoPreviewLayer
        layer.session = session
        layer.videoGravity = .resizeAspectFill
        return view
    }
    func updateUIView(_ view: View, context: Context) {}
}

struct TakeReview: View {
    @Binding var takes: [URL]
    let submit: () -> Void
    let recordMore: () -> Void
    let delete: (URL) -> Void
    @State private var previewURL: URL?

    var body: some View {
        NavigationStack {
            List {
                Section("Review and arrange") {
                    ForEach(takes, id: \.self) { file in
                        HStack {
                            Button { previewURL = file } label: {
                                Image(systemName: "play.circle.fill").font(.title2)
                            }
                            VStack(alignment: .leading) {
                                Text(file.lastPathComponent).font(.subheadline)
                                Text("Video take").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) { delete(file) } label: {
                                Image(systemName: "trash")
                            }
                        }
                    }
                    .onMove { takes.move(fromOffsets: $0, toOffset: $1) }
                }
                Section {
                    Text("Your takes will be uploaded in the order shown. You can record more before submitting.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Confirm your takes")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Record more", action: recordMore) }
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
                ToolbarItem(placement: .bottomBar) {
                    Button("Submit \(takes.count) take(s) & Cut", action: submit)
                        .disabled(takes.isEmpty)
                        .bold()
                }
            }
            .sheet(item: Binding(get: { previewURL.map(PreviewItem.init) }, set: { previewURL = $0?.url })) { item in
                VideoPlayer(player: AVPlayer(url: item.url))
            }
        }
    }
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
            Preview(session: camera.session).ignoresSafeArea()
            VStack(spacing: 12) {
                HStack {
                    Button("Close") { dismiss() }.disabled(camera.recording || camera.busy)
                    Spacer()
                    Menu("🎙 \(camera.mic)") {
                        ForEach(camera.mics, id: \.uid) { m in Button(m.portName) { camera.pick(m) } }
                    }.disabled(camera.recording)
                }
                HStack {
                    Picker("Quality", selection: Binding(get: { camera.quality }, set: { camera.setQuality($0) })) {
                        Text("HD").tag("HD")
                        Text("4K").tag("4K")
                    }.pickerStyle(.segmented).frame(maxWidth: 150).disabled(camera.recording)
                    Picker("FPS", selection: Binding(get: { camera.fps }, set: { camera.setFPS($0) })) {
                        ForEach(camera.supportedFPS, id: \.self) { Text("\($0)").tag($0) }
                    }.pickerStyle(.segmented).frame(maxWidth: 180).disabled(camera.recording)
                    Button { camera.toggleFlash() } label: {
                        Image(systemName: camera.flash ? "bolt.fill" : "bolt.slash")
                            .foregroundStyle(camera.flash ? .yellow : .white)
                            .padding(10).background(.black.opacity(0.45), in: Circle())
                    }.disabled(camera.recording)
                }
                Spacer()
                Text(camera.status).font(.footnote).multilineTextAlignment(.center)
                Button(camera.recording ? "■ Stop take" : "● Record take") { camera.toggle() }
                    .font(.title2.bold()).tint(.red).disabled(camera.busy)
                HStack {
                    Text("\(camera.takes.count) take(s) recorded")
                    Spacer()
                    Button("Finish & review") { reviewing = true }
                        .disabled(camera.recording || camera.takes.isEmpty || camera.busy)
                }
                .padding(.top, 4)
            }
            .padding().buttonStyle(.borderedProminent).foregroundStyle(.white)
        }
        .fullScreenCover(isPresented: $reviewing) {
            TakeReview(takes: $camera.takes,
                       submit: {
                           reviewing = false
                           Task { await camera.upload(to: server) }
                       },
                       recordMore: { reviewing = false },
                       delete: { camera.removeTake($0) })
        }
        .onAppear { camera.start(); UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { camera.stop(); UIApplication.shared.isIdleTimerDisabled = false }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in camera.refresh() }
    }
}
