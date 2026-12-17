import SwiftUI
import AVFoundation

final class Camera: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let audio = AVAudioSession.sharedInstance()
    private let queue = DispatchQueue(label: "camera")
    private var device: AVCaptureDevice?
    @Published var mics: [AVAudioSessionPortDescription] = []
    @Published var mic = "none"
    @Published var recording = false
    @Published var takes: [URL] = []
    @Published var status = ""
    @Published var busy = false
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
            session.beginConfiguration()
            session.automaticallyConfiguresApplicationAudioSession = false
            session.sessionPreset = session.canSetSessionPreset(.hd4K3840x2160) ? .hd4K3840x2160 : .high
            device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            for d in [device, AVCaptureDevice.default(for: .audio)].compactMap({ $0 }) {
                let input = try AVCaptureDeviceInput(device: d)
                if session.canAddInput(input) { session.addInput(input) }
            }
            if session.canAddOutput(output) { session.addOutput(output) }
            session.commitConfiguration()
            session.startRunning()
        } catch { say(error.localizedDescription) }
        refresh()
    }

    func refresh() {
        DispatchQueue.main.async {
            self.mics = self.audio.availableInputs ?? []
            self.mic = self.audio.currentRoute.inputs.first?.portName ?? "none"
        }
    }

    func pick(_ port: AVAudioSessionPortDescription) {
        do { try audio.setPreferredInput(port) } catch { say(error.localizedDescription) }
        refresh()
    }

    func toggle() {
        if output.isRecording { output.stopRecording(); return }
        guard session.isRunning else { return say("Camera is not ready.") }
        let url = folder.appendingPathComponent("take_\(Int(Date().timeIntervalSince1970)).mov")
        output.connection(with: .video)?.videoRotationAngle = 90
        output.startRecording(to: url, recordingDelegate: self)
        recording = true
    }

    func fileOutput(_ o: AVCaptureFileOutput, didFinishRecordingTo url: URL, from c: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async {
            self.recording = false
            if let error { self.status = error.localizedDescription }
            self.loadTakes()
        }
    }

    func stop() {
        queue.async { self.session.stopRunning() }
    }

    private func loadTakes() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        takes = files.filter { $0.pathExtension == "mov" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func say(_ text: String) { DispatchQueue.main.async { self.status = text } }

    @MainActor
    func upload(to server: URL) async {
        busy = true
        defer { busy = false; loadTakes() }
        do {
            let files = takes
            var group: String?
            if files.count > 1 {
                let reply = try await Server.json(server, "api/take-group", [:])
                group = (reply["group"] as? [String: Any])?["id"] as? String
                guard group != nil else { throw Failure("Could not create the take group.") }
            }
            for (i, file) in files.enumerated() {
                status = "Uploading take \(i + 1) of \(files.count)…"
                let id = try await Server.upload(server, file)
                if let group {
                    _ = try await Server.json(server, "api/take-group/\(group)/attach", ["clip_id": id, "take_number": i + 1])
                } else {
                    _ = try await Server.json(server, "api/clip/\(id)/pipeline", ["opts": [String: Any](), "auto_export": true])
                }
                try FileManager.default.removeItem(at: file)
            }
            status = group == nil ? "Uploaded. Auto-Cut started." : "Uploaded. Run Auto-Cut on the group in the queue."
        } catch { status = "Upload stopped: \(error.localizedDescription)" }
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

struct Recorder: View {
    let server: URL
    @StateObject private var camera = Camera()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Preview(session: camera.session).ignoresSafeArea()
            VStack {
                HStack {
                    Button("Close") { dismiss() }.disabled(camera.recording || camera.busy)
                    Spacer()
                    Menu("🎙 \(camera.mic)") {
                        ForEach(camera.mics, id: \.uid) { m in Button(m.portName) { camera.pick(m) } }
                    }.disabled(camera.recording)
                }
                Spacer()
                Text(camera.status)
                Button(camera.recording ? "■ Stop" : "● Record") { camera.toggle() }
                    .font(.title).tint(.red).disabled(camera.busy)
                if !camera.takes.isEmpty && !camera.recording {
                    Button("Upload \(camera.takes.count) take(s)") { Task { await camera.upload(to: server) } }
                        .disabled(camera.busy)
                }
            }
            .padding().buttonStyle(.borderedProminent).foregroundStyle(.white)
        }
        .onAppear { camera.start(); UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { camera.stop(); UIApplication.shared.isIdleTimerDisabled = false }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in camera.refresh() }
    }
}
