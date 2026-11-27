import Foundation
import IOKit
import IOUSBHost

enum CameraFocusSetting: Equatable, Sendable {
    case automatic
    case manual(Int)

    var isAutomatic: Bool { self == .automatic }
}

enum CameraFocusAdjustment: Equatable, Sendable {
    case set(CameraFocusSetting)
    case lockCurrent

    var isAutomatic: Bool { self == .set(.automatic) }
}

enum CameraRecordingFocus: Equatable, Sendable {
    case saved(CameraFocusSetting)
    case lockedAutofocus(Int?)

    func apply(using controls: KiyoFocusControls, waitForAutofocus: () -> Void) throws -> CameraFocusState {
        switch self {
        case .saved(let setting):
            return try controls.apply(setting)
        case .lockedAutofocus(let position?):
            return try controls.apply(.manual(position))
        case .lockedAutofocus(nil):
            _ = try controls.apply(.automatic)
            waitForAutofocus()
            return try controls.adjust(.lockCurrent)
        }
    }
}

struct CameraAutofocusSnapshot {
    let cameraID: String
    let position: Int
}

struct CameraFocusState: Equatable, Sendable {
    let isAutomatic: Bool
    let position: Int
    let range: ClosedRange<Int>

    var setting: CameraFocusSetting { isAutomatic ? .automatic : .manual(position) }
}

struct KiyoCameraAddress {
    static let vendorID: UInt16 = 0x1532
    static let productID: UInt16 = 0x0e08
    let locationID: UInt32

    init?(cameraID: String) {
        // macOS uses location, vendor and product in the capture ID of this UVC camera.
        guard cameraID.hasPrefix("0x"),
              let id = UInt64(cameraID.dropFirst(2), radix: 16),
              UInt16(truncatingIfNeeded: id >> 16) == Self.vendorID,
              UInt16(truncatingIfNeeded: id) == Self.productID,
              id >> 32 != 0 else { return nil }
        locationID = UInt32(id >> 32)
    }
}

struct KiyoFocusControls {
    static let autofocusSettlingTime = 0.6

    // Standard UVC Camera Terminal controls. The Pro Ultra exposes terminal 1
    // on VideoControl interface 0. See https://github.com/f0ns/kiyo-control.
    enum Control: UInt8 {
        case autofocus = 0x08
        case position = 0x06

        var byteCount: Int { self == .autofocus ? 1 : 2 }
    }

    enum ReadRequest: UInt8 {
        case current = 0x81
        case minimum = 0x82
        case maximum = 0x83
    }

    let read: (Control, ReadRequest) throws -> Int
    let write: (Control, Int) throws -> Void

    func state() throws -> CameraFocusState {
        let minimum = try read(.position, .minimum)
        let maximum = try read(.position, .maximum)
        let autofocus = try read(.autofocus, .current)
        let position = try read(.position, .current)
        guard maximum > minimum, (0...1).contains(autofocus), (minimum...maximum).contains(position) else {
            throw RecordItError.message("The camera reported an invalid focus setting.")
        }
        return CameraFocusState(isAutomatic: autofocus == 1, position: position, range: minimum...maximum)
    }

    func apply(_ setting: CameraFocusSetting) throws -> CameraFocusState {
        try adjust(.set(setting))
    }

    func restoreAutofocus() throws {
        guard try read(.autofocus, .current) != 1 else { return }
        try setAutofocus(true)
    }

    func adjust(_ adjustment: CameraFocusAdjustment) throws -> CameraFocusState {
        let current = try state()
        switch adjustment {
        case .set(let setting): return try apply(setting, from: current)
        case .lockCurrent:
            do {
                return try apply(.manual(current.position), from: current)
            } catch {
                if current.isAutomatic { try? restoreAutofocus() }
                throw error
            }
        }
    }

    private func apply(_ setting: CameraFocusSetting, from current: CameraFocusState) throws -> CameraFocusState {
        switch setting {
        case .automatic:
            guard !current.isAutomatic else { return current }
            try setAutofocus(true)
            return CameraFocusState(isAutomatic: true, position: current.position, range: current.range)
        case .manual(let requestedPosition):
            let position = min(current.range.upperBound, max(current.range.lowerBound, requestedPosition))
            if current.isAutomatic {
                try setAutofocus(false)
            }
            let positionAfterSwitch = current.isAutomatic ? try read(.position, .current) : current.position
            if positionAfterSwitch != position {
                try write(.position, position)
                guard try read(.position, .current) == position else { throw rejectedSetting }
            }
            return CameraFocusState(isAutomatic: false, position: position, range: current.range)
        }
    }

    private func setAutofocus(_ enabled: Bool) throws {
        let value = enabled ? 1 : 0
        try write(.autofocus, value)
        guard try read(.autofocus, .current) == value else { throw rejectedSetting }
    }

    static func open(cameraID: String) throws -> KiyoFocusControls? {
        guard let address = KiyoCameraAddress(cameraID: cameraID) else { return nil }
        let usb = try KiyoFocusUSBDevice(address: address)
        return KiyoFocusControls(read: usb.read, write: usb.write)
    }

    private var rejectedSetting: RecordItError {
        RecordItError.message("The camera did not accept the focus setting.")
    }
}

private final class KiyoFocusUSBDevice {
    let device: IOUSBHostDevice

    init(address: KiyoCameraAddress) throws {
        let matching = [
            kIOProviderClassKey: "IOUSBHostDevice",
            kIOPropertyMatchKey: [
                "locationID": address.locationID,
                "idVendor": KiyoCameraAddress.vendorID,
                "idProduct": KiyoCameraAddress.productID
            ] as [String: Any]
        ] as CFDictionary
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else {
            throw RecordItError.message("The Razer Kiyo Pro Ultra could not be found over USB.")
        }
        defer { IOObjectRelease(service) }
        device = try IOUSBHostDevice(__ioService: service, options: [], queue: nil, interestHandler: nil)
    }

    deinit { device.destroy() }

    func read(_ control: KiyoFocusControls.Control, _ request: KiyoFocusControls.ReadRequest) throws -> Int {
        let buffer = try transfer(control, request: request.rawValue, direction: 0xa1)
        let bytes = buffer.bytes.assumingMemoryBound(to: UInt8.self)
        return control.byteCount == 1 ? Int(bytes[0]) : Int(bytes[0]) | (Int(bytes[1]) << 8)
    }

    func write(_ control: KiyoFocusControls.Control, _ value: Int) throws {
        var bytes = [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]
        _ = try bytes.withUnsafeMutableBytes {
            try transfer(control, request: 0x01, direction: 0x21, bytes: $0.baseAddress)
        }
    }

    private func transfer(
        _ control: KiyoFocusControls.Control,
        request: UInt8,
        direction: UInt8,
        bytes: UnsafeRawPointer? = nil
    ) throws -> NSMutableData {
        guard let buffer = NSMutableData(length: control.byteCount) else { throw CocoaError(.fileWriteUnknown) }
        if let bytes { buffer.replaceBytes(in: NSRange(location: 0, length: control.byteCount), withBytes: bytes) }
        var requestPacket = IOUSBDeviceRequest()
        requestPacket.bmRequestType = direction
        requestPacket.bRequest = request
        requestPacket.wValue = UInt16(control.rawValue) << 8
        requestPacket.wIndex = 0x0100
        requestPacket.wLength = UInt16(control.byteCount)
        var transferred = 0
        try device.__send(requestPacket, data: buffer, bytesTransferred: &transferred, completionTimeout: 1)
        guard transferred == control.byteCount else {
            throw RecordItError.message("The camera returned an incomplete focus response.")
        }
        return buffer
    }
}
