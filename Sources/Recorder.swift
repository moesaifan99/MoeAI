import SwiftUI
import UIKit
import AVFoundation
import AVKit

/// Camera preview with tap-to-focus and two-finger pinch-to-zoom.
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

/// Four yellow corner brackets shown where you tapped to focus.
private struct FocusBox: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 3)
            .stroke(cutaiYellow, lineWidth: 1.5)
            .frame(width: 74, height: 74)
    }
}

// MARK: - Recorder screen

struct Recorder: View {
    let server: URL
    @StateObject private var camera = Camera()
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing = false
    @State private var dialOpen = false
    @State private var dialHide: DispatchWorkItem?
    @State private var focusPoint: CGPoint?
    @State private var focusTick = 0

    var body: some View {
        ZStack {
            Preview(
                session: camera.session,
                onTap: { layerPoint, devicePoint in handleTap(layerPoint, devicePoint) },
                onPinch: { state, scale in handlePinch(state, scale) }
            )
            .ignoresSafeArea()
            .overlay {
                if let focusPoint {
                    FocusBox()
                        .position(x: focusPoint.x, y: focusPoint.y)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }

            VStack(spacing: 10) {
                VStack(spacing: 10) {
                    topBar
                    if !camera.recording { qualityRow }
                    formatPill
                    statusLine
                }
                .padding(.horizontal, 16)

                Spacer()

                macroButton
                zoomArea
                bottomBar.padding(.horizontal, 24)
            }
            .padding(.bottom, 8)
        }
        .background(Color.black)
        .fullScreenCover(isPresented: $reviewing) {
            TakeReview(takes: $camera.takes, durations: camera.takeDurations, sizes: camera.takeSizes,
                       infos: camera.takeInfo,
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
            GlassCircleButton(systemName: camera.flash ? "bolt.fill" : "bolt.slash",
                              tint: camera.flash ? cutaiYellow : Color.white) { camera.toggleFlash() }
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

    @ViewBuilder private var formatPill: some View {
        if !camera.formatLine.isEmpty {
            VStack(spacing: 6) {
                // Tap to show or hide the live lens / autofocus readout.
                Button { camera.showFocusInfo.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle").font(.system(size: 11, weight: .semibold)).foregroundColor(.green)
                        Text(camera.formatLine).font(.system(size: 11, weight: .bold)).foregroundColor(.white)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(glassFill, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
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

    /// Manual macro switch: one tap to the ultra-wide lens (close-ups), one tap back to the main lens.
    @ViewBuilder private var macroButton: some View {
        if camera.minZoom < 0.99 {
            let on = camera.zoom < 0.98
            Button { camera.toggleMacro() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "camera.macro").font(.system(size: 11, weight: .bold))
                    Text(on ? "Macro ON" : "Macro").font(.system(size: 12, weight: .bold))
                }
                .foregroundColor(on ? cutaiYellow : Color.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(glassFill, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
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
        .frame(height: 114, alignment: .bottom)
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
            .animation(.easeInOut(duration: 0.18), value: camera.recording)
        }
        .buttonStyle(.plain)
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

    private func handleTap(_ layerPoint: CGPoint, _ devicePoint: CGPoint) {
        camera.focus(at: devicePoint)
        withAnimation(.easeOut(duration: 0.12)) { focusPoint = layerPoint }
        focusTick += 1
        let tick = focusTick
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
            if focusTick == tick { withAnimation(.easeOut(duration: 0.25)) { focusPoint = nil } }
        }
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
