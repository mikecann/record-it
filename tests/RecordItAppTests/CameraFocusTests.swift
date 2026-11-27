import XCTest
@testable import RecordItApp

final class CameraFocusTests: XCTestCase {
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
    var acceptsFocusWrites = true
    var writes: [Write] = []

    var controls: KiyoFocusControls {
        KiyoFocusControls { control, request in
            switch (control, request) {
            case (.autofocus, .current): self.autofocus
            case (.position, .current): self.position
            case (.position, .minimum): 1
            case (.position, .maximum): 450
            default: throw CocoaError(.featureUnsupported)
            }
        } write: { control, value in
            self.writes.append(Write(control: control, value: value))
            guard self.acceptsFocusWrites else { return }
            switch control {
            case .autofocus: self.autofocus = value
            case .position:
                XCTAssertEqual(self.autofocus, 0)
                self.position = value
            }
        }
    }
}
