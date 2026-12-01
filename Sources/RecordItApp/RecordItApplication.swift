import AppKit
import SwiftUI

@MainActor
final class RecordItAppDelegate: NSObject, NSApplicationDelegate {
    weak var recordingModel: RecordingViewModel?
    private var terminationSignal: TerminationSignalBridge?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Quit the normal way on SIGTERM, so a take in progress is finished first.
        terminationSignal = TerminationSignalBridge {
            RecordingDiagnostics.shared.log("app.sigterm quitting")
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let recordingModel, recordingModel.isRecording || recordingModel.isBusy else {
            return .terminateNow
        }

        Task {
            await recordingModel.finishRecordingBeforeQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
@MainActor
struct RecordItApplication: App {
    @NSApplicationDelegateAdaptor(RecordItAppDelegate.self) private var appDelegate
    @StateObject private var model = RecordingViewModel()

    var body: some Scene {
        Window("Record It", id: "recorder") {
            RecordItView(model: model)
                .onAppear {
                    appDelegate.recordingModel = model
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
        }
        .defaultSize(width: 1160, height: 710)
        .windowResizability(.contentMinSize)
    }
}

struct RecordItView: View {
    @ObservedObject var model: RecordingViewModel
    @ObservedObject private var preferences: RecordingPreferences
    @StateObject private var cameraPreview: InlineCameraPreviewController
    @StateObject private var teleprompter = TeleprompterLauncher()
    @State private var showingEncoderSettings = false
    @State private var showingNewProject = false
    @State private var isChangingRecording = false

    init(model: RecordingViewModel) {
        self.model = model
        preferences = model.preferences
        _cameraPreview = StateObject(wrappedValue: InlineCameraPreviewController(preferences: model.preferences))
    }

    var body: some View {
        workspace
        .frame(minHeight: 260)
        .task {
            await model.load()
        }
        .task(id: previewCameraID) {
            if let previewCameraID {
                await cameraPreview.show(cameraID: previewCameraID)
            } else if !isChangingRecording {
                await cameraPreview.hide()
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSApplication.didChangeScreenParametersNotification
            )
        ) { _ in
            model.refreshDisplaysAfterSystemChange()
        }
        .alert(
            "Record It",
            isPresented: Binding(
                get: { model.presentedError != nil },
                set: { if !$0 { model.presentedError = nil } }
            )
        ) {
            Button("OK") { model.presentedError = nil }
        } message: {
            Text(model.presentedError ?? "Unknown error")
        }
        .alert(
            "Recording problem. Still recording.",
            isPresented: Binding(
                get: { model.pendingProblemAlert != nil },
                set: { if !$0 { model.acknowledgeProblem() } }
            ),
            presenting: model.pendingProblemAlert
        ) { _ in
            Button("Keep Recording") { model.acknowledgeProblem() }
            Button("Stop Recording", role: .destructive) {
                Task { await model.stopRecording() }
            }
        } message: { problem in
            Text(
                "\(problem.sourceName) at \(problem.timecode) into the take: \(problem.message)\n\n"
                    + "Every source is still being written. Stop if this take is ruined, "
                    + "or keep going and fix it in the edit. The time is saved next to the files."
            )
        }
        .sheet(isPresented: $showingEncoderSettings) {
            EncoderSettingsView(model: model)
        }
        .sheet(isPresented: $showingNewProject) {
            NewProjectView(model: model)
        }
    }

    @ViewBuilder
    private var workspace: some View {
        if model.mode.capturesCamera {
            HSplitView {
                CameraCanvas(
                    source: cameraCanvasSource(
                        showsPreview: preferences.showsCameraPreview,
                        hasCamera: model.selectedCamera != nil,
                        hasRecordingPreview: model.recordingCameraPreview != nil,
                        isChangingCapture: isChangingRecording || model.isBusy || model.isRecording
                    ),
                    previewModel: cameraPreview.model,
                    recordingLayer: model.recordingCameraPreview,
                    retryPreview: cameraPreview.retry
                )
                .frame(minWidth: 200, idealWidth: 720, maxWidth: .infinity, maxHeight: .infinity)

                sidebar
                    .frame(minWidth: 390, idealWidth: 420, maxWidth: 540, maxHeight: .infinity)
            }
        } else {
            sidebar
                .frame(minWidth: 390, idealWidth: 500, maxWidth: 540)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var sidebar: some View {
        let showDashboard = shouldShowRecordingDashboard(isRecording: model.isRecording, isBusy: model.isBusy)
        return VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 18)
                .padding(.vertical, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if showDashboard {
                        recordingDashboard
                    } else {
                        VStack(alignment: .leading, spacing: 18) {
                            captureMode
                            configuration
                            if let previewModel = cameraPreview.model, preferences.showsCameraPreview {
                                CameraFocusControlsView(model: previewModel, preferences: preferences)
                            }
                        }
                        .disabled(isChangingRecording)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
            }
            .id(showDashboard)

            Divider()

            footer
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.red, Color(red: 0.72, green: 0.05, blue: 0.12)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 52, height: 52)
                Image(systemName: "record.circle.fill")
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Text("Record It")
                .font(.system(size: 23, weight: .bold, design: .rounded))
            Spacer()
            if model.mode.capturesCamera {
                Button(preferences.showsCameraPreview ? "Hide Preview" : "Show Preview") {
                    preferences.showsCameraPreview.toggle()
                }
                .disabled(cameraPreviewButtonIsDisabled(
                    hasSelectedCamera: model.selectedCamera != nil,
                    isRecording: model.isRecording,
                    isBusy: model.isBusy || isChangingRecording
                ))
            }
        }
    }

    private var captureMode: some View {
        Picker("Record", selection: $model.mode) {
            ForEach(RecordingMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(model.isRecording || model.isBusy)
    }

    private var recordingDashboard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("RECORDING", systemImage: "record.circle.fill")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.red)
                Spacer()
                if let startedAt = model.recordingStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(elapsedTime(from: startedAt, to: context.date))
                            .font(.title2.monospacedDigit().weight(.semibold))
                    }
                }
            }

            recordingHealthBanner

            if !model.captureProblems.isEmpty {
                problemList
            }

            if model.activeTelemetry.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(model.mode == .audio
                         ? "Waiting for the first written audio sample…"
                         : "Waiting for the first written video sample…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ForEach(model.activeTelemetry) { telemetry in
                    recordingSourceCard(telemetry)
                }
            }

            Label(
                model.mode == .audio
                    ? "Audio is monitored continuously. Problems sound an alarm but never stop the take."
                    : "Video and audio are monitored continuously. Problems sound an alarm but never stop the take.",
                systemImage: "shield.checkered"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var problemList: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("Problems this take", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.red)
            ForEach(model.captureProblems) { problem in
                Text(problem.summary)
                    .font(.caption.monospacedDigit())
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }

    private var recordingHealthBanner: some View {
        HStack(spacing: 9) {
            Image(systemName: healthIcon(model.recordingHealth))
                .foregroundStyle(healthColor(model.recordingHealth))
            VStack(alignment: .leading, spacing: 1) {
                Text(overallHealthTitle(model.recordingHealth))
                    .font(.subheadline.weight(.semibold))
                Text(overallHealthDetail(model.recordingHealth))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(11)
        .background(healthColor(model.recordingHealth).opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }

    private func recordingSourceCard(_ telemetry: RecordingTelemetry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(telemetry.source.displayName, systemImage: sourceIcon(telemetry.source))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Label(telemetry.healthMessage, systemImage: healthIcon(telemetry.health))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(healthColor(telemetry.health))
            }

            if telemetry.source == .audio {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Input waveform")
                        Spacer()
                        Text("Live")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                    AudioWaveformView(levels: telemetry.audioWaveformLevels)
                }

                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 7) {
                    GridRow {
                        telemetryValue("Audio timeline", formattedMediaDuration(telemetry.mediaDuration))
                        telemetryValue("File size", formattedByteCount(telemetry.fileSizeBytes))
                    }
                    GridRow {
                        telemetryValue("Audio samples written", telemetry.audioSamplesWritten.formatted())
                        telemetryValue("Format", telemetry.codecName)
                    }
                }
            } else {
                if telemetry.source == .camera {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Microphone waveform")
                            Spacer()
                            Text("Required")
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                        AudioWaveformView(levels: telemetry.audioWaveformLevels)
                    }
                }

                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 7) {
                    GridRow {
                        telemetryValue("Video timeline", formattedMediaDuration(telemetry.mediaDuration))
                        telemetryValue("File size", formattedByteCount(telemetry.fileSizeBytes))
                    }
                    GridRow {
                        telemetryValue("Video samples written", telemetry.videoSamplesWritten.formatted())
                        telemetryValue("Audio samples written", telemetry.audioSamplesWritten.formatted())
                    }
                    GridRow {
                        telemetryValue("Output", telemetry.resolutionLabel)
                        telemetryValue("Encoder", telemetry.codecName)
                    }
                }
            }

            HStack(spacing: 5) {
                Image(systemName: "arrow.down.doc.fill")
                Text("Writing \(telemetry.outputFileName)")
            }
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(telemetry.outputURL.path)
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(healthColor(telemetry.health).opacity(0.35), lineWidth: 1)
        }
    }

    private func telemetryValue(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var configuration: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 14) {
            GridRow {
                rowLabel("Project", systemImage: "folder")
                projectPicker
            }

            GridRow {
                rowLabel("File name", systemImage: "doc")
                fileNameEditor
            }

            if model.mode.requiresVideoEncoder {
                GridRow {
                    rowLabel("Encoder", systemImage: "slider.horizontal.3")
                    encoderSettingsControl
                }
            }

            if model.mode.capturesScreen {
                GridRow {
                    rowLabel("Capture", systemImage: "rectangle.dashed.badge.record")
                    Picker("Capture", selection: $model.screenCaptureTargetKind) {
                        ForEach(ScreenCaptureTargetKind.allCases) { targetKind in
                            Text(targetKind.displayName).tag(targetKind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(model.isRecording || model.isBusy)
                    .onChange(of: model.screenCaptureTargetKind) {
                        guard model.screenCaptureTargetKind == .window else { return }
                        Task { await model.refreshWindows() }
                    }
                }

                GridRow {
                    rowLabel(
                        model.screenCaptureTargetKind == .display ? "Display" : "Window",
                        systemImage: model.screenCaptureTargetKind == .display ? "display" : "macwindow"
                    )
                    if model.screenCaptureTargetKind == .display {
                        displayPicker
                    } else {
                        windowPicker
                    }
                }

                GridRow {
                    rowLabel("Screen audio", systemImage: "speaker.wave.2")
                    screenAudioPicker
                }
            }

            if model.mode.capturesCamera {
                GridRow {
                    rowLabel("Camera", systemImage: "video")
                    cameraPicker
                }

                GridRow {
                    rowLabel("Camera audio", systemImage: "mic")
                    microphonePicker(title: "Camera Audio", allowsNone: false)
                }
            }

            if model.mode.capturesCamera || model.mode.capturesAudio {
                GridRow {
                    rowLabel("Recovery audio", systemImage: "lifepreserver")
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.recoveryMicrophone?.name ?? "No separate recovery microphone")
                        Text(model.recoveryMicrophone.map { _ in
                            "Required lossless backup · separate helper process · kept for 14 days"
                        } ?? "Recording is disabled until the MacBook Pro microphone is available")
                            .font(.caption)
                            .foregroundStyle(model.recoveryMicrophone == nil ? Color.red : Color.secondary)
                    }
                }
            }

            if model.mode.capturesAudio {
                GridRow {
                    rowLabel("Audio input", systemImage: "mic")
                    microphonePicker(title: "Audio Input", allowsNone: false)
                }
            }

            GridRow {
                Color.clear.frame(width: 104, height: 1)
                Toggle("Open Finder after recording", isOn: $preferences.openFinderAfterRecording)
                    .disabled(model.isRecording || model.isBusy)
            }
        }
    }

    private var projectPicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Picker("Project", selection: $model.selectedDestinationID) {
                    ForEach(model.destinations) { destination in
                        Text(destination.displayName).tag(destination.id)
                    }
                }
                .labelsHidden()

                Button("New…") {
                    showingNewProject = true
                }
                .help("Create a new project")
                .accessibilityLabel("New project")
            }
            .disabled(model.isRecording || model.isBusy)

            if let outputDirectory = model.selectedDestination?.outputDirectory {
                Text(outputDirectory.path.replacingOccurrences(
                    of: FileManager.default.homeDirectoryForCurrentUser.path,
                    with: "~"
                ))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
        }
    }

    private var displayPicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("Screen", selection: $model.selectedDisplayID) {
                ForEach(model.displays) { display in
                    Text("\(display.name)  ·  \(display.resolutionLabel)").tag(display.id)
                }
            }
            .labelsHidden()
            .disabled(model.isRecording || model.isBusy)

            if let display = model.selectedDisplay {
                Text("\(model.selectedEncoder?.codec.displayName ?? "Hardware") · \(display.resolutionLabel) · 30 fps")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let warning = display.upscalingWarning {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }
        }
    }

    private var windowPicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Picker("Window", selection: $model.selectedWindowID) {
                    if model.windows.isEmpty {
                        Text(model.isRefreshingWindows ? "Loading windows…" : "No windows available")
                            .tag(CGWindowID(0))
                    }
                    ForEach(model.windows) { window in
                        Text(window.displayName).tag(window.id)
                    }
                }
                .labelsHidden()
                .disabled(model.isRecording || model.isBusy || model.isRefreshingWindows)

                Button {
                    Task { await model.refreshWindows() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(model.isRecording || model.isBusy || model.isRefreshingWindows)
                .help("Refresh available windows")
            }

            if let window = model.selectedWindow {
                Text("\(window.sizeLabel) · captured at native window scale · 30 fps")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Label(
                "The window can be covered or moved off-screen. Do not minimize or close it while recording.",
                systemImage: "info.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if model.screenAudioSource.capturesSystemAudio {
                Text("Window audio is isolated by application, not by individual window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var fileNameEditor: some View {
        VStack(alignment: .leading, spacing: 5) {
            TextField("File name", text: $model.fileName)
                .textFieldStyle(.roundedBorder)
                .disabled(model.isRecording || model.isBusy)

            if let preview = outputNamePreview {
                Text(preview)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text("Enter a file name without / or :")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var encoderSettingsControl: some View {
        HStack(spacing: 10) {
            Text(model.encoderSummary)
                .font(.caption)
                .foregroundStyle(model.selectedEncoder == nil ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Button("Settings…") {
                showingEncoderSettings = true
            }
            .disabled(model.availableEncoders.isEmpty || model.isRecording || model.isBusy)
        }
    }

    private var outputNamePreview: String? {
        guard let baseName = model.resolvedFileName else { return nil }
        switch model.mode {
        case .screen:
            return "\(baseName)-screen.mov"
        case .camera:
            return "\(baseName)-camera.mov"
        case .both:
            return "\(baseName)-screen.mov + \(baseName)-camera.mov"
        case .audio:
            return "\(baseName)-audio.m4a"
        }
    }

    private var screenAudioPicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("Screen Audio", selection: $model.screenAudioSource) {
                ForEach(ScreenAudioSource.allCases) { source in
                    Text(source.displayName).tag(source)
                }
            }
            .labelsHidden()
            .disabled(model.isRecording || model.isBusy)

            Text(model.screenAudioSource.capturesSystemAudio
                 ? "Captures music, videos, and other Mac playback, not a microphone"
                 : "The screen recording will have no audio track")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var cameraPicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("Camera", selection: $model.selectedCameraID) {
                ForEach(model.cameras) { camera in
                    Text("\(camera.name)  ·  \(camera.resolutionLabel)").tag(camera.id)
                }
            }
            .labelsHidden()
            .disabled(model.isRecording || model.isBusy)

            if let camera = model.selectedCamera {
                HStack(spacing: 5) {
                    Image(systemName: camera.recordsNative4K ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    Text(camera.recordsNative4K
                         ? "Native 4K · \(model.selectedEncoder?.codec.displayName ?? "hardware") · 30 fps"
                         : "This camera cannot supply native 4K at 30 fps")
                }
                .font(.caption)
                .foregroundStyle(camera.recordsNative4K ? Color.secondary : Color.orange)
            }
        }
    }

    private func microphonePicker(title: String, allowsNone: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker(title, selection: $model.selectedMicrophoneID) {
                if allowsNone {
                    Text("None").tag("")
                }
                ForEach(model.microphones) { microphone in
                    Text(microphone.name).tag(microphone.id)
                }
            }
            .labelsHidden()
            .disabled(model.isRecording || model.isBusy)

            Text(model.selectedMicrophone.map {
                "Records microphone audio from \($0.name)"
            } ?? (allowsNone
                  ? "The camera recording will have no audio track"
                  : "Choose an input device before recording"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.isRecording ? Color.red : Color.secondary.opacity(0.45))
                    .frame(width: 9, height: 9)
                Text(model.statusMessage)
                    .font(.subheadline.weight(.medium))
            }
            HStack(spacing: 10) {
                Spacer()
                teleprompterButton
                recordingButton
            }
        }
    }

    private var teleprompterButton: some View {
        // Stays enabled while recording: opening the prompter mid-take
        // doesn't touch the capture pipeline.
        Button {
            Task {
                if let message = await teleprompter.open() {
                    model.presentedError = message
                }
            }
        } label: {
            HStack(spacing: 6) {
                if teleprompter.isOpening {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "text.alignleft")
                }
                Text("Teleprompter")
            }
        }
        .controlSize(.large)
        .disabled(teleprompter.isOpening)
        .help("Open Telemprompit")
    }

    private var recordingButton: some View {
        Button {
            isChangingRecording = true
            Task {
                defer { isChangingRecording = false }
                if model.isRecording {
                    await model.stopRecording()
                } else {
                    let cameraID = model.mode.capturesCamera ? model.selectedCamera?.id : nil
                    let snapshot = await cameraPreview.prepareForRecording(cameraID: cameraID)
                    await model.startRecording(autofocusSnapshot: snapshot)
                }
            }
        } label: {
            HStack(spacing: 8) {
                if isChangingRecording {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: model.isRecording ? "stop.fill" : "record.circle")
                }
                Text(model.isRecording ? "Stop Recording" : "Start Recording")
            }
            .frame(minWidth: 130)
        }
        .buttonStyle(.borderedProminent)
        .tint(model.isRecording ? .red : .accentColor)
        .controlSize(.large)
        .disabled(isChangingRecording || recordButtonIsDisabled(
            canRecord: model.canRecord,
            isRecording: model.isRecording,
            isBusy: model.isBusy
        ))
    }

    private var previewCameraID: String? {
        cameraPreviewCameraID(
            showsPreview: preferences.showsCameraPreview,
            capturesCamera: model.mode.capturesCamera,
            selectedCameraID: model.selectedCamera?.id,
            isRecording: model.isRecording,
            isBusy: model.isBusy || isChangingRecording
        )
    }

    private func rowLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.subheadline.weight(.medium))
            .frame(width: 104, alignment: .leading)
    }

    private func sourceIcon(_ source: CaptureSource) -> String {
        switch source {
        case .screen: "display"
        case .camera: "video"
        case .audio: "waveform"
        case .recoveryAudio: "lifepreserver"
        }
    }
}

private struct NewProjectView: View {
    @ObservedObject var model: RecordingViewModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameIsFocused: Bool
    @State private var name = ""
    @State private var creationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New project")
                .font(.title2.weight(.semibold))

            TextField("Project name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameIsFocused)
                .onChange(of: name) { _, _ in creationError = nil }

            VStack(alignment: .leading, spacing: 5) {
                Text("Create a folder in:")
                Text(model.projectsRoot.path.replacingOccurrences(
                    of: FileManager.default.homeDirectoryForCurrentUser.path,
                    with: "~"
                ))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                Text("Recordings will go in its source folder.")
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            if let creationError {
                Text(creationError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Project") {
                    do {
                        try model.createProject(named: name)
                        dismiss()
                    } catch {
                        creationError = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isRecording || model.isBusy)
            }
        }
        .padding(24)
        .frame(width: 420)
        .onAppear { nameIsFocused = true }
    }
}

private struct AudioWaveformView: View {
    let levels: [Float]
    private let sampleCapacity = 72

    var body: some View {
        Canvas { context, size in
            var centreLine = Path()
            centreLine.move(to: CGPoint(x: 0, y: size.height / 2))
            centreLine.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            context.stroke(centreLine, with: .color(.secondary.opacity(0.2)), lineWidth: 1)

            let visibleLevels = Array(levels.suffix(sampleCapacity))
            let slotWidth = size.width / CGFloat(sampleCapacity)
            let firstSlot = sampleCapacity - visibleLevels.count
            for (index, rawLevel) in visibleLevels.enumerated() {
                let level = CGFloat(min(1, max(0, rawLevel)))
                let height = max(2, level * (size.height - 10))
                let width = max(1, slotWidth * 0.58)
                let x = (CGFloat(firstSlot + index) + 0.5) * slotWidth - width / 2
                let bar = CGRect(
                    x: x,
                    y: (size.height - height) / 2,
                    width: width,
                    height: height
                )
                context.fill(
                    Path(roundedRect: bar, cornerRadius: width / 2),
                    with: .color(.accentColor)
                )
            }
        }
        .frame(height: 64)
        .padding(.horizontal, 6)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Live input waveform")
        .accessibilityValue("\(Int((levels.last ?? 0) * 100)) percent")
    }
}

private struct EncoderSettingsView: View {
    @ObservedObject var model: RecordingViewModel
    @ObservedObject private var preferences: RecordingPreferences
    @Environment(\.dismiss) private var dismiss

    init(model: RecordingViewModel) {
        self.model = model
        preferences = model.preferences
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Settings")
                    .font(.title2.bold())
                Text("Only available H.264 and HEVC hardware encoders are shown.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 16) {
                GridRow {
                    settingsLabel("Encoder")
                    Picker("Encoder", selection: $preferences.selectedEncoderID) {
                        ForEach(model.availableEncoders) { encoder in
                            Text(encoder.displayName).tag(encoder.id)
                        }
                    }
                    .labelsHidden()
                }

                GridRow {
                    settingsLabel("Screen quality")
                    Picker("Screen quality", selection: $preferences.screenQuality) {
                        ForEach(ScreenQuality.allCases) { quality in
                            Text(quality.displayName).tag(quality)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(model.selectedEncoder?.supportsConstantQuality != true)
                }

                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    Text(screenQualityExplanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                GridRow {
                    settingsLabel("Rate control")
                    Picker("Rate control", selection: $preferences.rateControl) {
                        ForEach(supportedRateControls) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                rateControlFields
            }

            Text(preferences.rateControl.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    settingsLabel("Camera delay")
                    integerControl(value: $preferences.cameraDelayMilliseconds, range: 0...500, step: 5, unit: "ms")
                }
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    Text("A webcam's picture runs behind its microphone, so camera recordings place each frame this much earlier to keep lips in time with the voice. 80 ms suits the Kiyo with the Yeti; 0 turns it off.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            HStack {
                Label("Settings are saved automatically", systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 500)
        .onChange(of: preferences.selectedEncoderID) {
            preferences.reconcileEncoderSelection(in: model.availableEncoders)
        }
        .onChange(of: preferences.bitRateMbps) {
            if preferences.maximumBitRateMbps < preferences.bitRateMbps {
                preferences.maximumBitRateMbps = preferences.bitRateMbps
            }
        }
    }

    @ViewBuilder
    private var rateControlFields: some View {
        switch preferences.rateControl {
        case .cbr:
            GridRow {
                settingsLabel("Bitrate")
                integerControl(value: $preferences.bitRateMbps, range: 1...500, step: 5, unit: "Mbps")
            }
        case .cqp:
            GridRow {
                settingsLabel("QP level")
                integerControl(value: $preferences.qualityParameter, range: 0...51, step: 1, unit: "lower is better")
            }
        case .vbr:
            GridRow {
                settingsLabel("Target bitrate")
                integerControl(value: $preferences.bitRateMbps, range: 1...500, step: 5, unit: "Mbps")
            }
            GridRow {
                settingsLabel("Maximum bitrate")
                integerControl(
                    value: $preferences.maximumBitRateMbps,
                    range: min(500, max(1, preferences.bitRateMbps))...500,
                    step: 5,
                    unit: "Mbps"
                )
            }
        }
    }

    private var screenQualityExplanation: String {
        guard model.selectedEncoder?.supportsConstantQuality == true else {
            return "This encoder has no constant-quality mode, so screen recordings use the rate control below."
        }
        return preferences.screenQuality.explanation
    }

    private var supportedRateControls: [RateControlMode] {
        guard let encoder = model.selectedEncoder else { return [] }
        return RateControlMode.allCases.filter { encoder.supportedRateControls.contains($0) }
    }

    private func settingsLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .frame(width: 118, alignment: .leading)
    }

    private func integerControl(
        value: Binding<Int>,
        range: ClosedRange<Int>,
        step: Int,
        unit: String
    ) -> some View {
        HStack(spacing: 8) {
            TextField("Value", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 72)
            Text(unit)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Stepper("", value: value, in: range, step: step)
                .labelsHidden()
        }
    }
}

func recordButtonIsDisabled(
    canRecord: Bool,
    isRecording: Bool,
    isBusy: Bool
) -> Bool {
    isBusy || (!canRecord && !isRecording)
}

private func elapsedTime(from start: Date, to end: Date) -> String {
    let seconds = max(0, Int(end.timeIntervalSince(start)))
    return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
}

private func formattedMediaDuration(_ duration: TimeInterval) -> String {
    let seconds = max(0, Int(duration))
    return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
}

private func formattedByteCount(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func healthColor(_ health: RecordingHealth) -> Color {
    switch health {
    case .starting: .secondary
    case .healthy: .green
    case .warning: .orange
    case .failed: .red
    }
}

private func healthIcon(_ health: RecordingHealth) -> String {
    switch health {
    case .starting: "hourglass"
    case .healthy: "checkmark.circle.fill"
    case .warning: "exclamationmark.triangle.fill"
    case .failed: "xmark.octagon.fill"
    }
}

private func overallHealthTitle(_ health: RecordingHealth) -> String {
    switch health {
    case .starting: "Starting capture pipelines"
    case .healthy: "Recording is healthy"
    case .warning: "Recording needs attention"
    case .failed: "A source has a problem"
    }
}

private func overallHealthDetail(_ health: RecordingHealth) -> String {
    switch health {
    case .starting: "Waiting for confirmed media writes"
    case .healthy: "Media samples are reaching the output file"
    case .warning: "Capture activity has slowed; the watchdog is still monitoring it"
    case .failed: "Still recording. Check the source below before you carry on"
    }
}
