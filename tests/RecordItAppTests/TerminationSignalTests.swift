import Foundation
import XCTest
@testable import RecordItApp

@MainActor
final class TerminationSignalTests: XCTestCase {
    /// kill.sh, restart.sh and `record-it stop` send SIGTERM. Its default
    /// action ends the process on the spot, so a running take never reaches
    /// the quit path that finishes its files.
    func testSIGTERMIsHandedToTheQuitPathInsteadOfEndingTheProcess() async {
        let quitRequested = expectation(description: "SIGTERM handed to the quit path")
        let bridge = TerminationSignalBridge { quitRequested.fulfill() }

        kill(getpid(), SIGTERM)

        await fulfillment(of: [quitRequested], timeout: 5)
        withExtendedLifetime(bridge) {}
        signal(SIGTERM, SIG_DFL)
    }
}
