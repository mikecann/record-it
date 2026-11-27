import Combine
import Foundation

final class RecordingPreferences: ObservableObject {
    private enum Key {
        static let recordingMode = "recordingMode"
        static let openFinderAfterRecording = "openFinderAfterRecording"
        static let selectedEncoderID = "selectedEncoderID"
        static let rateControl = "rateControl"
        static let bitRateMbps = "bitRateMbps"
        static let maximumBitRateMbps = "maximumBitRateMbps"
        static let qualityParameter = "qualityParameter"
        static let screenQuality = "screenQuality"
        static let cameraDelayMilliseconds = "cameraDelayMilliseconds"
        static let showsCameraPreview = "showsCameraPreview"
        static let cameraFocus = "cameraFocus"
        static let focusLockCameraIDs = "focusLockCameraIDs"
    }

    private static let automaticFocusValue = -1
    private let defaults: UserDefaults

    @Published private var focusLockCameraIDs: Set<String> {
        didSet { defaults.set(focusLockCameraIDs.sorted(), forKey: Key.focusLockCameraIDs) }
    }

    @Published var recordingMode: RecordingMode {
        didSet { defaults.set(recordingMode.rawValue, forKey: Key.recordingMode) }
    }

    @Published var openFinderAfterRecording: Bool {
        didSet {
            defaults.set(openFinderAfterRecording, forKey: Key.openFinderAfterRecording)
        }
    }

    /// Whether the live camera preview shows beside the settings when idle.
    /// Hide Preview turns it off until Preview is clicked again.
    @Published var showsCameraPreview: Bool {
        didSet { defaults.set(showsCameraPreview, forKey: Key.showsCameraPreview) }
    }

    @Published var selectedEncoderID: String {
        didSet { defaults.set(selectedEncoderID, forKey: Key.selectedEncoderID) }
    }

    @Published var rateControl: RateControlMode {
        didSet { defaults.set(rateControl.rawValue, forKey: Key.rateControl) }
    }

    @Published var bitRateMbps: Int {
        didSet {
            let clampedValue = min(500, max(1, bitRateMbps))
            if bitRateMbps != clampedValue {
                bitRateMbps = clampedValue
            }
            defaults.set(clampedValue, forKey: Key.bitRateMbps)
        }
    }

    @Published var maximumBitRateMbps: Int {
        didSet {
            let clampedValue = min(500, max(1, maximumBitRateMbps))
            if maximumBitRateMbps != clampedValue {
                maximumBitRateMbps = clampedValue
            }
            defaults.set(clampedValue, forKey: Key.maximumBitRateMbps)
        }
    }

    @Published var qualityParameter: Int {
        didSet {
            let clampedValue = min(51, max(0, qualityParameter))
            if qualityParameter != clampedValue {
                qualityParameter = clampedValue
            }
            defaults.set(clampedValue, forKey: Key.qualityParameter)
        }
    }

    @Published var screenQuality: ScreenQuality {
        didSet { defaults.set(screenQuality.rawValue, forKey: Key.screenQuality) }
    }

    /// How far the camera's picture runs behind its microphone. Camera
    /// recordings place each frame this much earlier, so lips match the
    /// voice. A clap test measured 75 ms on the Razer Kiyo Pro Ultra with
    /// the Yeti, hence the 80 ms default.
    @Published var cameraDelayMilliseconds: Int {
        didSet {
            let clampedValue = min(500, max(0, cameraDelayMilliseconds))
            if cameraDelayMilliseconds != clampedValue {
                cameraDelayMilliseconds = clampedValue
            }
            defaults.set(clampedValue, forKey: Key.cameraDelayMilliseconds)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        focusLockCameraIDs = Set(defaults.stringArray(forKey: Key.focusLockCameraIDs) ?? [])
        recordingMode = defaults.string(forKey: Key.recordingMode)
            .flatMap(RecordingMode.init(rawValue:)) ?? .both
        selectedEncoderID = defaults.string(forKey: Key.selectedEncoderID) ?? ""
        rateControl = defaults.string(forKey: Key.rateControl)
            .flatMap(RateControlMode.init(rawValue:)) ?? .vbr
        bitRateMbps = defaults.object(forKey: Key.bitRateMbps) == nil
            ? 60
            : min(500, max(1, defaults.integer(forKey: Key.bitRateMbps)))
        maximumBitRateMbps = defaults.object(forKey: Key.maximumBitRateMbps) == nil
            ? 80
            : min(500, max(1, defaults.integer(forKey: Key.maximumBitRateMbps)))
        qualityParameter = defaults.object(forKey: Key.qualityParameter) == nil
            ? 20
            : min(51, max(0, defaults.integer(forKey: Key.qualityParameter)))
        screenQuality = defaults.string(forKey: Key.screenQuality)
            .flatMap(ScreenQuality.init(rawValue:)) ?? .editMaster
        cameraDelayMilliseconds = defaults.object(forKey: Key.cameraDelayMilliseconds) == nil
            ? 80
            : min(500, max(0, defaults.integer(forKey: Key.cameraDelayMilliseconds)))
        showsCameraPreview = defaults.object(forKey: Key.showsCameraPreview) == nil
            ? true
            : defaults.bool(forKey: Key.showsCameraPreview)
        if defaults.object(forKey: Key.openFinderAfterRecording) == nil {
            openFinderAfterRecording = true
        } else {
            openFinderAfterRecording = defaults.bool(forKey: Key.openFinderAfterRecording)
        }
    }

    func cameraFocus(for cameraID: String) -> CameraFocusSetting? {
        guard let value = defaults.dictionary(forKey: Key.cameraFocus)?[cameraID] as? Int else { return nil }
        return value == Self.automaticFocusValue ? .automatic : .manual(value)
    }

    func setCameraFocus(_ setting: CameraFocusSetting, for cameraID: String) {
        let value: Int
        switch setting {
        case .automatic: value = Self.automaticFocusValue
        case .manual(let position): value = position
        }
        var settings = defaults.dictionary(forKey: Key.cameraFocus) ?? [:]
        settings[cameraID] = value
        defaults.set(settings, forKey: Key.cameraFocus)
    }

    func locksFocusWhenRecording(cameraID: String) -> Bool {
        focusLockCameraIDs.contains(cameraID)
    }

    func setLocksFocusWhenRecording(_ locksFocus: Bool, cameraID: String) {
        if locksFocus {
            focusLockCameraIDs.insert(cameraID)
        } else {
            focusLockCameraIDs.remove(cameraID)
        }
    }

    func cameraFocusForPreview(cameraID: String) -> CameraFocusSetting? {
        cameraFocus(for: cameraID) ?? (locksFocusWhenRecording(cameraID: cameraID) ? .automatic : nil)
    }

    func cameraFocusForRecording(cameraID: String, previewPosition: Int?) -> CameraRecordingFocus? {
        let saved = cameraFocus(for: cameraID)
        if locksFocusWhenRecording(cameraID: cameraID), saved?.isAutomatic != false {
            return .lockedAutofocus(previewPosition)
        }
        return saved.map(CameraRecordingFocus.saved)
    }

    func reconcileEncoderSelection(in encoders: [HardwareVideoEncoder]) {
        guard let encoder = preferredHardwareVideoEncoder(in: encoders, savedID: selectedEncoderID) else {
            selectedEncoderID = ""
            return
        }

        if selectedEncoderID != encoder.id {
            selectedEncoderID = encoder.id
        }
        if let supportedMode = preferredRateControl(
            savedMode: rateControl,
            supportedModes: encoder.supportedRateControls
        ), rateControl != supportedMode {
            rateControl = supportedMode
        }
        if maximumBitRateMbps < bitRateMbps {
            maximumBitRateMbps = bitRateMbps
        }
    }
}
