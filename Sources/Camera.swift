import SwiftUI
import UIKit
import AVFoundation
import Combine

final class Camera: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let audio = AVAudioSession.sharedInstance()
    private let queue = DispatchQueue(label: "cutai.camera")

    // Owned by `queue`.
    private var device: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var wideFactor: CGFloat = 1.0      // videoZoomFactor that equals the "1x" main lens
    private var zoomTarget: CGFloat = 1.0      // zoom in "1x" units
    private var codecName = "HEVC"
    private var requestedFocusPoint = CGPoint(x: 0.5, y: 0.5)
    private var lastPrimaryConstituentID: String?
    private var focusGeneration = 0            // cancels stale "wait for focus" loops
    private var zoomGeneration = 0             // cancels stale "zoom settled" refocus checks
    private var lastScanAt = Date.distantPast  // rate limit for automatic refocus scans
    private var isRecordingFlag = false        // recording state readable from `queue`

    // Owned by the main thread.
    private var recordingStartedAt: Date?
    private var elapsedTimer: Timer?
    private var pollTimer: Timer?
    private var subjectObserver: NSObjectProtocol?
    private var pinchStart: CGFloat = 1.0
    private var dragStartZoom: CGFloat?
    private var thumbnailSource: URL?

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
    @Published var zoom: CGFloat = 1.0           // in "1x" units (0.5 = ultra-wide)
    @Published var minZoom: CGFloat = 1.0
    @Published var maxZoom: CGFloat = 5.0
    @Published var stops: [CGFloat] = [1.0]
    @Published var macroActive = false
    @Published var formatLine = ""
    @Published var focusInfo = ""                 // live lens / autofocus diagnostics
    @Published var showFocusInfo = false          // tap the format pill to show it
    @Published var thumbnail: UIImage?
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var takeDurations: [URL: TimeInterval] = [:]
    @Published var takeSizes: [URL: Int64] = [:]
    @Published var takeInfo: [URL: String] = [:]
    @Published var currentTakeNumber = 1

    /// Points of finger travel on the zoom dial for one doubling of zoom.
    static let dialPointsPerOctave: CGFloat = 109

    private let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    // MARK: - Start / stop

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

            // Prefer the multi-lens "virtual" camera so iOS can switch to the ultra-wide lens
            // for close-up (macro) focus and for 0.5x, exactly like Apple's Camera app.
            guard let first = captureDevices().first else { throw Failure("No back camera is available.") }
            let newVideoInput = try AVCaptureDeviceInput(device: first)
            var newAudioInput: AVCaptureDeviceInput?
            if let audioDevice = AVCaptureDevice.default(for: .audio) {
                newAudioInput = try AVCaptureDeviceInput(device: audioDevice)
            }

            session.beginConfiguration()
            session.automaticallyConfiguresApplicationAudioSession = false
            if session.canAddInput(newVideoInput) {
                session.addInput(newVideoInput)
                videoInput = newVideoInput
                device = first
            }
            if let newAudioInput, session.canAddInput(newAudioInput) { session.addInput(newAudioInput) }
            if session.canAddOutput(output) { session.addOutput(output) }
            session.commitConfiguration()
            if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }

            applyCaptureSettings()
            session.startRunning()
            installObservers()
        } catch {
            say(error.localizedDescription)
        }
        refresh()
    }

    private func installObservers() {
        DispatchQueue.main.async {
            if self.subjectObserver == nil {
                // Fires when the scene changes a lot (for example when you move close to skin).
                self.subjectObserver = NotificationCenter.default.addObserver(
                    forName: Notification.Name("AVCaptureDeviceSubjectAreaDidChangeNotification"),
                    object: nil, queue: nil
                ) { [weak self] _ in self?.resetFocus() }
            }
            self.pollTimer?.invalidate()
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.poll()
            }
        }
    }

    func stop() {
        elapsedTimer?.invalidate()
        pollTimer?.invalidate()
        pollTimer = nil
        if let subjectObserver { NotificationCenter.default.removeObserver(subjectObserver) }
        subjectObserver = nil
        queue.async {
            if let dev = self.device, dev.hasTorch, (try? dev.lockForConfiguration()) != nil {
                if dev.isTorchModeSupported(.off) { dev.torchMode = .off }
                dev.unlockForConfiguration()
            }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    // MARK: - Device and format selection

    /// Back cameras, best first: triple, dual-wide, dual, single wide.
    private func captureDevices() -> [AVCaptureDevice] {
        let order: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera
        ]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: order, mediaType: .video, position: .back).devices
        return found.sorted {
            (order.firstIndex(of: $0.deviceType) ?? 99) < (order.firstIndex(of: $1.deviceType) ?? 99)
        }
    }

    private func dims(_ format: AVCaptureDevice.Format) -> (Int, Int) {
        let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return (Int(d.width), Int(d.height))
    }

    private func supports(_ format: AVCaptureDevice.Format, _ rate: Int) -> Bool {
        format.videoSupportedFrameRateRanges.contains {
            Double(rate) >= $0.minFrameRate - 0.01 && Double(rate) <= $0.maxFrameRate + 0.01
        }
    }

    /// Ranks formats that already have the exact resolution and frame rate.
    private func score(_ format: AVCaptureDevice.Format) -> Double {
        var s = 0.0
        let pixel = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        let videoRange = OSType(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let fullRange = OSType(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        if pixel == videoRange || pixel == fullRange { s += 100 }   // 8-bit SDR, safest for the CutAI server
        // Autofocus hardware matters most for close-ups: phase detection is fast and works at macro
        // distance, contrast-only autofocus hunts and often stays soft, "none" can never focus.
        switch format.autoFocusSystem {
        case .phaseDetection: s += 1000
        case .contrastDetection: s += 400
        default: break
        }
        if format.isVideoStabilizationModeSupported(.standard) { s += 20 }
        s += Double(format.videoMaxZoomFactor) / 1000                                 // more zoom headroom = bigger sensor readout
        return s
    }

    private func bestFormat(on d: AVCaptureDevice, width: Int, height: Int, rate: Int) -> AVCaptureDevice.Format? {
        let pool = d.formats.filter { f in
            let s = dims(f)
            return s.0 == width && s.1 == height && supports(f, rate)
        }
        return pool.max { score($0) < score($1) }
    }

    private func swapVideoInput(to newDevice: AVCaptureDevice) throws {
        let newInput = try AVCaptureDeviceInput(device: newDevice)
        session.beginConfiguration()
        let old = videoInput
        if let old { session.removeInput(old) }
        if session.canAddInput(newInput) {
            session.addInput(newInput)
            videoInput = newInput
            device = newDevice
            session.commitConfiguration()
        } else {
            if let old, session.canAddInput(old) { session.addInput(old) }
            session.commitConfiguration()
            throw Failure("Could not switch camera lens.")
        }
    }

    // MARK: - Capture settings (runs on `queue`)

    private func applyCaptureSettings() {
        let width = quality == "4K" ? 3840 : 1920
        let height = quality == "4K" ? 2160 : 1080
        let wanted = fps
        let candidates = captureDevices()
        guard !candidates.isEmpty else { return }

        // Frame rates available at this resolution on any lens setup.
        var rateSet = Set<Int>()
        for d in candidates {
            for f in d.formats {
                let s = dims(f)
                if s.0 == width && s.1 == height {
                    for r in [30, 60, 120] where supports(f, r) { rateSet.insert(r) }
                }
            }
        }
        if rateSet.isEmpty {
            for f in candidates[0].formats {
                for r in [30, 60, 120] where supports(f, r) { rateSet.insert(r) }
            }
        }
        let rates = rateSet.sorted()
        let actualFPS = rates.contains(wanted) ? wanted : (rates.min(by: { abs($0 - wanted) < abs($1 - wanted) }) ?? 30)

        // Pick the first lens setup that has the exact resolution + fps; best-ranked format wins.
        var picked: (AVCaptureDevice, AVCaptureDevice.Format)?
        for d in candidates {
            if let f = bestFormat(on: d, width: width, height: height, rate: actualFPS) {
                picked = (d, f)
                break
            }
        }
        var exact = true
        if picked == nil {
            exact = false
            let targetArea = width * height
            for d in candidates {
                let pool = d.formats.filter { supports($0, actualFPS) }
                let best = pool.min { a, b in
                    let sa = dims(a), sb = dims(b)
                    return abs(sa.0 * sa.1 - targetArea) < abs(sb.0 * sb.1 - targetArea)
                }
                if let best { picked = (d, best); break }
            }
        }
        guard let (chosenDevice, chosenFormat) = picked else { return }

        if device !== chosenDevice {
            do { try swapVideoInput(to: chosenDevice) } catch {
                say(error.localizedDescription)
                return
            }
        }
        guard let dev = device else { return }

        var newStops: [CGFloat] = [1.0]
        var minUI: CGFloat = 1.0
        var maxUI: CGFloat = 5.0
        var uiZoom: CGFloat = 1.0

        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }

            dev.activeFormat = chosenFormat
            let duration = CMTime(value: 1, timescale: CMTimeScale(actualFPS))
            dev.activeVideoMinFrameDuration = duration
            dev.activeVideoMaxFrameDuration = duration

            // Record plain SDR so colors match what the CutAI server expects.
            if dev.activeFormat.isVideoHDRSupported {
                dev.automaticallyAdjustsVideoHDREnabled = false
                dev.isVideoHDREnabled = false
            }

            configureFocus(dev)
            configureClarity(dev, fps: actualFPS)

            // Let iOS pick the lens by zoom, light and focus distance (this is what enables macro).
            if dev.isVirtualDevice {
                dev.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
            }

            // Zoom geometry. On multi-lens cameras videoZoomFactor 1.0 is the ultra-wide lens,
            // so "1x" (main lens) sits at the first switch-over factor.
            let constituents = dev.isVirtualDevice ? dev.constituentDevices : []
            let hasUltra = constituents.contains { $0.deviceType == .builtInUltraWideCamera }
            let hasTele = constituents.contains { $0.deviceType == .builtInTelephotoCamera }
            let switchOvers = dev.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
            wideFactor = hasUltra ? (switchOvers.first ?? 2.0) : 1.0

            let low = dev.minAvailableVideoZoomFactor
            let high = min(dev.activeFormat.videoMaxZoomFactor, dev.maxAvailableVideoZoomFactor)
            minUI = hasUltra ? low / wideFactor : 1.0
            maxUI = max(minUI, min(high / wideFactor, 20.0))

            var teleUI: CGFloat?
            if hasTele {
                let index = hasUltra ? 1 : 0
                if switchOvers.count > index { teleUI = switchOvers[index] / wideFactor }
            }
            var s: [CGFloat] = []
            if hasUltra && minUI <= 0.51 { s.append(0.5) }
            s.append(1.0)
            if maxUI >= 2.0 { s.append(2.0) }
            if let t = teleUI, t > 2.2, t <= maxUI {
                s.append((t * 2).rounded() / 2)
            } else if maxUI >= 5.0 {
                s.append(5.0)
            }
            newStops = s

            let factor = min(max(zoomTarget * wideFactor, low), high)
            if dev.isRampingVideoZoom { dev.cancelVideoZoomRamp() }
            dev.videoZoomFactor = factor
            zoomTarget = factor / wideFactor
            uiZoom = zoomTarget
        } catch {
            say("Camera setting unavailable: \(error.localizedDescription)")
        }

        applyTorch()
        applyOutputSettings()

        // Start every new format/lens setup with a clean full-scan autofocus.
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.isRecordingFlag else { return }
            self.scanFocus(at: self.requestedFocusPoint)
        }

        let size = dims(dev.activeFormat)
        let line ="\(size.0) × \(size.1)  ·  \(actualFPS) fps  ·  \(codecName)"
        let finalStops = newStops
        let lowUI = minUI
        let highUI = maxUI
        let shownZoom = uiZoom
        DispatchQueue.main.async {
            self.supportedFPS = rates.isEmpty ? [30] : rates
            if self.fps != actualFPS { self.fps = actualFPS }
            self.minZoom = lowUI
            self.maxZoom = highUI
            self.stops = finalStops
            self.zoom = shownZoom
            self.formatLine = line
            if !exact {
                self.status = "This iPhone can't capture \(self.quality) at \(actualFPS) fps. Using \(size.0) × \(size.1)."
            } else if self.status.hasPrefix("This iPhone can't") {
                self.status = ""
            }
        }
    }

    /// HEVC with a high bitrate so the file keeps the detail the sensor captured.
    private func applyOutputSettings() {
        guard !output.isRecording, let connection = output.connection(with: .video) else { return }
        // Standard stabilization steadies a hand-held phone with only a tiny crop.
        if connection.isVideoStabilizationSupported {
            let supported = device?.activeFormat.isVideoStabilizationModeSupported(.standard) ?? false
            connection.preferredVideoStabilizationMode = supported ? .standard : .off
        }
        let is4K = quality == "4K"
        let megabits: Int
        if fps >= 120 { megabits = is4K ? 120 : 50 }
        else if fps >= 60 { megabits = is4K ? 80 : 32 }
        else { megabits = is4K ? 50 : 20 }
        if output.availableVideoCodecTypes.contains(.hevc) {
            output.setOutputSettings([
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: megabits * 1_000_000]
            ], for: connection)
            codecName = "HEVC"
        } else {
            codecName = "H.264"
        }
    }

    private func applyTorch() {
        guard let dev = device, dev.hasTorch else { return }
        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }
            if flash { try dev.setTorchModeOn(level: 1.0) }
            else if dev.isTorchModeSupported(.off) { dev.torchMode = .off }
        } catch {
            say("Torch unavailable: \(error.localizedDescription)")
        }
    }

    // MARK: - Focus

    /// Continuous autofocus across the whole frame, including very close range.
    /// Call with the device locked for configuration.
    private func configureFocus(_ dev: AVCaptureDevice) {
        // Never constrain the lens to far focus: that breaks close-up and macro work.
        if dev.isAutoFocusRangeRestrictionSupported { dev.autoFocusRangeRestriction = .none }
        // Smooth autofocus deliberately slows the lens down. Nice for film-style focus pulls, bad when
        // you move close to something and want it sharp right away, so it stays off.
        if dev.isSmoothAutoFocusSupported { dev.isSmoothAutoFocusEnabled = false }
        if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = requestedFocusPoint }
        if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
        if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = requestedFocusPoint }
        if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        // The observer installed in installObservers only fires when subject-area monitoring is on.
        dev.isSubjectAreaChangeMonitoringEnabled = true
    }

    /// Keeps moving subjects and a moving camera crisp. Call with the device locked for configuration.
    private func configureClarity(_ dev: AVCaptureDevice, fps: Int) {
        // Low-light boost silently lowers the frame rate, which smears motion.
        if dev.isLowLightBoostSupported { dev.automaticallyEnablesLowLightBoostWhenAvailable = false }
        // Limit the shutter to 1/(2 x fps) (never slower than 1/60 s). Short exposures freeze motion;
        // iOS raises the ISO instead of using a long, smeary exposure.
        let format = dev.activeFormat
        var shutter = CMTime(value: 1, timescale: CMTimeScale(max(fps * 2, 60)))
        if CMTimeCompare(shutter, format.minExposureDuration) < 0 { shutter = format.minExposureDuration }
        if CMTimeCompare(shutter, format.maxExposureDuration) > 0 { shutter = format.maxExposureDuration }
        dev.activeMaxExposureDuration = shutter
    }

    /// One full-scan autofocus at `point`, then back to continuous autofocus. Runs on `queue`.
    private func scanFocus(at point: CGPoint) {
        guard let dev = device else { return }
        let p = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
        requestedFocusPoint = p
        focusGeneration += 1
        let generation = focusGeneration
        lastScanAt = Date()
        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }
            if dev.isAutoFocusRangeRestrictionSupported { dev.autoFocusRangeRestriction = .none }
            if dev.isSmoothAutoFocusSupported { dev.isSmoothAutoFocusEnabled = false }
            if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = p }
            if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = p }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            if dev.isFocusModeSupported(.autoFocus) { dev.focusMode = .autoFocus }
            else if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            dev.isSubjectAreaChangeMonitoringEnabled = true
        } catch {
            say("Could not focus camera: \(error.localizedDescription)")
            return
        }
        awaitFocus(generation: generation, device: dev, sawAdjusting: false, step: 0)
    }

    /// Waits (on `queue`) for the one-shot scan to finish, then returns to continuous autofocus.
    private func awaitFocus(generation: Int, device dev: AVCaptureDevice, sawAdjusting: Bool, step: Int) {
        queue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, generation == self.focusGeneration, dev === self.device else { return }
            let adjusting = dev.isAdjustingFocus
            let seen = sawAdjusting || adjusting
            // Done once the lens has moved and settled; give up after about 1.6 seconds.
            if (seen && !adjusting && step >= 3) || step >= 20 {
                self.returnToContinuousFocus(dev)
            } else {
                self.awaitFocus(generation: generation, device: dev, sawAdjusting: seen, step: step + 1)
            }
        }
    }

    private func returnToContinuousFocus(_ dev: AVCaptureDevice) {
        guard (try? dev.lockForConfiguration()) != nil else { return }
        defer { dev.unlockForConfiguration() }
        if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = requestedFocusPoint }
        if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
    }

    /// Tap to focus: a fresh full-scan autofocus at the tapped point, then continuous autofocus
    /// keeps following it (it never stays locked).
    func focus(at point: CGPoint) {
        queue.async { self.scanFocus(at: point) }
    }

    /// Scene changed a lot after a tap-to-focus: go back to autofocus on the middle of the frame.
    /// (While nothing was tapped, continuous autofocus already follows the scene, so we leave it alone.)
    private func resetFocus() {
        queue.async {
            guard let dev = self.device else { return }
            let center = CGPoint(x: 0.5, y: 0.5)
            let moved = abs(self.requestedFocusPoint.x - 0.5) > 0.01 || abs(self.requestedFocusPoint.y - 0.5) > 0.01
            guard moved else { return }
            if self.isRecordingFlag {
                self.requestedFocusPoint = center
                if (try? dev.lockForConfiguration()) != nil {
                    self.configureFocus(dev)
                    dev.unlockForConfiguration()
                }
            } else {
                self.scanFocus(at: center)
            }
        }
    }

    /// Short live readout of the lens in use and its autofocus state (tap the format pill to show it).
    private func focusDescription(_ dev: AVCaptureDevice) -> String {
        let active = dev.isVirtualDevice ? (dev.activePrimaryConstituent ?? dev) : dev
        var lens = "Camera"
        if active.deviceType == .builtInUltraWideCamera { lens = "Ultra Wide" }
        else if active.deviceType == .builtInWideAngleCamera { lens = "Main" }
        else if active.deviceType == .builtInTelephotoCamera { lens = "Telephoto" }
        var af = "no AF"
        if dev.activeFormat.autoFocusSystem == .phaseDetection { af = "phase AF" }
        else if dev.activeFormat.autoFocusSystem == .contrastDetection { af = "contrast AF" }
        let minFocus = active.minimumFocusDistance
        let near = minFocus > 0 ? "closest \(minFocus) mm" : "closest ?"
        let position = String(format: "%.2f", Double(dev.lensPosition))
        return "\(lens) · \(af) · \(near) · lens \(position)" + (dev.isAdjustingFocus ? " · focusing" : "")
    }

    // MARK: - Zoom

    func setZoom(_ value: CGFloat, ramp: Bool = false) {
        let ui = min(max(value, minZoom), maxZoom)
        zoom = ui
        queue.async {
            self.zoomTarget = ui
            guard let dev = self.device else { return }
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                let low = dev.minAvailableVideoZoomFactor
                let high = min(dev.activeFormat.videoMaxZoomFactor, dev.maxAvailableVideoZoomFactor)
                let factor = min(max(ui * self.wideFactor, low), high)
                if dev.isRampingVideoZoom { dev.cancelVideoZoomRamp() }
                if ramp { dev.ramp(toVideoZoomFactor: factor, withRate: 5.0) }
                else { dev.videoZoomFactor = factor }
            } catch { self.say("Zoom unavailable: \(error.localizedDescription)") }
            // Zoom and lens changes can leave a multi-lens camera briefly soft. Once the zoom has
            // stopped moving, run one full autofocus scan (not while recording, it would be visible).
            self.zoomGeneration += 1
            let generation = self.zoomGeneration
            self.queue.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self, generation == self.zoomGeneration, !self.isRecordingFlag else { return }
                self.scanFocus(at: self.requestedFocusPoint)
            }
        }
    }

    func pinch(_ state: UIGestureRecognizer.State, _ scale: CGFloat) {
        switch state {
        case .began: pinchStart = zoom
        case .changed: setZoom(pinchStart * scale)
        default: break
        }
    }

    /// Dragging the dial sideways: finger travel -> zoom, on a log scale like Apple's dial.
    func dialDrag(_ dx: CGFloat) {
        if dragStartZoom == nil { dragStartZoom = zoom }
        let factor = pow(2.0, Double(-dx) / Double(Camera.dialPointsPerOctave))
        setZoom((dragStartZoom ?? zoom) * CGFloat(factor))
    }

    func dialDragEnded() { dragStartZoom = nil }

    /// Index of the lens button that is currently "active".
    var activeStopIndex: Int {
        var index = 0
        for (i, stop) in stops.enumerated() where stop <= zoom + 0.02 { index = i }
        return index
    }

    private func poll() {
        let displayedZoom = zoom
        let wantInfo = showFocusInfo
        queue.async {
            guard let dev = self.device else { return }
            var macro = false
            var lensChanged = false
            if dev.isVirtualDevice, let primary = dev.activePrimaryConstituent {
                macro = primary.deviceType == .builtInUltraWideCamera && displayedZoom >= 0.98
                // A virtual camera can change physical lenses without changing its input.
                // When that happens, run one fresh autofocus scan so the new lens snaps into focus.
                if self.lastPrimaryConstituentID != primary.uniqueID {
                    lensChanged = self.lastPrimaryConstituentID != nil
                    self.lastPrimaryConstituentID = primary.uniqueID
                }
            }
            if lensChanged, !self.isRecordingFlag, Date().timeIntervalSince(self.lastScanAt) > 2.0 {
                self.scanFocus(at: self.requestedFocusPoint)
            }
            let info = wantInfo ? self.focusDescription(dev) : ""
            DispatchQueue.main.async {
                if macro != self.macroActive { self.macroActive = macro }
                if wantInfo, info != self.focusInfo { self.focusInfo = info }
            }
        }
    }

    // MARK: - UI actions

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
        flash.toggle()
        queue.async { self.applyTorch() }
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

    // MARK: - Recording

    func toggle() {
        if recording {
            queue.async { if self.output.isRecording { self.output.stopRecording() } }
            return
        }
        guard takes.count < 20 else { return say("CutAI supports up to 20 takes per submission. Finish and submit this batch first.") }
        guard session.isRunning else { return say("Camera is not ready.") }
        currentTakeNumber = takes.count + 1
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("Take\(currentTakeNumber)_\(stamp).mov")
        recording = true
        status = ""
        recordingStartedAt = Date()
        elapsedSeconds = 0
        queue.async {
            self.isRecordingFlag = true
            self.applyOutputSettings()
            self.output.connection(with: .video)?.videoRotationAngle = 90
            self.output.startRecording(to: url, recordingDelegate: self)
        }
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let start = self.recordingStartedAt else { return }
            self.elapsedSeconds = Date().timeIntervalSince(start)
        }
    }

    func fileOutput(_ o: AVCaptureFileOutput, didFinishRecordingTo url: URL, from c: [AVCaptureConnection], error: Error?) {
        let failure = error?.localizedDescription
        queue.async { self.isRecordingFlag = false }
        DispatchQueue.main.async {
            self.elapsedTimer?.invalidate()
            self.elapsedTimer = nil
            self.recordingStartedAt = nil
            self.recording = false
            self.elapsedSeconds = 0
            if let failure { self.status = failure }
            self.loadTakes()
        }
        // Read the saved file back so you can see the real resolution, fps, codec and bitrate.
        DispatchQueue.global(qos: .utility).async {
            let info = Camera.describe(url)
            DispatchQueue.main.async {
                if let info {
                    self.takeInfo[url] = info
                    if failure == nil { self.status = "Saved  ·  \(info)" }
                }
            }
        }
    }

    // MARK: - Takes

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
            self.refreshDerived(videos)
        }
    }

    /// Thumbnail of the latest take and technical info for each take (computed off the main thread).
    private func refreshDerived(_ videos: [URL]) {
        let missing = videos.filter { takeInfo[$0] == nil }
        let last = videos.last
        let needThumbnail = last != nil && last != thumbnailSource
        if videos.isEmpty { thumbnail = nil; thumbnailSource = nil }
        if needThumbnail { thumbnailSource = last }
        guard !missing.isEmpty || needThumbnail else { return }
        DispatchQueue.global(qos: .utility).async {
            var infos: [URL: String] = [:]
            for file in missing {
                if let text = Camera.describe(file) { infos[file] = text }
            }
            var image: UIImage?
            if needThumbnail, let last { image = Camera.makeThumbnail(last) }
            DispatchQueue.main.async {
                for (key, value) in infos { self.takeInfo[key] = value }
                if let image { self.thumbnail = image }
            }
        }
    }

    static func describe(_ url: URL) -> String? {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let size = track.naturalSize.applying(track.preferredTransform)
        let w = Int(abs(size.width).rounded())
        let h = Int(abs(size.height).rounded())
        let rate = Int(track.nominalFrameRate.rounded())
        var codec = "video"
        if let any = track.formatDescriptions.first {
            let desc = any as! CMFormatDescription
            let sub = CMFormatDescriptionGetMediaSubType(desc)
            let bytes = [UInt8((sub >> 24) & 255), UInt8((sub >> 16) & 255), UInt8((sub >> 8) & 255), UInt8(sub & 255)]
            let code = String(bytes: bytes, encoding: .ascii) ?? ""
            if code == "hvc1" || code == "hev1" { codec = "HEVC" }
            else if code == "avc1" { codec = "H.264" }
            else if !code.isEmpty { codec = code }
        }
        let mbps = Double(track.estimatedDataRate) / 1_000_000
        return "\(max(w, h)) × \(min(w, h))  ·  \(rate) fps  ·  \(codec)  ·  \(Int(mbps.rounded())) Mbps"
    }

    static func makeThumbnail(_ url: URL) -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        guard let image = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return UIImage(cgImage: image)
    }

    var totalDuration: TimeInterval { takeDurations.values.reduce(0, +) }

    func formatted(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let minutes = total / 60
        let remainder = total % 60
        if minutes > 0 { return "\(minutes) min & \(remainder) sec" }
        return "\(remainder) sec"
    }

    func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    func removeTake(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        takes.removeAll { $0 == url }
        takeDurations.removeValue(forKey: url)
        takeSizes.removeValue(forKey: url)
        takeInfo.removeValue(forKey: url)
        if thumbnailSource == url { thumbnailSource = nil }
        loadTakes()
    }

    func say(_ text: String) { DispatchQueue.main.async { self.status = text } }

    // MARK: - Upload (unchanged behavior)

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
