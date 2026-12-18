import SwiftUI
import UIKit
import AVFoundation
import Combine

final class Camera: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let audio = AVAudioSession.sharedInstance()
    private let queue = DispatchQueue(label: "moeai.camera")

    // Owned by `queue`.
    private var device: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var wideFactor: CGFloat = 1.0      // videoZoomFactor that equals the "1x" main lens
    private var zoomTarget: CGFloat = 1.0      // zoom in "1x" units
    private var codecName = "HEVC"
    private var requestedFocusPoint = CGPoint(x: 0.5, y: 0.5)
    private var isRecordingFlag = false        // recording state readable from `queue`
    private var smoothFocusQ = Camera.savedSmoothFocus   // queue's copy of the Smooth focus switch
    private var zoomApplyScheduled = false     // bursts of zoom changes become one hardware write
    private var zoomWantsRamp = false
    private var lastLens: AVCaptureDevice.DeviceType?   // to notice a lens change after a zoom change
    private var appliedQuality = ""            // last quality / fps pushed to the hardware
    private var appliedFPS = 0
    private let wantedLock = NSLock()          // newest quality / fps asked for (any thread)
    private var wantedQuality = "4K"
    private var wantedFPS = 30
    private var position: AVCaptureDevice.Position = .back   // back or front camera (queue)
    private var formatEpoch = 0                // bumped on every format / lens change (for the second refocus)
    private var focusKickGen = 0               // newest "refocus" request; older ones cancel themselves
    private var adjustingSince: Date?          // when autofocus started hunting (watchdog)
    private var lastKickAt = Date.distantPast
    // 1.8.0: flash + color steadiness (all owned by `queue`).
    private var assistTimer: DispatchSourceTimer?
    private var flashQ = false                       // queue's copy of `flash`
    private var steadyColorQ = Camera.savedSteadyColor
    private var nearSmooth = 0.0                     // 0 = subject far, 1 = subject very close (smoothed)
    private var appliedTorch: Float = -1
    private var ambientGains: AVCaptureDevice.WhiteBalanceGains?   // auto white balance seen just before the flash came on
    private var torchGains: AVCaptureDevice.WhiteBalanceGains?     // white balance that matches the flash's own light
    private var appliedGains: AVCaptureDevice.WhiteBalanceGains?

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
    @Published var formatLine = ""
    @Published var focusInfo = ""                 // live lens / autofocus / exposure diagnostics
    @Published var smoothFocus = Camera.savedSmoothFocus   // slow, calm focus pulls (video style)
    @Published var showFocusInfo = false          // tap the format pill to show it
    @Published var steadyColor = Camera.savedSteadyColor   // keeps colors and brightness steady when the flash is on
    @Published var thumbnail: UIImage?
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var takeDurations: [URL: TimeInterval] = [:]
    @Published var takeSizes: [URL: Int64] = [:]
    @Published var takeInfo: [URL: String] = [:]
    @Published var currentTakeNumber = 1
    @Published var isFront = false               // front (selfie) camera in use
    @Published var flipping = false              // true while switching cameras (preview blurs briefly)
    @Published var macroActive = false           // ultra-wide lens engaged automatically for a close subject
    @Published var canFlash = true               // the active camera has a torch (the front one does not)

    /// Points of finger travel on the zoom dial for one doubling of zoom.
    static let dialPointsPerOctave: CGFloat = 109

    static let smoothFocusKey = "moeaiSmoothFocus2"
    private static var savedSmoothFocus: Bool {
        (UserDefaults.standard.object(forKey: smoothFocusKey) as? Bool) ?? false   // off: snappy, no slow glide
    }

    static let steadyColorKey = "moeaiSteadyColor"
    private static var savedSteadyColor: Bool {
        (UserDefaults.standard.object(forKey: steadyColorKey) as? Bool) ?? true
    }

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
            try activateRecordingAudio()

            // Prefer the multi-lens "virtual" camera so iOS can switch to the ultra-wide lens
            // for close-up (macro) focus and for 0.5x, exactly like Apple's Camera app.
            guard let first = captureDevices().first else { throw Failure("No camera is available.") }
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

            applyWantedSettings()
            session.startRunning()
            installObservers()
            startAssist()
            kickFocus(after: 0.5)
        } catch {
            say(error.localizedDescription)
        }
        refresh()
    }

    /// Mic routing for recording (also used again when coming back from the review screen).
    private func activateRecordingAudio() throws {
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
    }

    /// The camera stops while you review takes (so playback has the whole decoder and the screen to
    /// itself, no flashing) and starts again when you come back to the recorder.
    func setPreviewActive(_ active: Bool) {
        queue.async {
            if active {
                try? self.activateRecordingAudio()
                if !self.session.isRunning { self.session.startRunning() }
                self.applyTorch()
                self.kickFocus(after: 0.4)
            } else {
                guard !self.output.isRecording else { return }
                if let dev = self.device, dev.hasTorch, (try? dev.lockForConfiguration()) != nil {
                    if dev.isTorchModeSupported(.off) { dev.torchMode = .off }
                    dev.unlockForConfiguration()
                }
                if self.session.isRunning { self.session.stopRunning() }
                try? self.audio.setCategory(.playback, mode: .moviePlayback, options: [])
                try? self.audio.setActive(true)
            }
        }
        if active { refresh() }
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
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.poll() }
            RunLoop.main.add(timer, forMode: .common)   // .common: keeps ticking while you touch the screen
            self.pollTimer = timer
        }
    }

    func stop() {
        elapsedTimer?.invalidate()
        pollTimer?.invalidate()
        pollTimer = nil
        if let subjectObserver { NotificationCenter.default.removeObserver(subjectObserver) }
        subjectObserver = nil
        queue.async {
            self.assistTimer?.cancel()
            self.assistTimer = nil
            if let dev = self.device, dev.hasTorch, (try? dev.lockForConfiguration()) != nil {
                if dev.isTorchModeSupported(.off) { dev.torchMode = .off }
                dev.unlockForConfiguration()
            }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    // MARK: - Device and format selection

    /// Cameras of the selected side, best first. Back: triple, dual-wide, dual, single wide. Front: TrueDepth / wide.
    private func captureDevices() -> [AVCaptureDevice] {
        let order: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera,
            .builtInTrueDepthCamera
        ]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: order, mediaType: .video, position: position).devices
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

    /// Applies the newest quality / fps that was asked for. Many quick taps on HD / 4K / 30 / 60 / 120
    /// queue many calls here, but only the first one that sees a change touches the hardware.
    private func applyWantedSettings() {
        wantedLock.lock()
        let q = wantedQuality, f = wantedFPS
        wantedLock.unlock()
        if q == appliedQuality && f == appliedFPS { return }
        if applyCaptureSettings(quality: q, fps: f) {
            appliedQuality = q
            appliedFPS = f
        }
    }

    @discardableResult
    private func applyCaptureSettings(quality qualityName: String, fps wanted: Int) -> Bool {
        let is4K = qualityName == "4K"
        let width = is4K ? 3840 : 1920
        let height = is4K ? 2160 : 1080
        let candidates = captureDevices()
        guard !candidates.isEmpty else { return false }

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
        guard let (chosenDevice, chosenFormat) = picked else { return false }

        if device !== chosenDevice {
            do { try swapVideoInput(to: chosenDevice) } catch {
                say(error.localizedDescription)
                return false
            }
        }
        guard let dev = device else { return false }

        var newStops: [CGFloat] = [1.0]
        var minUI: CGFloat = 1.0
        var maxUI: CGFloat = 5.0
        var uiZoom: CGFloat = 1.0
        var macroCapable = false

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
                // Automatic, like Apple's Camera app: close subjects switch to the ultra-wide lens (macro) and
                // back by themselves, so a sharp picture never needs a button. (1.7.0 to 1.7.4 locked the lens
                // to zoom changes and the main lens cannot focus closer than about 20 cm, which looked blurry.)
                dev.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
            }

            // Zoom geometry. On multi-lens cameras videoZoomFactor 1.0 is the ultra-wide lens,
            // so "1x" (main lens) sits at the first switch-over factor.
            let constituents = dev.isVirtualDevice ? dev.constituentDevices : []
            let hasUltra = constituents.contains { $0.deviceType == .builtInUltraWideCamera }
            let hasTele = constituents.contains { $0.deviceType == .builtInTelephotoCamera }
            let switchOvers = dev.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
            wideFactor = hasUltra ? (switchOvers.first ?? 2.0) : 1.0
            // Macro needs the ultra-wide lens to be reachable in this exact resolution / fps format.
            macroCapable = hasUltra && dev.isVirtualDevice && dev.minAvailableVideoZoomFactor < wideFactor - 0.05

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
        applyOutputSettings(is4K: is4K, fps: actualFPS)
        // 1.7.7: the focus settings above were written in the SAME configuration block that switched the
        // format, and a format switch restarts the sensor, which can drop them (the lens then stayed parked
        // at a near position and everything far away was blurry after changing spec). Write them again now
        // that the new format is committed.
        if (try? dev.lockForConfiguration()) != nil {
            configureFocus(dev)
            dev.unlockForConfiguration()
        }
        // A new format, lens or camera restarts the sensor and the lens can stay parked where it was (the
        // readout stuck at a near lens position with a soft picture). Refocus once the sensor is streaming
        // again, and once more a few seconds later in case the first scan ran while it was still restarting.
        formatEpoch += 1
        let epoch = formatEpoch
        kickFocus(after: 0.6)
        queue.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            guard let self, self.formatEpoch == epoch, !self.isRecordingFlag else { return }
            self.kickFocus()
        }

        let size = dims(dev.activeFormat)
        let front = position == .front
        let hasTorch = dev.hasTorch
        let line = "\(size.0) × \(size.1)  ·  \(actualFPS) fps  ·  \(codecName)  ·  "
            + (front ? "front" : (macroCapable ? "auto macro" : "no macro"))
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
            self.isFront = front
            self.canFlash = hasTorch
            if !exact {
                self.status = "This iPhone can't capture \(qualityName) at \(actualFPS) fps. Using \(size.0) × \(size.1)."
            } else if self.status.hasPrefix("This iPhone can't") {
                self.status = ""
            }
        }
        return true
    }

    /// HEVC with a high bitrate so the file keeps the detail the sensor captured.
    private func applyOutputSettings(is4K: Bool, fps rate: Int) {
        guard !output.isRecording, let connection = output.connection(with: .video) else { return }
        // Digital stabilization warps and delays the picture (wobble on close, moving subjects), so it
        // stays off. The lens's own optical stabilization still works.
        if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
        // The selfie preview is mirrored like a mirror, but the saved take is not (text and logos stay readable).
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        let megabits: Int
        if rate >= 120 { megabits = is4K ? 120 : 50 }
        else if rate >= 60 { megabits = is4K ? 80 : 32 }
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

    /// Torch + exposure + white balance for the flash. Without the flash this puts everything back to automatic.
    /// With the flash on, `assistTick` keeps adjusting the torch level and the colors many times a second.
    private func applyTorch() {
        guard let dev = device, dev.hasTorch else {
            if flashQ {
                flashQ = false
                DispatchQueue.main.async { self.flash = false; self.canFlash = false }
            }
            return
        }
        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }

            if flashQ {
                // Torch availability can temporarily disappear during a lens hand-off or session restart.
                // Never ask AVFoundation to enable a torch the active capture device cannot provide.
                guard dev.isTorchAvailable, dev.isTorchModeSupported(.on) else {
                    flashQ = false
                    if dev.isTorchModeSupported(.off) { dev.torchMode = .off }
                    appliedTorch = -1
                    DispatchQueue.main.async { self.flash = false }
                    return
                }
                if ambientGains == nil, dev.whiteBalanceMode == .continuousAutoWhiteBalance {
                    ambientGains = clampGains(dev.deviceWhiteBalanceGains, dev)
                }
                let level = min(max(torchLevel(), 0.05), AVCaptureDevice.maxAvailableTorchLevel)
                try dev.setTorchModeOn(level: level)
                appliedTorch = level
                let bias = min(max(-0.3, dev.minExposureTargetBias), dev.maxExposureTargetBias)
                dev.setExposureTargetBias(bias, completionHandler: nil)
            } else {
                if dev.isTorchModeSupported(.off) { dev.torchMode = .off }
                appliedTorch = -1
                ambientGains = nil
                appliedGains = nil
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    dev.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                dev.setExposureTargetBias(0, completionHandler: nil)
            }
        } catch {
            flashQ = false
            appliedTorch = -1
            DispatchQueue.main.async { self.flash = false }
            say("Flash could not be enabled: \(error.localizedDescription)")
        }
    }

    // MARK: - Flash assist (1.8.0)

    private func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// 1 = subject very close, 0 = far. The lens position of the autofocus is the distance sensor we have.
    private func nearTarget(_ dev: AVCaptureDevice) -> Double {
        1.0 - smoothstep(0.08, 0.65, Double(dev.lensPosition))
    }

    /// Flash power follows distance: dim up close (no blown-out highlights), full power far away. The light
    /// falls off with the square of the distance, so a fixed full-power flash made the picture swing wildly
    /// whenever you moved the camera.
    private func torchLevel() -> Float {
        let level = Float(0.22 + 0.78 * (1.0 - nearSmooth))
        return min(max(level, 0.05), AVCaptureDevice.maxAvailableTorchLevel)
    }

    private func clampGains(_ g: AVCaptureDevice.WhiteBalanceGains, _ dev: AVCaptureDevice) -> AVCaptureDevice.WhiteBalanceGains {
        var r = g
        let top = dev.maxWhiteBalanceGain
        r.redGain = min(max(r.redGain, 1.0), top)
        r.greenGain = min(max(r.greenGain, 1.0), top)
        r.blueGain = min(max(r.blueGain, 1.0), top)
        return r
    }

    private func blend(_ a: AVCaptureDevice.WhiteBalanceGains, _ b: AVCaptureDevice.WhiteBalanceGains, _ t: Float,
                       _ dev: AVCaptureDevice) -> AVCaptureDevice.WhiteBalanceGains {
        func mix(_ x: Float, _ y: Float) -> Float { x * powf(y / x, t) }   // geometric: even steps in color
        var r = AVCaptureDevice.WhiteBalanceGains()
        r.redGain = mix(a.redGain, b.redGain)
        r.greenGain = mix(a.greenGain, b.greenGain)
        r.blueGain = mix(a.blueGain, b.blueGain)
        return clampGains(r, dev)
    }

    private func gainsDiffer(_ a: AVCaptureDevice.WhiteBalanceGains, _ b: AVCaptureDevice.WhiteBalanceGains) -> Bool {
        abs(a.redGain - b.redGain) > 0.002 || abs(a.greenGain - b.greenGain) > 0.002 || abs(a.blueGain - b.blueGain) > 0.002
    }

    private func startAssist() {
        assistTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.2, repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.assistTick() }
        assistTimer = timer
        timer.resume()
    }

    /// 20 times a second on `queue`: notices a lens hand-over right away, and (flash on) glides the torch
    /// power and the white balance with the distance of the subject instead of letting them jump.
    private func assistTick() {
        guard let dev = device, session.isRunning else { return }

        // Lens hand-over (ultra-wide <-> main). Noticed within 50 ms. While recording a one-shot refocus
        // would pulse in the take, so it only re-aims the continuous autofocus; otherwise one fresh focus.
        let active = dev.isVirtualDevice ? dev.activePrimaryConstituent : dev
        if let lens = active?.deviceType, lens != lastLens {
            let first = lastLens == nil
            lastLens = lens
            if !first {
                if isRecordingFlag {
                    if (try? dev.lockForConfiguration()) != nil {
                        configureFocus(dev)
                        dev.unlockForConfiguration()
                    }
                } else {
                    kickFocus(after: 0.1)
                }
            }
        }

        guard flashQ else { return }
        guard dev.hasTorch, dev.isTorchAvailable, dev.isTorchModeSupported(.on) else {
            flashQ = false
            appliedTorch = -1
            DispatchQueue.main.async { self.flash = false }
            return
        }

        // Dims at once when the subject comes close, brightens slowly when it moves away. A focus search
        // sweeps the lens position, and this keeps that from making the light pulse.
        let target = nearTarget(dev)
        nearSmooth += (target - nearSmooth) * (target > nearSmooth ? 0.25 : 0.05)

        let level = min(max(torchLevel(), 0.05), AVCaptureDevice.maxAvailableTorchLevel)
        let needTorch = abs(level - appliedTorch) > 0.015

        var wanted: AVCaptureDevice.WhiteBalanceGains?
        if steadyColorQ, let ambient = ambientGains, dev.isWhiteBalanceModeSupported(.locked) {
            if torchGains == nil {
                let values = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: 4700, tint: 0)
                torchGains = clampGains(dev.deviceWhiteBalanceGains(for: values), dev)
            }
            if let flashLight = torchGains {
                // Close: the flash is the light, so use the flash's white balance. Far: the room is the
                // light, so use the room's. In between: slide, never jump.
                let mixed = blend(ambient, flashLight, Float(nearSmooth), dev)
                if dev.whiteBalanceMode != .locked || appliedGains.map({ gainsDiffer($0, mixed) }) ?? true {
                    wanted = mixed
                }
            }
        }

        guard needTorch || wanted != nil, (try? dev.lockForConfiguration()) != nil else { return }
        defer { dev.unlockForConfiguration() }
        do {
            if needTorch {
                try dev.setTorchModeOn(level: level)
                appliedTorch = level
            }
            if let wanted {
                dev.setWhiteBalanceModeLocked(with: wanted, completionHandler: nil)
                appliedGains = wanted
            }
        } catch {
            if dev.isTorchModeSupported(.off) { dev.torchMode = .off }
            flashQ = false
            appliedTorch = -1
            DispatchQueue.main.async {
                self.flash = false
                self.status = "Flash stopped: \(error.localizedDescription)"
            }
        }
    }

    /// Steady color on = while the flash is on, brightness and colors glide with distance instead of jumping.
    func toggleSteadyColor() {
        let value = !steadyColor
        steadyColor = value
        UserDefaults.standard.set(value, forKey: Camera.steadyColorKey)
        queue.async {
            self.steadyColorQ = value
            if !value, let dev = self.device, dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance),
               (try? dev.lockForConfiguration()) != nil {
                dev.whiteBalanceMode = .continuousAutoWhiteBalance
                dev.unlockForConfiguration()
                self.appliedGains = nil
                self.ambientGains = nil
            }
            if value { self.applyTorch() }
        }
    }

    // MARK: - Focus

    /// Continuous autofocus across the whole frame, including very close range.
    /// Call with the device locked for configuration.
    private func configureFocus(_ dev: AVCaptureDevice) {
        // Never constrain the lens to far focus: that breaks close-up and macro work.
        if dev.isAutoFocusRangeRestrictionSupported { dev.autoFocusRangeRestriction = .none }
        // Smooth autofocus makes the lens glide to the new distance instead of snapping and overshooting
        // (the visible "pulse" / jerk when something moves toward or away from the camera).
        if dev.isSmoothAutoFocusSupported { dev.isSmoothAutoFocusEnabled = smoothFocusQ }
        if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = requestedFocusPoint }
        if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
        if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = requestedFocusPoint }
        if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        // The observer installed in installObservers only fires when subject-area monitoring is on.
        dev.isSubjectAreaChangeMonitoringEnabled = true
    }

    /// Keeps moving subjects and a moving camera crisp. Call with the device locked for configuration.
    private func configureClarity(_ dev: AVCaptureDevice, fps: Int) {
        // Use a deliberately short exposure to reduce motion blur during fast push-ins/pull-backs.
        // At 30 fps this targets 1/120 s; at higher frame rates it gets proportionally faster.
        // Respect the selected sensor format's exposure limits.
        let format = dev.activeFormat
        var shutter = CMTime(value: 1, timescale: CMTimeScale(max(fps * 3, 120)))
        if CMTimeCompare(shutter, format.minExposureDuration) < 0 { shutter = format.minExposureDuration }
        if CMTimeCompare(shutter, format.maxExposureDuration) > 0 { shutter = format.maxExposureDuration }
        dev.activeMaxExposureDuration = shutter
    }

    /// Tap to focus: moves continuous autofocus (and exposure) to the tapped point. It never switches to a
    /// one-shot scan, so a tap no longer makes the lens sweep and pulse; autofocus just keeps following.
    func focus(at point: CGPoint) {
        queue.async {
            guard let dev = self.device else { return }
            self.requestedFocusPoint = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                self.configureFocus(dev)
            } catch {
                self.say("Could not focus camera: \(error.localizedDescription)")
            }
        }
    }

    /// Scene changed a lot after a tap-to-focus: go back to autofocus on the middle of the frame.
    /// (While nothing was tapped, continuous autofocus already follows the scene, so we leave it alone.)
    private func resetFocus() {
        queue.async {
            guard let dev = self.device else { return }
            let moved = abs(self.requestedFocusPoint.x - 0.5) > 0.01 || abs(self.requestedFocusPoint.y - 0.5) > 0.01
            guard moved else { return }
            self.requestedFocusPoint = CGPoint(x: 0.5, y: 0.5)
            if (try? dev.lockForConfiguration()) != nil {
                self.configureFocus(dev)
                dev.unlockForConfiguration()
            }
        }
    }

    /// Smooth focus on = calm, video-style focus pulls. Off = the lens snaps as fast as it can.
    func toggleSmoothFocus() {
        let value = !smoothFocus
        smoothFocus = value
        UserDefaults.standard.set(value, forKey: Camera.smoothFocusKey)
        queue.async {
            self.smoothFocusQ = value
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            self.configureFocus(dev)
            dev.unlockForConfiguration()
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
        var near = "closest ?"
        if active.responds(to: NSSelectorFromString("minimumFocusDistance")),
           let minFocus = active.value(forKey: "minimumFocusDistance") as? Int, minFocus > 0 {
            near = "closest \(minFocus) mm"
        }
        let position = String(format: "%.2f", Double(dev.lensPosition))
        let seconds = CMTimeGetSeconds(dev.exposureDuration)
        let shutter = seconds > 0 ? "1/\(Int((1 / seconds).rounded()))" : "?"
        return "\(lens) · \(af) · \(near) · lens \(position) · ISO \(Int(dev.iso)) · \(shutter) s"
            + (dev.isAdjustingFocus ? " · focusing" : "")
    }

    // MARK: - Zoom

    func setZoom(_ value: CGFloat, ramp: Bool = false) {
        let ui = min(max(value, minZoom), maxZoom)
        zoom = ui
        queue.async {
            self.zoomTarget = ui
            self.zoomWantsRamp = ramp
            // A pinch or dial drag sends many updates per frame. Take the newest one only, once.
            guard !self.zoomApplyScheduled else { return }
            self.zoomApplyScheduled = true
            self.queue.async {
                self.zoomApplyScheduled = false
                self.applyZoom()
            }
        }
    }

    private func applyZoom() {
        guard let dev = device else { return }
        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }
            let low = dev.minAvailableVideoZoomFactor
            let high = min(dev.activeFormat.videoMaxZoomFactor, dev.maxAvailableVideoZoomFactor)
            let factor = min(max(zoomTarget * wideFactor, low), high)
            if dev.isRampingVideoZoom { dev.cancelVideoZoomRamp() }
            if zoomWantsRamp { dev.ramp(toVideoZoomFactor: factor, withRate: 5.0) }
            else { dev.videoZoomFactor = factor }
        } catch { say("Zoom unavailable: \(error.localizedDescription)") }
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
        let wantInfo = showFocusInfo
        queue.async {
            guard let dev = self.device else { return }
            let active = dev.isVirtualDevice ? dev.activePrimaryConstituent : dev
            let lens = active?.deviceType
            // (Lens hand-overs are handled in assistTick, 20 times a second.)
            // Watchdog: autofocus that keeps hunting for more than 1.5 s gets one fresh start.
            if dev.isAdjustingFocus && !self.isRecordingFlag {
                if self.adjustingSince == nil { self.adjustingSince = Date() }
                if let since = self.adjustingSince, Date().timeIntervalSince(since) > 1.5,
                   Date().timeIntervalSince(self.lastKickAt) > 3 {
                    self.adjustingSince = nil
                    self.kickFocus()
                }
            } else {
                self.adjustingSince = nil
            }
            let macro = dev.isVirtualDevice && lens == .builtInUltraWideCamera && self.zoomTarget > 0.98
            let info = wantInfo ? self.focusDescription(dev) : ""
            DispatchQueue.main.async {
                if macro != self.macroActive { self.macroActive = macro }
                if wantInfo, info != self.focusInfo { self.focusInfo = info }
            }
        }
    }

    /// One decisive autofocus, then straight back to continuous autofocus. Runs on `queue` (any thread may
    /// call it). Newer calls cancel older ones. Never runs while recording (a refocus would pulse in the take).
    private func kickFocus(after delay: TimeInterval = 0) {
        queue.async {
            self.focusKickGen += 1
            let gen = self.focusKickGen
            self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, gen == self.focusKickGen, !self.isRecordingFlag, let dev = self.device else { return }
                self.lastKickAt = Date()
                if (try? dev.lockForConfiguration()) != nil {
                    if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = self.requestedFocusPoint }
                    if dev.isFocusModeSupported(.autoFocus) { dev.focusMode = .autoFocus }
                    if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = self.requestedFocusPoint }
                    dev.unlockForConfiguration()
                }
                self.finishKick(gen: gen, tries: 0)
            }
        }
    }

    /// Waits until the one-shot focus has settled (at most about 2.5 s), then returns to continuous autofocus.
    /// Right after a format change the scan can start a moment late: when it has not been seen to start yet,
    /// wait up to about 1 s for it instead of switching back to continuous autofocus (which cancelled it).
    private func finishKick(gen: Int, tries: Int, sawScan: Bool = false) {
        queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, gen == self.focusKickGen, let dev = self.device else { return }
            let adjusting = dev.isAdjustingFocus
            let seen = sawScan || adjusting
            if !self.isRecordingFlag {
                if adjusting && tries < 17 {
                    self.finishKick(gen: gen, tries: tries + 1, sawScan: true)
                    return
                }
                if !seen && tries < 7 {
                    self.finishKick(gen: gen, tries: tries + 1, sawScan: false)
                    return
                }
            }
            if (try? dev.lockForConfiguration()) != nil {
                self.configureFocus(dev)
                dev.unlockForConfiguration()
            }
        }
    }

    // MARK: - UI actions

    func setQuality(_ value: String) {
        guard !recording, value != quality else { return }
        quality = value
        if status.hasPrefix("Saved") { status = "" }   // that line described the LAST TAKE, not the new setting
        requestSettings()
    }

    func setFPS(_ value: Int) {
        guard !recording, value != fps else { return }
        fps = value
        if status.hasPrefix("Saved") { status = "" }   // that line described the LAST TAKE, not the new setting
        requestSettings()
    }

    private func requestSettings() {
        let q = quality, f = fps
        wantedLock.lock()
        wantedQuality = q
        wantedFPS = f
        wantedLock.unlock()
        queue.async { self.applyWantedSettings() }
    }

    func toggleFlash() {
        guard canFlash else { return }
        queue.async {
            guard let dev = self.device, dev.position == .back, dev.hasTorch else {
                self.flashQ = false
                DispatchQueue.main.async { self.flash = false }
                return
            }
            let turningOn = !self.flashQ
            if turningOn {
                guard dev.isTorchAvailable, dev.isTorchModeSupported(.on) else {
                    DispatchQueue.main.async {
                        self.flash = false
                        self.status = "Flash is temporarily unavailable. Try again in a moment."
                    }
                    return
                }
                self.nearSmooth = self.nearTarget(dev)
            }
            self.flashQ = turningOn
            self.applyTorch()
            let enabled = self.flashQ
            DispatchQueue.main.async {
                self.flash = enabled
                if enabled { self.status = "" }
            }
        }
    }

    /// Front / back camera, like the flip button in Apple's Camera app. Keeps the chosen resolution and fps
    /// when the other camera supports them (otherwise the nearest one, shown in the status line).
    func flipCamera() {
        guard !recording, !flipping, session.isRunning else { return }
        flipping = true
        let toFront = !isFront
        queue.async {
            let previous = self.position
            self.position = toFront ? .front : .back
            guard !self.captureDevices().isEmpty else {
                self.position = previous
                self.say("That camera is not available on this iPhone.")
                DispatchQueue.main.async { self.flipping = false }
                return
            }
            if let dev = self.device, dev.hasTorch, (try? dev.lockForConfiguration()) != nil {
                if dev.isTorchModeSupported(.off) { dev.torchMode = .off }
                dev.unlockForConfiguration()
            }
            self.zoomTarget = 1.0
            if toFront {
                self.flashQ = false
                DispatchQueue.main.async { self.flash = false }
            }
            self.ambientGains = nil
            self.torchGains = nil
            self.appliedGains = nil
            self.lastLens = nil
            self.requestedFocusPoint = CGPoint(x: 0.5, y: 0.5)
            self.appliedQuality = ""      // forces a full re-apply on the other camera
            self.applyWantedSettings()
            if self.appliedQuality.isEmpty { self.position = previous }   // could not switch: stay where we were
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.flipping = false }
        }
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
        let is4K = quality == "4K"
        let rate = fps
        queue.async {
            self.isRecordingFlag = true
            self.applyOutputSettings(is4K: is4K, fps: rate)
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

    // MARK: - Submit

    /// Hands the takes to the background uploader and clears them from the recorder. The camera screen can
    /// close right away: sending and stitching carry on without it. Returns false (and says why) if it could not.
    func handOff(to server: URL, autoExport: Bool, mode: SubmitMode = .cut) -> Bool {
        guard !takes.isEmpty else { status = "Record at least one take first."; return false }
        guard Uploader.shared.submit(files: takes, server: server, autoExport: autoExport, mode: mode) else {
            status = Uploader.shared.isBusy
                ? "The previous batch is still sending. Wait for it to finish (see the bar on the home screen)."
                : "Could not prepare the takes for sending."
            return false
        }
        takes.removeAll()
        takeDurations.removeAll()
        takeSizes.removeAll()
        takeInfo.removeAll()
        thumbnail = nil
        thumbnailSource = nil
        status = ""
        loadTakes()      // the files now live in the Uploading folder, so the recorder starts empty
        return true
    }
}
