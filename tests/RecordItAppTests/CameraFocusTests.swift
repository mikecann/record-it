import XCTest
@testable import RecordItApp

final class CameraFocusTests: XCTestCase {
    func testLockUsesTheLiveAutofocusPositionBeforeFirmwareMovesTheLens() throws {
        let camera = FakeFocusCamera()
        camera.position = 139
        camera.positionAfterDisablingAutofocus = 80

        let result = try camera.controls.adjust(.lockCurrent)

        XCTAssertEqual(result.setting, .manual(139))
        XCTAssertEqual(camera.writes, [
            .init(control: .autofocus, value: 0),
            .init(control: .position, value: 139)
        ])
    }

    func testLockLeavesTheLensAloneWhenDisablingAutofocusAlreadyHoldsItsPosition() throws {
        let camera = FakeFocusCamera()
        XCTAssertEqual(try camera.controls.adjust(.lockCurrent).setting, .manual(118))
        XCTAssertEqual(camera.writes, [.init(control: .autofocus, value: 0)])
    }

    func testLockRestoresAutofocusIfTheCameraRejectsThePosition() {
        let camera = FakeFocusCamera()
        camera.positionAfterDisablingAutofocus = 80
        camera.acceptsPositionWrites = false

        XCTAssertThrowsError(try camera.controls.adjust(.lockCurrent))
        XCTAssertEqual(camera.autofocus, 1)
    }

    func testAutofocusRestorationDoesNotDependOnReadingLensPosition() throws {
        let camera = FakeFocusCamera()
        camera.autofocus = 0
        camera.canReadPosition = false
        try camera.controls.restoreAutofocus()
        XCTAssertEqual(camera.autofocus, 1)
    }

    func testHiddenPreviewAllowsAutofocusToRunBeforeReadingThePosition() throws {
        let camera = FakeFocusCamera()
        camera.autofocus = 0
        let result = try CameraRecordingFocus.lockedAutofocus(nil).apply(using: camera.controls) {
            XCTAssertEqual(camera.autofocus, 1)
            camera.position = 139
        }
        XCTAssertEqual(result.setting, .manual(139))
    }

    func testRecordingWithPreviewPositionDoesNotWaitForAutofocusAgain() throws {
        let camera = FakeFocusCamera()
        let result = try CameraRecordingFocus.lockedAutofocus(139).apply(using: camera.controls) {
            XCTFail("The preview already established focus")
        }
        XCTAssertEqual(result.setting, .manual(139))
        XCTAssertEqual(try camera.controls.apply(.automatic).setting, .automatic)
    }

    func testRecordingFocusUsesSnapshotAndManualFocusTakesPrecedence() throws {
        let suite = "RecordIt.CameraFocusTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = RecordingPreferences(defaults: defaults)
        XCTAssertNil(preferences.cameraFocusForRecording(cameraID: "kiyo", previewPosition: nil))
        preferences.setLocksFocusWhenRecording(true, cameraID: "kiyo")
        preferences.setCameraFocus(.automatic, for: "kiyo")
        let reloaded = RecordingPreferences(defaults: defaults)
        XCTAssertTrue(reloaded.locksFocusWhenRecording(cameraID: "kiyo"))
        XCTAssertFalse(reloaded.locksFocusWhenRecording(cameraID: "other"))
        XCTAssertEqual(reloaded.cameraFocusForRecording(cameraID: "kiyo", previewPosition: 139), .lockedAutofocus(139))
        XCTAssertEqual(reloaded.cameraFocusForRecording(cameraID: "kiyo", previewPosition: nil), .lockedAutofocus(nil))
        reloaded.setCameraFocus(.manual(118), for: "kiyo")
        XCTAssertEqual(reloaded.cameraFocusForRecording(cameraID: "kiyo", previewPosition: 139), .saved(.manual(118)))
    }

    func testTurningRecordingLockOffDoesNotCreateAPermanentFocusOverride() throws {
        let suite = "RecordIt.CameraFocusTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = RecordingPreferences(defaults: defaults)
        preferences.setLocksFocusWhenRecording(true, cameraID: "kiyo")
        XCTAssertEqual(preferences.cameraFocusForPreview(cameraID: "kiyo"), .automatic)
        preferences.setLocksFocusWhenRecording(false, cameraID: "kiyo")

        XCTAssertNil(preferences.cameraFocus(for: "kiyo"))
        XCTAssertNil(preferences.cameraFocusForPreview(cameraID: "kiyo"))
        XCTAssertNil(preferences.cameraFocusForRecording(cameraID: "kiyo", previewPosition: nil))
    }

    func testUSBAddressIdentifiesOnlyTheSelectedKiyoProUltra() {
        XCTAssertEqual(KiyoCameraAddress(cameraID: "0x221330015320e08")?.locationID, 0x02213300)
        XCTAssertEqual(KiyoCameraAddress(cameraID: "0x1410000015320E08")?.locationID, 0x14100000)
        XCTAssertNil(KiyoCameraAddress(cameraID: "0x221330015320e05"))
        XCTAssertNil(KiyoCameraAddress(cameraID: "0x2213300046d085e"))
        XCTAssertNil(KiyoCameraAddress(cameraID: "0x15320e08"))
        XCTAssertNil(KiyoCameraAddress(cameraID: "6C707041-05AC-0011-0009-000000000001"))
    }

    func testManualFocusTurnsOffAutofocusBeforeMovingTheLens() throws {
        let camera = FakeFocusCamera()
        let result = try camera.controls.apply(.manual(180))
        XCTAssertEqual(camera.writes, [
            .init(control: .autofocus, value: 0),
            .init(control: .position, value: 180)
        ])
        XCTAssertEqual(result.setting, .manual(180))
        XCTAssertEqual(result.range, 1...450)
    }

    func testAutofocusLeavesTheManualPositionAlone() throws {
        let camera = FakeFocusCamera()
        camera.autofocus = 0

        let result = try camera.controls.apply(.automatic)

        XCTAssertEqual(camera.writes, [.init(control: .autofocus, value: 1)])
        XCTAssertEqual(result.setting, .automatic)
        XCTAssertEqual(result.position, 118)
    }

    func testReapplyingFocusKeepsTheLensWithinTheCameraRange() throws {
        let camera = FakeFocusCamera()
        camera.autofocus = 0

        let result = try camera.controls.apply(.manual(900))
        XCTAssertEqual(result.setting, .manual(450))
        _ = try camera.controls.apply(.manual(450))

        XCTAssertEqual(camera.writes, [.init(control: .position, value: 450)])
    }

    func testAWriteIgnoredByTheCameraIsReportedAsFailure() {
        let camera = FakeFocusCamera()
        camera.acceptsFocusWrites = false

        XCTAssertThrowsError(try camera.controls.apply(.manual(180)))
        XCTAssertEqual(camera.writes, [.init(control: .autofocus, value: 0)])
    }

    func testFocusPreferencesAreSavedIndependentlyForEachCamera() throws {
        let suite = "RecordIt.CameraFocusTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = RecordingPreferences(defaults: defaults)
        XCTAssertNil(preferences.cameraFocus(for: "kiyo"))
        preferences.setCameraFocus(.manual(180), for: "kiyo")
        preferences.setCameraFocus(.automatic, for: "other")

        let reloaded = RecordingPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.cameraFocus(for: "kiyo"), .manual(180))
        XCTAssertEqual(reloaded.cameraFocus(for: "other"), .automatic)
        XCTAssertNil(reloaded.cameraFocus(for: "unsaved"))
    }
}

private final class FakeFocusCamera {
    struct Write: Equatable {
        var control: KiyoFocusControls.Control
        var value: Int
    }

    var autofocus = 1
    var position = 118
    var positionAfterDisablingAutofocus: Int?
    var acceptsFocusWrites = true
    var acceptsPositionWrites = true
    var canReadPosition = true
    var writes: [Write] = []

    var controls: KiyoFocusControls {
        KiyoFocusControls { control, request in
            switch (control, request) {
            case (.autofocus, .current): return self.autofocus
            case (.position, .current):
                if !self.canReadPosition { throw CocoaError(.featureUnsupported) }
                return self.position
            case (.position, .minimum): return 1
            case (.position, .maximum): return 450
            default: throw CocoaError(.featureUnsupported)
            }
        } write: { control, value in
            self.writes.append(Write(control: control, value: value))
            guard self.acceptsFocusWrites else { return }
            switch control {
            case .autofocus:
                self.autofocus = value
                if value == 0, let position = self.positionAfterDisablingAutofocus {
                    self.position = position
                }
            case .position:
                XCTAssertEqual(self.autofocus, 0)
                if self.acceptsPositionWrites { self.position = value }
            }
        }
    }
}
