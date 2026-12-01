import Foundation
import XCTest
@testable import RecordItApp

@MainActor
final class TerminationSignalTests: XCTestCase {
    /// kill.sh, restart.sh and `record-it stop` send SIGTERM. Its default
    /// action ends the process on the spot, so a running take never reaches
    /// the quit path that finishes its files.
    func testSIGTERMIsHandedToTheQuitPathInsteadOfEndingTheProcess() async {
        defer { signal(SIGTERM, SIG_DFL) }
        let quitRequested = expectation(description: "SIGTERM handed to the quit path")
        let bridge = TerminationSignalBridge { quitRequested.fulfill() }

        kill(getpid(), SIGTERM)

        await fulfillment(of: [quitRequested], timeout: 5)
        withExtendedLifetime(bridge) {}
    }

    /// Child processes inherit an ignored SIGTERM, and a shell can't trap a
    /// signal it was started with ignored, so the bridge must not leave it that way.
    func testReleasingTheBridgeRestoresTheDefaultSIGTERMAction() {
        defer { signal(SIGTERM, SIG_DFL) }
        let before = sigtermHandlerAddress()

        var bridge: TerminationSignalBridge? = TerminationSignalBridge {}
        XCTAssertEqual(sigtermHandlerAddress(), unsafeBitCast(SIG_IGN, to: Int.self))
        withExtendedLifetime(bridge) {}
        bridge = nil

        XCTAssertEqual(sigtermHandlerAddress(), before)
    }

    private func sigtermHandlerAddress() -> Int {
        var action = sigaction()
        sigaction(SIGTERM, nil, &action)
        return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
    }
}
