import SwiftUI
import WebKit

@main
struct CutAIApp: App {
    var body: some Scene { WindowGroup { Home() } }
}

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
                    Button("Server") { draft = server; server = "" }
                    Spacer()
                    Button("● Record") { recording = true }.bold().tint(.red)
                    Spacer()
                    Button("Reload") { reload = UUID() }
                }.padding()
            }
            .fullScreenCover(isPresented: $recording, onDismiss: { reload = UUID() }) {
                Recorder(server: url)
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
        let view = WKWebView(frame: .zero, configuration: config)
        view.load(URLRequest(url: url))
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
