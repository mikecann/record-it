import AppKit
import AVFoundation
import SwiftUI

protocol CameraPreviewSessionControlling: AnyObject {
    var previewLayer: AVCaptureVideoPreviewLayer { get }

    func start(cameraID: String) async throws
    func stop() async
    func focus(cameraID: String, adjustment: CameraFocusAdjustment?) async throws -> CameraFocusState?
}

enum CameraPreviewState: Equatable {
    case idle
    case starting
    case running
    case stopping
    case failed(String)
}

@MainActor
final class CameraPreviewModel: ObservableObject {
    @Published private(set) var state: CameraPreviewState = .idle
    @Published private(set) var focus: CameraFocusState?
    @Published private(set) var pendingFocus: CameraFocusAdjustment?
    @Published private(set) var focusError: String?

    let cameraID: String
    private let controller: any CameraPreviewSessionControlling
    private let preferences: RecordingPreferences
    private var stopRequested = false
    private var requestedFocus: CameraFocusAdjustment?
    private var focusTask: Task<Void, Never>?
    private var autofocusReadyAt: ContinuousClock.Instant?

    init(
        cameraID: String,
        preferences: RecordingPreferences = RecordingPreferences(),
        controller: any CameraPreviewSessionControlling = SystemCameraPreviewSessionController()
    ) {
        self.cameraID = cameraID
        self.preferences = preferences
        self.controller = controller
    }

    var previewLayer: AVCaptureVideoPreviewLayer { controller.previewLayer }

    func start() async {
        guard state != .running, state != .starting else { return }
        stopRequested = false
        autofocusReadyAt = nil
        state = .starting

        do {
            try await controller.start(cameraID: cameraID)
            guard !stopRequested, !Task.isCancelled else {
                await controller.stop()
                state = .idle
                return
            }
            state = .running
            await loadFocus()
        } catch {
            state = stopRequested || Task.isCancelled
                ? .idle
                : .failed(error.localizedDescription)
        }
    }

    @discardableResult
    func stop(snapshotAutofocus: Bool = false) async -> CameraAutofocusSnapshot? {
        guard state != .idle, state != .stopping else { return nil }
        let wasRunning = state == .running
        stopRequested = true
        state = .stopping
        await focusTask?.value
        var snapshot: CameraAutofocusSnapshot?
        if snapshotAutofocus, wasRunning, preferences.locksFocusWhenRecording(cameraID: cameraID),
           preferences.cameraFocus(for: cameraID)?.isAutomatic != false,
           let autofocusReadyAt {
            try? await Task.sleep(until: autofocusReadyAt, clock: .continuous)
            if let current = try? await controller.focus(cameraID: cameraID, adjustment: nil), current.isAutomatic {
                snapshot = CameraAutofocusSnapshot(cameraID: cameraID, position: current.position)
            }
        }
        await controller.stop()
        state = .idle
        return snapshot
    }

    func setFocus(_ adjustment: CameraFocusAdjustment) {
        guard state == .running, let focus, adjustment != (pendingFocus ?? .set(focus.setting)) else { return }
        pendingFocus = adjustment
        requestedFocus = adjustment
        guard focusTask == nil else { return }
        focusTask = Task { await applyRequestedFocus() }
    }

    private func loadFocus() async {
        focusError = nil
        do {
            let saved = preferences.cameraFocusForPreview(cameraID: cameraID).map(CameraFocusAdjustment.set)
            updateFocus(try await controller.focus(cameraID: cameraID, adjustment: saved))
        } catch {
            focusError = "Couldn’t load camera focus. \(error.localizedDescription)"
            updateFocus(try? await controller.focus(cameraID: cameraID, adjustment: nil))
        }
    }

    private func updateFocus(_ result: CameraFocusState?) {
        focus = result
        autofocusReadyAt = result?.isAutomatic == true
            ? .now + .seconds(KiyoFocusControls.autofocusSettlingTime)
            : nil
    }

    private func applyRequestedFocus() async {
        defer {
            focusTask = nil
            pendingFocus = nil
        }
        while let adjustment = requestedFocus {
            requestedFocus = nil
            do {
                guard let updated = try await controller.focus(cameraID: cameraID, adjustment: adjustment) else {
                    throw RecordItError.message("The camera is no longer available.")
                }
                updateFocus(updated)
                preferences.setCameraFocus(updated.setting, for: cameraID)
                focusError = nil
            } catch {
                focusError = "Couldn’t change camera focus. \(error.localizedDescription)"
                updateFocus((try? await controller.focus(cameraID: cameraID, adjustment: nil)) ?? focus)
            }
        }
    }
}

final class SystemCameraPreviewSessionController: CameraPreviewSessionControlling, @unchecked Sendable {
    let previewLayer = AVCaptureVideoPreviewLayer()
    private let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.mikerosoft.record-it.camera-preview")
    private var configurationLockedDevice: AVCaptureDevice?

    func start(cameraID: String) async throws {
        guard await requestCameraPreviewAccess() else {
            throw RecordItError.message(
                "Camera access is required. Enable it in Privacy & Security → Camera."
            )
        }

        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async { [self] in
                do {
                    // Reapply the exact format every time the preview opens. Another
                    // camera app may have changed the device format since the last run.
                    try configureSession(cameraID: cameraID)
                    previewLayer.session = session
                    if !session.isRunning {
                        session.startRunning()
                    }
                    guard session.isRunning else {
                        throw RecordItError.message("The camera preview could not be started.")
                    }
                    if let activeInput = session.inputs
                        .compactMap({ $0 as? AVCaptureDeviceInput })
                        .first(where: { $0.device.hasMediaType(.video) }) {
                        let activeFormat = activeInput.device.activeFormat
                        let dimensions = CMVideoFormatDescriptionGetDimensions(
                            activeFormat.formatDescription
                        )
                        let duration = activeInput.device.activeVideoMinFrameDuration
                        let frameRate = duration.seconds > 0 ? 1 / duration.seconds : 0
                        RecordingDiagnostics.shared.log(
                            "camera.preview running format=\(dimensions.width)x\(dimensions.height) "
                                + "fps=\(String(format: "%.6f", frameRate))"
                        )
                    }
                    continuation.resume()
                } catch {
                    previewLayer.session = nil
                    releaseDeviceConfigurationLock()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                if session.isRunning {
                    session.stopRunning()
                }
                previewLayer.session = nil
                releaseDeviceConfigurationLock()
                continuation.resume()
            }
        }
    }

    func focus(cameraID: String, adjustment: CameraFocusAdjustment?) async throws -> CameraFocusState? {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async {
                continuation.resume(with: Result {
                    guard let controls = try KiyoFocusControls.open(cameraID: cameraID) else { return nil }
                    if let adjustment { return try controls.adjust(adjustment) }
                    return try controls.state()
                })
            }
        }
    }

    private func configureSession(cameraID: String) throws {
        guard let device = CaptureDeviceCatalog.camera(withID: cameraID) else {
            throw RecordItError.message("The selected camera is no longer available.")
        }
        guard let format = CaptureDeviceCatalog.preferredDeviceFormat(for: device) else {
            throw RecordItError.message("The selected camera has no format that supports 30 fps.")
        }
        let frameRateRanges = format.videoSupportedFrameRateRanges
        let frameRateOptions = frameRateRanges.map {
            CameraFrameRateRangeOption(
                minimumFrameRate: $0.minFrameRate,
                maximumFrameRate: $0.maxFrameRate
            )
        }
        guard let frameRateRangeIndex = preferredCameraFrameRateRangeIndex(in: frameRateOptions) else {
            throw RecordItError.message("The selected camera did not report a usable frame duration.")
        }
        let frameRateRange = frameRateRanges[frameRateRangeIndex]

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.inputs.forEach(session.removeInput)

        let input = try AVCaptureDeviceInput(device: device)
        try addPreviewCameraInputThenApplySelectedFormat {
            guard session.canAddInput(input) else {
                throw RecordItError.message("The selected camera could not be added to the preview.")
            }
            session.addInput(input)
        } applyFormat: {
            try device.lockForConfiguration()
            configurationLockedDevice = device

            // On macOS, setting activeFormat directly makes the selected input
            // format authoritative only while the configuration lock is held.
            // Keep the lock until Preview closes, otherwise startRunning() is
            // allowed to silently replace 4K30 with a lower format.
            device.activeFormat = format
            // Use the duration reported by the hardware rather than constructing
            // an idealized 1/30 value. Some UVC cameras advertise a slightly
            // different timing and raise an Objective-C exception for 1/30.
            device.activeVideoMinFrameDuration = frameRateRange.minFrameDuration
            device.activeVideoMaxFrameDuration = frameRateRange.minFrameDuration
        }
    }

    private func releaseDeviceConfigurationLock() {
        configurationLockedDevice?.unlockForConfiguration()
        configurationLockedDevice = nil
    }
}

func addPreviewCameraInputThenApplySelectedFormat(
    addInput: () throws -> Void,
    applyFormat: () throws -> Void
) rethrows {
    // AVCaptureDevice can reject or replace an active format until its input
    // belongs to the session, so keep this ordering explicit and tested.
    try addInput()
    try applyFormat()
}

@MainActor
final class InlineCameraPreviewController: ObservableObject {
    @Published private(set) var model: CameraPreviewModel?

    private let makeSessionController: @MainActor () -> any CameraPreviewSessionControlling
    private let preferences: RecordingPreferences
    // Show and hide run one at a time. A new camera session must not start
    // while the previous one still holds the device's configuration lock.
    private var lastTransition: Task<Void, Never>?

    init(
        preferences: RecordingPreferences = RecordingPreferences(),
        makeSessionController: @escaping @MainActor () -> any CameraPreviewSessionControlling = {
            SystemCameraPreviewSessionController()
        }
    ) {
        self.preferences = preferences
        self.makeSessionController = makeSessionController
    }

    var isPreviewOpen: Bool { model != nil }

    func show(cameraID: String) async {
        await runAfterPreviousTransition { [self] in
            guard model?.cameraID != cameraID else { return }
            await stopCurrentPreview()
            let model = CameraPreviewModel(
                cameraID: cameraID, preferences: preferences, controller: makeSessionController()
            )
            self.model = model
            await model.start()
        }
    }

    func hide() async {
        await runAfterPreviousTransition { [self] in
            await stopCurrentPreview()
        }
    }

    func prepareForRecording(cameraID: String?) async -> CameraAutofocusSnapshot? {
        var snapshot: CameraAutofocusSnapshot?
        await runAfterPreviousTransition { [self] in
            snapshot = await stopCurrentPreview(snapshotFor: cameraID)
        }
        return snapshot
    }

    func retry(_ failedModel: CameraPreviewModel) async {
        await runAfterPreviousTransition { [self] in
            guard model === failedModel else { return }
            await failedModel.start()
        }
    }

    @discardableResult
    private func stopCurrentPreview(snapshotFor cameraID: String? = nil) async -> CameraAutofocusSnapshot? {
        guard let model else { return nil }
        self.model = nil
        return await model.stop(snapshotAutofocus: cameraID == model.cameraID)
    }

    private func runAfterPreviousTransition(_ transition: @escaping @MainActor () async -> Void) async {
        let previous = lastTransition
        let task = Task { @MainActor in
            await previous?.value
            await transition()
        }
        lastTransition = task
        await task.value
    }
}

enum CameraCanvasSource: Equatable {
    case hidden
    case unavailable
    case waiting
    case preview
    case recording
}

func cameraCanvasSource(
    showsPreview: Bool,
    hasCamera: Bool,
    hasRecordingPreview: Bool,
    isChangingCapture: Bool
) -> CameraCanvasSource {
    guard showsPreview else { return .hidden }
    if hasRecordingPreview { return .recording }
    if isChangingCapture { return .waiting }
    return hasCamera ? .preview : .unavailable
}

@MainActor
struct CameraCanvas: View {
    let source: CameraCanvasSource
    let previewModel: CameraPreviewModel?
    let recordingLayer: AVCaptureVideoPreviewLayer?
    let retryPreview: @MainActor (CameraPreviewModel) async -> Void

    var body: some View {
        ZStack {
            CameraPreviewSurface(previewLayer: visibleLayer)
                .accessibilityLabel(source == .recording ? "Camera preview while recording" : "Camera preview")

            switch source {
            case .hidden:
                Label("Camera preview is hidden", systemImage: "video.slash")
            case .unavailable:
                Label("No camera selected", systemImage: "video.slash")
            case .waiting:
                ProgressView()
                    .accessibilityLabel("Switching camera preview")
            case .preview:
                if let previewModel {
                    CameraPreviewStatus(model: previewModel, retryPreview: retryPreview)
                } else {
                    ProgressView("Starting camera…")
                }
            case .recording:
                EmptyView()
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
    }

    private var visibleLayer: AVCaptureVideoPreviewLayer? {
        switch source {
        case .preview: previewModel?.previewLayer
        case .recording: recordingLayer
        case .hidden, .unavailable, .waiting: nil
        }
    }
}

@MainActor
private struct CameraPreviewStatus: View {
    @ObservedObject var model: CameraPreviewModel
    let retryPreview: @MainActor (CameraPreviewModel) async -> Void

    var body: some View {
        switch model.state {
        case .idle, .starting:
            ProgressView("Starting camera…")
        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "video.slash")
                Text(message)
                    .multilineTextAlignment(.center)
                Button("Try Again") {
                    Task { await retryPreview(model) }
                }
            }
            .frame(maxWidth: 320)
            .padding(20)
        case .running, .stopping:
            EmptyView()
        }
    }
}

@MainActor
struct CameraFocusControlsView: View {
    @ObservedObject var model: CameraPreviewModel
    @ObservedObject var preferences: RecordingPreferences

    var body: some View {
        if model.state == .running, let focus = model.focus {
            focusControls(focus)
        }
        if let error = model.focusError {
            Text(error)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func focusControls(_ focus: CameraFocusState) -> some View {
        let isAutomatic = model.pendingFocus?.isAutomatic ?? focus.isAutomatic
        return VStack(alignment: .leading, spacing: 8) {
            Toggle("Autofocus", isOn: Binding(
                get: { isAutomatic },
                set: { model.setFocus($0 ? .set(.automatic) : .lockCurrent) }
            ))
            .toggleStyle(.checkbox)
            .disabled(model.pendingFocus != nil)

            if isAutomatic {
                Toggle("Lock focus when recording", isOn: Binding(
                    get: { preferences.locksFocusWhenRecording(cameraID: model.cameraID) },
                    set: { preferences.setLocksFocusWhenRecording($0, cameraID: model.cameraID) }
                ))
                .toggleStyle(.checkbox)
                .disabled(model.pendingFocus != nil)
            } else {
                Slider(value: Binding(
                    get: {
                        if case .set(.manual(let position)) = model.pendingFocus { return Double(position) }
                        return Double(focus.position)
                    },
                    set: { model.setFocus(.set(.manual(Int($0)))) }
                ), in: Double(focus.range.lowerBound)...Double(focus.range.upperBound), step: 1) {
                    Text("Focus")
                }
                .disabled(model.pendingFocus == .lockCurrent)
            }
        }
    }
}

private struct CameraPreviewSurface: NSViewRepresentable {
    let previewLayer: AVCaptureVideoPreviewLayer?

    func makeNSView(context: Context) -> CameraPreviewNSView {
        CameraPreviewNSView()
    }

    func updateNSView(_ nsView: CameraPreviewNSView, context: Context) {
        nsView.setPreviewLayer(previewLayer)
    }

    static func dismantleNSView(_ nsView: CameraPreviewNSView, coordinator: ()) {
        nsView.setPreviewLayer(nil)
    }
}

final class CameraPreviewNSView: NSView {
    private var previewLayer: AVCaptureVideoPreviewLayer?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setPreviewLayer(_ nextLayer: AVCaptureVideoPreviewLayer?) {
        guard previewLayer !== nextLayer else { return }
        previewLayer?.removeFromSuperlayer()
        previewLayer = nextLayer
        if let nextLayer {
            nextLayer.videoGravity = .resizeAspect
            layer?.addSublayer(nextLayer)
            updatePreviewFrame()
        }
    }

    override func layout() {
        super.layout()
        updatePreviewFrame()
    }

    private func updatePreviewFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer?.frame = bounds
        CATransaction.commit()
    }
}

/// The camera the preview should be showing, or nil for no preview. The
/// preview comes up by itself in Camera and Both modes and comes back after
/// a take; the recorder needs the camera while a take is starting or running.
func cameraPreviewCameraID(
    showsPreview: Bool,
    capturesCamera: Bool,
    selectedCameraID: String?,
    isRecording: Bool,
    isBusy: Bool
) -> String? {
    guard showsPreview, capturesCamera, !isRecording, !isBusy else { return nil }
    return selectedCameraID
}

func cameraPreviewButtonIsDisabled(
    hasSelectedCamera: Bool,
    isRecording: Bool,
    isBusy: Bool
) -> Bool {
    !hasSelectedCamera || isRecording || isBusy
}

private func requestCameraPreviewAccess() async -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
        true
    case .notDetermined:
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .video) { granted in
                continuation.resume(returning: granted)
            }
        }
    case .denied, .restricted:
        false
    @unknown default:
        false
    }
}
