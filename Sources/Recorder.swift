import SwiftUI
import UIKit
import AVFoundation
import AVKit

/// Camera preview with (silent) tap-to-focus and two-finger pinch-to-zoom.
struct Preview: UIViewRepresentable {
    let session: AVCaptureSession
    let onTap: (CGPoint, CGPoint) -> Void                      // (point in view, point in camera space)
    let onPinch: (UIGestureRecognizer.State, CGFloat) -> Void  // (state, scale)

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        let layer = view.layer as! AVCaptureVideoPreviewLayer
        layer.session = session
        layer.videoGravity = .resizeAspectFill
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        view.addGestureRecognizer(tap)
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinched(_:)))
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onPinch = onPinch
    }

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap, onPinch: onPinch) }

    final class Coordinator: NSObject {
        var onTap: (CGPoint, CGPoint) -> Void
        var onPinch: (UIGestureRecognizer.State, CGFloat) -> Void
        init(onTap: @escaping (CGPoint, CGPoint) -> Void,
             onPinch: @escaping (UIGestureRecognizer.State, CGFloat) -> Void) {
            self.onTap = onTap
            self.onPinch = onPinch
        }
        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let point = gesture.location(in: view)
            let layer = view.layer as! AVCaptureVideoPreviewLayer
            onTap(point, layer.captureDevicePointConverted(fromLayerPoint: point))
        }
        @objc func pinched(_ gesture: UIPinchGestureRecognizer) {
            onPinch(gesture.state, gesture.scale)
        }
    }
}

struct TakeReview: View {
    @Binding var takes: [URL]
    let durations: [URL: TimeInterval]
    let sizes: [URL: Int64]
    let infos: [URL: String]
    /// .cut = "Submit & Cut" of the CutAI web app, .stitchSave = its "Stitch & save to phone".
    let submit: (SubmitMode) -> Void
    /// One take is not submitted (same as the web app): it is saved to Photos and stays in the takes.
    let saveSingle: (URL) async -> String
    let recordMore: () -> Void
    let delete: (URL) -> Void
    @State private var previewItem: PreviewItem?
    @State private var originalOrder: [URL] = []
    @State private var notice: String?
    @State private var savingSingle = false

    var body: some View {
        NavigationStack {
            List {
                Section("Review and arrange") {
                    ForEach(Array(takes.enumerated()), id: \.element) { index, file in
                        HStack(spacing: 12) {
                            Button { previewItem = PreviewItem(file) } label: {
                                Image(systemName: "play.circle.fill").font(.title2)
                            }
                            .buttonStyle(.plain)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Take \(index + 1)  [Prev Take \(previousNumber(for: file))]")
                                    .font(.subheadline.weight(.semibold))
                                Text(file.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                                Text("\(formatDuration(durations[file] ?? 0)) · \(formatSize(sizes[file] ?? 0)) MB")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let info = infos[file] {
                                    Text(info).font(.caption2).foregroundStyle(.secondary)
                                }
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
                    Text("Your takes are joined in the order shown, under one parent video on your CutAI server. The camera closes and sending carries on in the background.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button { submit(.cut) } label: {
                        Label("Submit takes · Auto-Cut + Export", systemImage: "scissors")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(takes.isEmpty)
                    .bold()
                    Text("Submit & Cut: joins the takes, then Auto-Cut and export run on the server.")
                        .font(.caption2).foregroundStyle(.secondary)
                    Button {
                        if takes.count == 1, let only = takes.first {
                            guard !savingSingle else { return }
                            savingSingle = true
                            Task {
                                notice = await saveSingle(only)
                                savingSingle = false
                            }
                        } else {
                            submit(.stitchSave)
                        }
                    } label: {
                        Label(takes.count > 1 ? "Submit takes · Stitch & Save to Phone" : "Save take to Phone",
                              systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(takes.isEmpty || savingSingle)
                    Text(takes.count > 1
                         ? "Stitch & save to phone: joins the takes under the parent video (no Auto-Cut), then saves the joined video to Photos."
                         : "One take is not sent: it is saved to Photos and stays in your takes.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Confirm your takes")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Record more", action: recordMore) }
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            .alert("Save to phone", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(notice ?? "")
            }
            .onAppear { if originalOrder.isEmpty { originalOrder = takes } }
        }
        // The player is an overlay, not a cover, so the list stays visible behind it while it is pulled down
        // (as in the Photos app). It is created once per take and removed when it closes.
        .overlay {
            if let item = previewItem {
                TakePlayerScreen(url: item.url) { previewItem = nil }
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

/// Owns exactly one AVPlayer for one take.
private final class PlayerHolder: ObservableObject {
    let player: AVPlayer
    init(url: URL) {
        player = AVPlayer(url: url)
        player.actionAtItemEnd = .pause
    }
}

private struct PlayerController: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.videoGravity = .resizeAspect
        controller.allowsPictureInPicturePlayback = false
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.view.backgroundColor = .black
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}

/// The take player. Pull it down to close it, as in the Photos app: the video follows your finger, the screen
/// behind it fades, and it closes when you let go past the middle or flick down. Done closes it too.
private struct TakePlayerScreen: View {
    let close: () -> Void
    @StateObject private var holder: PlayerHolder
    /// How far the video is pulled down, in points.
    @State private var pull: CGFloat = 0
    /// True while the current gesture is a downward pull. A sideways drag (scrubbing) is left to the player.
    @State private var pulling = false

    init(url: URL, close: @escaping () -> Void) {
        self.close = close
        _holder = StateObject(wrappedValue: PlayerHolder(url: url))
    }

    /// 0 at rest, 1 once the video is pulled 400 points down.
    private var progress: CGFloat { min(1, max(0, pull / 400)) }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
                .opacity(1 - Double(progress) * 0.6)
                .ignoresSafeArea()
            PlayerController(player: holder.player)
                .ignoresSafeArea()
                .scaleEffect(1 - progress * 0.12)
                .offset(y: pull)
                .simultaneousGesture(pullDown)
            Button(action: close) {
                Text("Done")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(glassFill, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 8).padding(.trailing, 16)
            .opacity(1 - Double(progress))
        }
        .onAppear { holder.player.play() }
        .onDisappear { holder.player.pause() }
    }

    private var pullDown: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                if !pulling {
                    // Decided once per gesture: it is a pull only if it starts mostly downward.
                    let dy = value.translation.height
                    guard dy > 0, dy > abs(value.translation.width) * 1.5 else { return }
                    pulling = true
                }
                pull = max(0, value.translation.height)
            }
            .onEnded { value in
                guard pulling else { return }
                pulling = false
                if pull > 150 || value.predictedEndTranslation.height > 500 {
                    // Slide the rest of the way off the bottom, then close.
                    withAnimation(.easeIn(duration: 0.22), completionCriteria: .logicallyComplete) {
                        pull = 1000
                    } completion: {
                        close()
                    }
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        pull = 0
                    }
                }
            }
    }
}


// MARK: - Small building blocks

/// Capsule with several choices, the selected one in white (like HD | 4K or 30 | 60 | 120).
private struct PillGroup: View {
    let labels: [String]
    let enabled: [Bool]
    let selected: Int
    let tap: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                Button { tap(index) } label: {
                    Text(label)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(index == selected ? Color.black : Color.white)
                        .frame(minWidth: 28)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 8)
                        .background(index == selected ? Color.white : Color.clear, in: Capsule())
                        .opacity(enabled[index] ? 1 : 0.35)
                        // A clear background is invisible to touches, so without this only the tiny text of
                        // an unselected pill could be tapped and the rest of taps fell through to the
                        // camera (yellow focus box). The whole capsule must count as the button.
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!enabled[index])
            }
        }
        .padding(3)
        .background(glassFill, in: Capsule())
    }
}

private struct GlassCircleButton: View {
    let systemName: String
    var tint: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 38, height: 38)
                .background(glassFill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Recorder screen

struct Recorder: View {
    let server: URL
    @StateObject private var camera = Camera()
    @ObservedObject private var uploader = Uploader.shared
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing = false
    @State private var dialOpen = false
    @State private var dialHide: DispatchWorkItem?
    @State private var flipTurns = 0
    @State private var exiting = false
    @State private var scriptDialogOpen = false
    @State private var scriptCameraOpen = false
    @State private var scriptLibraryOpen = false
    @State private var scriptShown = true
    @State private var dragOffset = CGSize.zero
    // Teleprompter position (fraction of the screen, centre point) and width (fraction of the screen width).
    @AppStorage("teleprompter.x") private var scriptX = 0.5
    @AppStorage("teleprompter.y") private var scriptY = 0.45
    @AppStorage("teleprompter.width") private var scriptWidth = 0.7
    @State private var showingLines = false   // false = the photo (the default), true = the words read from it

    var body: some View {
        ZStack {
            Preview(
                session: camera.session,
                onTap: { _, devicePoint in camera.focus(at: devicePoint) },   // focuses silently: no square
                onPinch: { state, scale in handlePinch(state, scale) }
            )
            .ignoresSafeArea()
            .blur(radius: camera.flipping ? 22 : 0)
            .animation(.easeInOut(duration: 0.25), value: camera.flipping)

            VStack(spacing: 10) {
                VStack(spacing: 10) {
                    topBar
                    if !camera.recording { qualityRow }
                    formatPill
                    statusLine
                    sendingLine
                }
                .padding(.horizontal, 16)

                Spacer()

                macroBadge
                zoomArea
                bottomBar.padding(.horizontal, 24)
            }
            .padding(.bottom, 28)   // controls sit higher, clear of the bottom edge
        }
        .background(Color.black)
        .overlay { teleprompterLayer }
        .fullScreenCover(isPresented: $reviewing) {
            TakeReview(takes: $camera.takes, durations: camera.takeDurations, sizes: camera.takeSizes,
                       infos: camera.takeInfo,
                       submit: { mode in
                           // Hand the takes to the background uploader and leave the camera. Upload, stitching
                           // and (for Submit & Cut) Auto-Cut + export carry on without this screen.
                           if camera.handOff(to: server, autoExport: true, mode: mode) {
                               exiting = true
                               reviewing = false
                               DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { dismiss() }
                           }
                       },
                       saveSingle: { url in
                           do {
                               try await PhotoSaver.save(url)
                               return "Saved to Photos. The take is still in your takes."
                           } catch {
                               return "Could not save to Photos. \(error.localizedDescription)"
                           }
                       },
                       recordMore: { reviewing = false },
                       delete: { camera.removeTake($0) })
        }
        .onChange(of: reviewing) { _, isReviewing in if !exiting { camera.setPreviewActive(!isReviewing) } }
        .onAppear { Uploader.recorderOpen = true; camera.start(); UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { Uploader.recorderOpen = false; camera.stop(); UIApplication.shared.isIdleTimerDisabled = Uploader.shared.isBusy }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in camera.refresh() }
        .confirmationDialog("Script", isPresented: $scriptDialogOpen, titleVisibility: .visible) {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Take Photo") { openScriptPicker(useCamera: true) }
            }
            Button("Choose from Library") { openScriptPicker(useCamera: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The words are read from the photo and shown as your teleprompter. It stays while you record and is removed only when you submit your takes.")
        }
        .fullScreenCover(isPresented: $scriptCameraOpen, onDismiss: { endScriptPicking() }) {
            ImagePicker(source: .camera) { image in
                if let image { camera.setScript(image); scriptShown = true; showingLines = false }
                scriptCameraOpen = false
            }
        }
        .sheet(isPresented: $scriptLibraryOpen, onDismiss: { endScriptPicking() }) {
            ImagePicker(source: .photoLibrary) { image in
                if let image { camera.setScript(image); scriptShown = true; showingLines = false }
                scriptLibraryOpen = false
            }
        }
    }

    // MARK: Pieces

    private var topBar: some View {
        HStack {
            if camera.recording {
                Color.clear.frame(width: 38, height: 38)
                Spacer()
                HStack(spacing: 6) {
                    Circle().fill(Color.white).frame(width: 7, height: 7)
                    Text(camera.clock(camera.elapsedSeconds))
                        .font(.system(size: 14, weight: .bold).monospacedDigit())
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Color(red: 0.86, green: 0.0, blue: 0.0), in: Capsule())
                Spacer()
            } else {
                GlassCircleButton(systemName: "xmark") { camera.stop(); dismiss() }
                Spacer()
                micMenu
                Spacer()
            }
            GlassCircleButton(systemName: camera.flash && camera.canFlash ? "bolt.fill" : "bolt.slash",
                              tint: camera.flash && camera.canFlash ? cutaiYellow : Color.white) { camera.toggleFlash() }
                .opacity(camera.canFlash ? 1 : 0.35)
        }
    }

    private var micMenu: some View {
        Menu {
            ForEach(camera.mics, id: \.uid) { m in Button(m.portName) { camera.pick(m) } }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "mic").font(.system(size: 11, weight: .semibold))
                Text(camera.mic.replacingOccurrences(of: "iPhone Microphone", with: "iPhone Mic"))
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(glassFill, in: Capsule())
        }
    }

    private var qualityRow: some View {
        let rates = [30, 60, 120]
        return HStack(spacing: 8) {
            PillGroup(labels: ["HD", "4K"], enabled: [true, true],
                      selected: camera.quality == "4K" ? 1 : 0) { camera.setQuality($0 == 1 ? "4K" : "HD") }
            PillGroup(labels: rates.map { String($0) },
                      enabled: rates.map { camera.supportedFPS.contains($0) },
                      selected: rates.firstIndex(of: camera.fps) ?? 0) { camera.setFPS(rates[$0]) }
        }
    }

    /// Camera emoji under the X, to the left of HD. Opens the choice of a photo for the script.
    private var scriptButton: some View {
        Button { scriptTapped() } label: {
            Text("📷")
                .font(.system(size: 16))
                .frame(width: 38, height: 38)
                .background(glassFill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Script photo")
    }

    /// The teleprompter, drawn above the controls. Its position and width are remembered between camera visits.
    private var teleprompterLayer: some View {
        let screen = UIScreen.main.bounds.size
        return ZStack(alignment: .topLeading) {
            if scriptShown && camera.scriptImage != nil {
                teleprompterPanel(screen: screen)
            }
        }
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
        .ignoresSafeArea()
    }

    private func teleprompterPanel(screen: CGSize) -> some View {
        let width = screen.width * CGFloat(scriptWidth)
        let size = CGSize(width: width, height: width * 1.25)
        let base = CGPoint(x: CGFloat(scriptX) * screen.width, y: CGFloat(scriptY) * screen.height)
        let center = clampedCenter(CGPoint(x: base.x + dragOffset.width, y: base.y + dragOffset.height),
                                   size: size, screen: screen)
        return ZStack {
            scriptContent(width: width)
            if camera.scriptReading {
                Text("Reading script…")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(glassFill, in: Capsule())
            }
        }
        .frame(width: size.width, height: size.height)
        .background(Color.black.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.35), lineWidth: 1))
        .overlay(alignment: .topLeading) {
            HStack(spacing: 6) {
                if !camera.recording { redoButton }
                linesButton
            }
            .padding(8)
        }
        .overlay(alignment: .topTrailing) { sizeButtons.padding(8) }
        .overlay(alignment: .bottom) { moveGrip(base: base, size: size, screen: screen).padding(.bottom, 2) }
        .position(center)
    }

    /// The words read from the photo, or the photo itself when nothing could be read.
    @ViewBuilder private func scriptContent(width: CGFloat) -> some View {
        if showingLines, let text = camera.scriptText {
            ScrollView {
                Text(text)
                    .font(.system(size: max(15, width * 0.065), weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.top, 44)
                    .padding(.bottom, 30)
            }
        } else if let image = camera.scriptImage {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
        }
    }

    private var redoButton: some View {
        Button { scriptDialogOpen = true } label: {
            Label("Redo", systemImage: "arrow.counterclockwise")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(glassFill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Switches the teleprompter between the photo and the words read from it. Greyed out until words are found.
    private var linesButton: some View {
        let hasLines = camera.scriptText != nil
        return Button { showingLines.toggle() } label: {
            Text(showingLines ? "Image" : "Lines")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(glassFill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!hasLines)
        .opacity(hasLines ? 1 : 0.4)
    }

    /// − and + at the top right: make the teleprompter smaller or bigger (works while recording too).
    private var sizeButtons: some View {
        HStack(spacing: 0) {
            Button {
                scriptWidth = max(0.6, ((scriptWidth - 0.1) * 10).rounded() / 10)
            } label: {
                Image(systemName: "minus").frame(width: 32, height: 28).contentShape(Rectangle())
            }
            Button {
                scriptWidth = min(1.0, ((scriptWidth + 0.1) * 10).rounded() / 10)
            } label: {
                Image(systemName: "plus").frame(width: 32, height: 28).contentShape(Rectangle())
            }
        }
        .font(.system(size: 13, weight: .bold))
        .foregroundColor(.white)
        .buttonStyle(.plain)
        .background(glassFill, in: Capsule())
    }

    /// A grip at the bottom: drag it to move the teleprompter. Dragging the text itself scrolls it instead.
    private func moveGrip(base: CGPoint, size: CGSize, screen: CGSize) -> some View {
        Capsule()
            .fill(Color.white.opacity(0.85))
            .frame(width: 44, height: 5)
            .frame(width: 96, height: 28)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { dragOffset = $0.translation }
                    .onEnded { value in
                        let moved = clampedCenter(
                            CGPoint(x: base.x + value.translation.width, y: base.y + value.translation.height),
                            size: size, screen: screen)
                        scriptX = Double(moved.x / screen.width)
                        scriptY = Double(moved.y / screen.height)
                        dragOffset = .zero
                    }
            )
    }

    /// Keeps the whole teleprompter on screen.
    private func clampedCenter(_ p: CGPoint, size: CGSize, screen: CGSize) -> CGPoint {
        CGPoint(x: min(max(p.x, size.width / 2), screen.width - size.width / 2),
                y: min(max(p.y, size.height / 2), screen.height - size.height / 2))
    }

    @ViewBuilder private var formatPill: some View {
        if !camera.formatLine.isEmpty {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    // The camera emoji sits at the left of the resolution line. It stays in place while recording, but is hidden.
                    scriptButton
                        .opacity(camera.recording ? 0 : 1)
                        .disabled(camera.recording)
                    // Tap to show or hide the live lens / autofocus readout.
                    Button { camera.showFocusInfo.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle").font(.system(size: 11, weight: .semibold)).foregroundColor(.green)
                            Text(camera.formatLine)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(glassFill, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                }
                if camera.showFocusInfo && !camera.focusInfo.isEmpty {
                    Text(camera.focusInfo)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundColor(cutaiYellow)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(glassFill, in: RoundedRectangle(cornerRadius: 12))
                    Button { camera.toggleSmoothFocus() } label: {
                        Text("Smooth focus: \(camera.smoothFocus ? "ON" : "OFF")")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(glassFill, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// The takes still on their way to CutAI. The home screen is covered while you record, so the progress
    /// shows here too. Nothing is shown when nothing is sending.
    @ViewBuilder private var sendingLine: some View {
        if uploader.phase == .uploading || uploader.phase == .failed {
            VStack(spacing: 4) {
                Text(uploader.message)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                if uploader.phase == .uploading {
                    ProgressView(value: uploader.fraction)
                        .tint(.white)
                        .frame(width: 180)
                }
                if uploader.waiting > 0 {
                    Text("\(uploader.waiting) more waiting to be sent")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(glassFill, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    @ViewBuilder private var statusLine: some View {
        if !camera.recording && !camera.status.isEmpty {
            Text(camera.status)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(glassFill, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    /// Shown only while the camera has switched to the ultra-wide lens by itself for a close subject (like the
    /// yellow flower in Apple's Camera app). Nothing to press: it switches on and off automatically.
    @ViewBuilder private var macroBadge: some View {
        if camera.macroActive && !camera.isFront {
            HStack(spacing: 5) {
                Image(systemName: "camera.macro").font(.system(size: 11, weight: .bold))
                Text("Macro").font(.system(size: 12, weight: .bold))
            }
            .foregroundColor(cutaiYellow)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(glassFill, in: Capsule())
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    /// Native-style flip button: front / back camera.
    @ViewBuilder private var flipButton: some View {
        if !camera.recording && !dialOpen {
            Button {
                flipTurns += 1
                camera.flipCamera()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(.white)
                    .rotationEffect(.degrees(Double(flipTurns) * 180))
                    .animation(.easeInOut(duration: 0.4), value: flipTurns)
                    .frame(width: 48, height: 48)
                    .background(glassFill, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(camera.flipping || camera.busy)
            .padding(.trailing, 24)
            .transition(.opacity)
        }
    }

    /// Lens buttons normally; the dial slides in over them while zooming.
    private var zoomArea: some View {
        ZStack(alignment: .bottom) {
            LensStrip(camera: camera, openDial: openDial)
                .opacity(dialOpen ? 0 : 1)
                .allowsHitTesting(!dialOpen)
            if dialOpen {
                ZoomDial(camera: camera, onInteract: scheduleDialHide)
                    .transition(.opacity)
            }
        }
        // Full width first: the flip button is pinned to the screen edge, not to the (narrower) lens strip
        // (when the 0.5 lens is missing the strip got narrow and the flip button sat on top of the "2").
        .frame(maxWidth: .infinity)
        .frame(height: 114, alignment: .bottom)
        .overlay(alignment: .bottomTrailing) { flipButton }
    }

    private var bottomBar: some View {
        HStack {
            takesButton.frame(width: 72)
            Spacer()
            recordButton
            Spacer()
            reviewButton.frame(width: 72)
        }
    }

    private var recordButton: some View {
        Button { camera.toggle() } label: {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 4).frame(width: 74, height: 74)
                RoundedRectangle(cornerRadius: camera.recording ? 7 : 31)
                    .fill(Color(red: 1.0, green: 0.23, blue: 0.19))
                    .frame(width: camera.recording ? 30 : 62, height: camera.recording ? 30 : 62)
            }
            // The whole circle is the target. Before, only the red shape counted (30 pt while recording), so
            // an ordinary tap missed and you had to press hard on the small square.
            .frame(width: 80, height: 80)
            .contentShape(Circle())
            .animation(.spring(response: 0.3, dampingFraction: 0.78), value: camera.recording)
        }
        .buttonStyle(RecordPressStyle())
        .disabled(camera.busy)
    }

    private var takesButton: some View {
        let count = camera.takes.count
        return Button { reviewing = true } label: {
            VStack(spacing: 4) {
                ZStack {
                    if let image = camera.thumbnail {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Color.black.opacity(0.4)
                        Image(systemName: "film").foregroundColor(Color.white.opacity(0.7))
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white, lineWidth: 1.5))
                Text("\(count) take\(count == 1 ? "" : "s")")
                    .font(.system(size: 10, weight: .semibold)).foregroundColor(.white)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(camera.recording || count == 0 || camera.busy)
    }

    private var reviewButton: some View {
        let off = camera.recording || camera.takes.isEmpty || camera.busy
        return Button { reviewing = true } label: {
            VStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(.black)
                    .frame(width: 48, height: 48)
                    .background(Color.white.opacity(off ? 0.5 : 1), in: Circle())
                Text("Review").font(.system(size: 10, weight: .semibold)).foregroundColor(.white)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(off)
    }

    // MARK: Actions

    private func openScriptPicker(useCamera: Bool) {
        // The system picker uses its own camera or photo library, so the preview session steps aside first.
        camera.setPreviewActive(false)
        // Let the confirmation dialog close before the next screen opens.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            if useCamera { scriptCameraOpen = true } else { scriptLibraryOpen = true }
        }
    }

    /// First tap (no script yet) asks for a photo. Later taps close the teleprompter and open it again.
    private func scriptTapped() {
        if camera.scriptImage == nil {
            scriptDialogOpen = true
        } else {
            scriptShown.toggle()
        }
    }

    private func endScriptPicking() {
        camera.setPreviewActive(true)
    }

    private func handlePinch(_ state: UIGestureRecognizer.State, _ scale: CGFloat) {
        camera.pinch(state, scale)
        if state == .began || state == .changed || state == .ended {
            if !dialOpen { withAnimation(.easeOut(duration: 0.15)) { dialOpen = true } }
            scheduleDialHide()
        }
    }

    private func openDial() {
        if !dialOpen { withAnimation(.easeOut(duration: 0.15)) { dialOpen = true } }
        scheduleDialHide()
    }

    private func scheduleDialHide() {
        dialHide?.cancel()
        let item = DispatchWorkItem { withAnimation(.easeOut(duration: 0.2)) { dialOpen = false } }
        dialHide = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    }
}

/// Native-camera feel: the shutter shrinks a little while the finger is down and springs back on release.
private struct RecordPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// The system camera or photo library, used to pick the script photo.
struct ImagePicker: UIViewControllerRepresentable {
    let source: UIImagePickerController.SourceType
    let onPick: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = source
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onPick: (UIImage?) -> Void
        init(onPick: @escaping (UIImage?) -> Void) { self.onPick = onPick }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onPick(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onPick(nil)
        }
    }
}
