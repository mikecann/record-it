import AppKit
import AVFoundation
import XCTest
@testable import RecordItApp

@MainActor
final class CameraPreviewTests: XCTestCase {
    func testRecordingCameraTakesOverTheCanvasDuringTheHandoff() {
        XCTAssertEqual(cameraCanvasSource(
            showsPreview: true, hasCamera: true, hasRecordingPreview: false, isChangingCapture: true
        ), .waiting)
        XCTAssertEqual(cameraCanvasSource(
            showsPreview: true, hasCamera: true, hasRecordingPreview: true, isChangingCapture: true
        ), .recording)
        XCTAssertEqual(cameraCanvasSource(
            showsPreview: true, hasCamera: true, hasRecordingPreview: false, isChangingCapture: false
        ), .preview)
    }

    func testHiddenPreviewAndMissingCameraHaveTheirOwnCanvasStates() {
        XCTAssertEqual(cameraCanvasSource(
            showsPreview: false, hasCamera: true, hasRecordingPreview: true, isChangingCapture: false
        ), .hidden)
        XCTAssertEqual(cameraCanvasSource(
            showsPreview: true, hasCamera: false, hasRecordingPreview: false, isChangingCapture: false
        ), .unavailable)
    }

    func testPreviewHostResizesTheLayerAndReplacesItWithoutRetainingTheOldOne() {
        let surface = CameraPreviewNSView()
        let idle = AVCaptureVideoPreviewLayer()
        let recording = AVCaptureVideoPreviewLayer()
        surface.setPreviewLayer(idle)
        surface.frame = NSRect(x: 0, y: 0, width: 590, height: 310)
        surface.layout()
        XCTAssertEqual(idle.frame, surface.bounds)
        XCTAssertEqual(idle.videoGravity, .resizeAspect)

        surface.setPreviewLayer(recording)
        XCTAssertNil(idle.superlayer)
        XCTAssertEqual(recording.frame, surface.bounds)
        surface.frame.size = NSSize(width: 340, height: 520)
        surface.layout()
        XCTAssertEqual(recording.frame, surface.bounds)

        surface.setPreviewLayer(nil)
        XCTAssertNil(recording.superlayer)
    }

    func testPreviewAppliesThePreferredCameraFormatAfterAddingTheInput() {
        var configurationSteps: [String] = []

        addPreviewCameraInputThenApplySelectedFormat(
            addInput: { configurationSteps.append("input") },
            applyFormat: { configurationSteps.append("format") }
        )

        XCTAssertEqual(configurationSteps, ["input", "format"])
    }

    func testPreviewShowsTheSelectedCameraWheneverACameraModeIsIdle() {
        XCTAssertEqual(cameraPreviewCameraID(
            showsPreview: true, capturesCamera: true, selectedCameraID: "razer",
            isRecording: false, isBusy: false
        ), "razer")
    }

    func testPreviewStaysAwayWhenTurnedOffRecordingOrWithoutACamera() {
        XCTAssertNil(cameraPreviewCameraID(
            showsPreview: false, capturesCamera: true, selectedCameraID: "razer",
            isRecording: false, isBusy: false
        ))
        XCTAssertNil(cameraPreviewCameraID(
            showsPreview: true, capturesCamera: false, selectedCameraID: "razer",
            isRecording: false, isBusy: false
        ))
        XCTAssertNil(cameraPreviewCameraID(
            showsPreview: true, capturesCamera: true, selectedCameraID: nil,
            isRecording: false, isBusy: false
        ))
        XCTAssertNil(cameraPreviewCameraID(
            showsPreview: true, capturesCamera: true, selectedCameraID: "razer",
            isRecording: true, isBusy: false
        ))
        XCTAssertNil(cameraPreviewCameraID(
            showsPreview: true, capturesCamera: true, selectedCameraID: "razer",
            isRecording: false, isBusy: true
        ))
    }

    func testInlinePreviewStartsTheSelectedCameraAndStopsWhenHidden() async {
        let sessions = FakeCameraPreviewSessionFactory()
        let preview = InlineCameraPreviewController(makeSessionController: sessions.make)

        await preview.show(cameraID: "razer")

        XCTAssertTrue(preview.isPreviewOpen)
        XCTAssertEqual(preview.model?.state, .running)
        XCTAssertEqual(sessions.made.map(\.startedCameraIDs), [["razer"]])

        await preview.hide()

        XCTAssertFalse(preview.isPreviewOpen)
        XCTAssertNil(preview.model)
        XCTAssertEqual(sessions.made.first?.stopCallCount, 1)
    }

    func testInlinePreviewSwitchesCamerasByStoppingTheOldSessionFirst() async {
        let sessions = FakeCameraPreviewSessionFactory()
        let preview = InlineCameraPreviewController(makeSessionController: sessions.make)

        await preview.show(cameraID: "razer")
        await preview.show(cameraID: "facetime")

        XCTAssertEqual(sessions.made.count, 2)
        XCTAssertEqual(sessions.made[0].stopCallCount, 1)
        XCTAssertEqual(sessions.made[1].startedCameraIDs, ["facetime"])
        XCTAssertEqual(preview.model?.cameraID, "facetime")
        XCTAssertEqual(preview.model?.state, .running)
    }

    func testInlinePreviewIgnoresShowingTheCameraItIsAlreadyShowing() async {
        let sessions = FakeCameraPreviewSessionFactory()
        let preview = InlineCameraPreviewController(makeSessionController: sessions.make)

        await preview.show(cameraID: "razer")
        await preview.show(cameraID: "razer")

        XCTAssertEqual(sessions.made.count, 1)
        XCTAssertEqual(sessions.made[0].stopCallCount, 0)
    }

    func testHidingAClosedInlinePreviewDoesNothing() async {
        let sessions = FakeCameraPreviewSessionFactory()
        let preview = InlineCameraPreviewController(makeSessionController: sessions.make)

        await preview.hide()

        XCTAssertFalse(preview.isPreviewOpen)
        XCTAssertTrue(sessions.made.isEmpty)
    }

    func testPreviewButtonRequiresAnIdleSelectedCamera() {
        XCTAssertFalse(cameraPreviewButtonIsDisabled(
            hasSelectedCamera: true,
            isRecording: false,
            isBusy: false
        ))
        XCTAssertTrue(cameraPreviewButtonIsDisabled(
            hasSelectedCamera: false,
            isRecording: false,
            isBusy: false
        ))
        XCTAssertTrue(cameraPreviewButtonIsDisabled(
            hasSelectedCamera: true,
            isRecording: true,
            isBusy: false
        ))
        XCTAssertTrue(cameraPreviewButtonIsDisabled(
            hasSelectedCamera: true,
            isRecording: false,
            isBusy: true
        ))
    }

    func testPreviewStartsAndStopsTheSelectedCameraSession() async {
        let controller = FakeCameraPreviewSessionController()
        let model = CameraPreviewModel(cameraID: "razer", controller: controller)

        await model.start()

        XCTAssertEqual(controller.startedCameraIDs, ["razer"])
        XCTAssertEqual(model.state, .running)

        await model.stop()

        XCTAssertEqual(controller.stopCallCount, 1)
        XCTAssertEqual(model.state, .idle)
    }

    func testPreviewReportsCameraStartupErrors() async {
        let controller = FakeCameraPreviewSessionController()
        controller.startError = RecordItError.message("Camera unavailable")
        let model = CameraPreviewModel(cameraID: "missing", controller: controller)

        await model.start()

        XCTAssertEqual(model.state, .failed("Camera unavailable"))
    }

    func testPreviewRestoresFocusAndFinishesTheLatestChangeBeforeRecordingCanStart() async throws {
        let suite = "RecordIt.CameraPreviewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = RecordingPreferences(defaults: defaults)
        preferences.setCameraFocus(.manual(180), for: "razer")
        let controller = FakeCameraPreviewSessionController()
        controller.focusState = CameraFocusState(isAutomatic: true, position: 118, range: 1...450)
        let model = CameraPreviewModel(cameraID: "razer", preferences: preferences, controller: controller)

        await model.start()
        XCTAssertEqual(model.focus?.setting, .manual(180))

        model.setFocus(.set(.manual(200)))
        model.setFocus(.set(.manual(210)))
        XCTAssertEqual(model.pendingFocus, .set(.manual(210)))
        await model.stop()

        XCTAssertEqual(controller.focusSettings, [.manual(180), .manual(210)])
        XCTAssertEqual(controller.focusAtStop, .manual(210))
        XCTAssertEqual(preferences.cameraFocus(for: "razer"), .manual(210))
        XCTAssertNil(model.pendingFocus)
    }

    func testRecordingSnapshotsTheLiveFocusBeforeStoppingThePreview() async throws {
        let suite = "RecordIt.CameraPreviewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = RecordingPreferences(defaults: defaults)
        preferences.setLocksFocusWhenRecording(true, cameraID: "razer")
        let controller = FakeCameraPreviewSessionController()
        controller.focusState = CameraFocusState(isAutomatic: true, position: 118, range: 1...450)
        let preview = InlineCameraPreviewController(preferences: preferences, makeSessionController: { controller })
        let openingTime = ContinuousClock.now
        await preview.show(cameraID: "razer")
        controller.focusState = CameraFocusState(isAutomatic: true, position: 139, range: 1...450)
        controller.stopClearsFocus = true

        let snapshot = await preview.prepareForRecording(cameraID: "razer")

        XCTAssertEqual(snapshot?.cameraID, "razer")
        XCTAssertEqual(snapshot?.position, 139)
        XCTAssertGreaterThanOrEqual(openingTime.duration(to: .now), .seconds(KiyoFocusControls.autofocusSettlingTime))
        XCTAssertNil(preview.model)
        XCTAssertEqual(controller.stopCallCount, 1)
        XCTAssertNil(preferences.cameraFocus(for: "razer"))
    }

    func testRetryDoesNotReopenAPreviewAlreadyReleasedForRecording() async throws {
        let controller = FakeCameraPreviewSessionController()
        controller.startError = RecordItError.message("Camera unavailable")
        let preview = InlineCameraPreviewController(makeSessionController: { controller })
        await preview.show(cameraID: "razer")
        let failedModel = try XCTUnwrap(preview.model)
        _ = await preview.prepareForRecording(cameraID: "razer")
        controller.startError = nil

        await preview.retry(failedModel)

        XCTAssertEqual(controller.startedCameraIDs, ["razer"])
        XCTAssertNil(preview.model)
    }

    func testPreviewCanKeepRunningWhenRestoringFocusFails() async throws {
        let suite = "RecordIt.CameraPreviewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = RecordingPreferences(defaults: defaults)
        preferences.setCameraFocus(.manual(180), for: "razer")
        let controller = FakeCameraPreviewSessionController()
        controller.focusState = CameraFocusState(isAutomatic: true, position: 118, range: 1...450)
        controller.focusWriteError = RecordItError.message("Focus unavailable")
        let model = CameraPreviewModel(cameraID: "razer", preferences: preferences, controller: controller)

        await model.start()

        XCTAssertEqual(model.state, .running)
        XCTAssertEqual(model.focus?.setting, .automatic)
        XCTAssertNotNil(model.focusError)
        XCTAssertEqual(preferences.cameraFocus(for: "razer"), .manual(180))
    }
}

@MainActor
private final class FakeCameraPreviewSessionFactory {
    private(set) var made: [FakeCameraPreviewSessionController] = []

    func make() -> any CameraPreviewSessionControlling {
        let controller = FakeCameraPreviewSessionController()
        made.append(controller)
        return controller
    }
}

private final class FakeCameraPreviewSessionController: CameraPreviewSessionControlling {
    let previewLayer = AVCaptureVideoPreviewLayer()
    var startedCameraIDs: [String] = []
    var stopCallCount = 0
    var startError: Error?
    var focusState: CameraFocusState?
    var focusWriteError: Error?
    var focusSettings: [CameraFocusSetting] = []
    var focusAtStop: CameraFocusSetting?
    var stopClearsFocus = false

    func start(cameraID: String) async throws {
        startedCameraIDs.append(cameraID)
        if let startError { throw startError }
    }

    func stop() async {
        stopCallCount += 1
        focusAtStop = focusState?.setting
        if stopClearsFocus { focusState = nil }
    }

    func focus(cameraID: String, adjustment: CameraFocusAdjustment?) async throws -> CameraFocusState? {
        if let adjustment, let current = focusState {
            let setting: CameraFocusSetting
            switch adjustment {
            case .set(let requested): setting = requested
            case .lockCurrent: setting = .manual(current.position)
            }
            focusSettings.append(setting)
            if let focusWriteError { throw focusWriteError }
            switch setting {
            case .automatic:
                focusState = CameraFocusState(isAutomatic: true, position: current.position, range: current.range)
            case .manual(let position):
                focusState = CameraFocusState(isAutomatic: false, position: position, range: current.range)
            }
        }
        return focusState
    }
}
