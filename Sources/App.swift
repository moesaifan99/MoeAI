import SwiftUI
import WebKit
import AVFoundation

@main
struct MoeAIApp: App {
    var body: some Scene { WindowGroup { Home() } }
}

// Keeps the native recorder's selected external input active for the WKWebView camera.
final class AudioRouteBridge: NSObject, WKScriptMessageHandler {
    static let shared = AudioRouteBridge()
    private static let preferenceKey = "cutaiPreferredMicUID"

    static func remember(_ port: AVAudioSessionPortDescription) {
        UserDefaults.standard.set(port.uid, forKey: preferenceKey)
        prepare()
    }

    static func prepare() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .videoRecording,
                                    options: [.allowBluetooth, .defaultToSpeaker])
            try session.setActive(true)
            let inputs = session.availableInputs ?? []
            let savedUID = UserDefaults.standard.string(forKey: preferenceKey)
            let externalTypes: [AVAudioSession.Port] = [.usbAudio, .bluetoothHFP, .headsetMic, .lineIn]
            let preferred = inputs.first(where: { $0.uid == savedUID })
                ?? inputs.first(where: { externalTypes.contains($0.portType) })
            if let preferred { try session.setPreferredInput(preferred) }
        } catch {
            print("MoeAI audio route: \(error.localizedDescription)")
        }
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        Self.prepare()
    }
}

/// "1.6.0" from the app's Info.plist (MARKETING_VERSION in project.yml).
private let appVersion: String =
    (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"

struct Home: View {
    @AppStorage("server") private var server = ""
    @State private var draft = ""
    @State private var recording = false
    @State private var reload = UUID()
    @State private var confirmDiscard = false
    @ObservedObject private var uploader = Uploader.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        if let url = URL(string: server), url.scheme == "https" {
            VStack(spacing: 0) {
                Web(url: url).id(reload)
                UploadBanner(uploader: uploader,
                             retry: { uploader.retry(server: url) },
                             discard: { confirmDiscard = true })
                HStack {
                    HStack(spacing: 8) {
                        Button("Server") { draft = server; server = "" }
                        Text("v\(appVersion)").font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("● Record") { recording = true }.bold().tint(.red)
                    Button("Reload") { reload = UUID() }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }.padding()
            }
            .fullScreenCover(isPresented: $recording, onDismiss: {
                AudioRouteBridge.prepare()
                reload = UUID()
            }) {
                Recorder(server: url)
            }
            .onAppear {
                AudioRouteBridge.prepare()
                uploader.resumeIfNeeded(server: url)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { uploader.resumeIfNeeded(server: url) }
            }
            .confirmationDialog(uploader.savingStage ? "Skip saving the joined video to Photos? It stays on your server."
                                                     : "Delete the takes that could not be sent?",
                                isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button(uploader.savingStage ? "Skip saving" : "Delete takes", role: .destructive) { uploader.discard() }
                Button(uploader.savingStage ? "Keep it" : "Keep them", role: .cancel) {}
            }
        } else {
            Form {
                TextField("https://your-pc.tailnet.ts.net", text: $draft)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Connect") { server = draft.trimmingCharacters(in: .whitespaces) }
            }
        }
    }
}

struct Web: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.userContentController.add(AudioRouteBridge.shared, name: "cutaiAudioRoute")
        let view = WKWebView(frame: .zero, configuration: config)
        view.load(URLRequest(url: url))
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// Progress of the background upload, shown on the home screen after you leave the camera.
struct UploadBanner: View {
    @ObservedObject var uploader: Uploader
    let retry: () -> Void
    let discard: () -> Void

    var body: some View {
        if uploader.phase != .idle {
            VStack(alignment: .leading, spacing: 6) {
                Text(uploader.message)
                    .font(.footnote.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if uploader.waiting > 0 {
                    Text("\(uploader.waiting) more \(uploader.waiting == 1 ? "batch" : "batches") waiting to be sent.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if uploader.phase == .uploading {
                    ProgressView(value: uploader.fraction)
                }
                if uploader.phase == .failed {
                    HStack(spacing: 16) {
                        Button("Retry", action: retry).bold()
                        Button(uploader.savingStage ? "Skip saving" : "Delete takes", role: .destructive, action: discard)
                    }
                    .font(.footnote)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground))
        }
    }
}
