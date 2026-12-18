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

    var body: some View {
        if let url = URL(string: server), url.scheme == "https" {
            VStack(spacing: 0) {
                Web(url: url).id(reload)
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
            .onAppear { AudioRouteBridge.prepare() }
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
