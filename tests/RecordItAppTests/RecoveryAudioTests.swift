import Foundation
import XCTest
@testable import RecordItApp

final class RecoveryAudioTests: XCTestCase {
    func testRecoveryAudioUsesAnAppManagedTemporarySpool() {
        let home = URL(fileURLWithPath: "/Users/m5-mike", isDirectory: true)

        XCTAssertEqual(
            recoveryAudioDirectory(homeDirectory: home),
            home.appendingPathComponent(
                "Library/Application Support/Record It/Recovery Audio",
                isDirectory: true
            )
        )
    }

    func testRecoveryAudioFileKeepsTheTakeNameAndUsesLosslessCAF() {
        let directory = URL(fileURLWithPath: "/recovery", isDirectory: true)

        XCTAssertEqual(
            recoveryAudioURL(baseName: "2026-08-19_123343", directory: directory),
            directory.appendingPathComponent("2026-08-19_123343-backup-audio.caf")
        )
    }

    func testBuiltInMacBookMicrophoneIsPreferredAsASeparateBackup() {
        let devices = [
            CaptureAudioDevice(id: "yeti", name: "Yeti Stereo Microphone"),
            CaptureAudioDevice(id: "camera", name: "Razer Kiyo Pro Ultra"),
            CaptureAudioDevice(id: "builtin", name: "MacBook Pro Microphone")
        ]

        XCTAssertEqual(
            preferredRecoveryAudioDevice(primaryID: "yeti", in: devices)?.id,
            "builtin"
        )
    }

    func testPrimaryMicrophoneCannotAlsoBeTheBackup() {
        let devices = [
            CaptureAudioDevice(id: "builtin", name: "MacBook Pro Microphone")
        ]

        XCTAssertNil(preferredRecoveryAudioDevice(primaryID: "builtin", in: devices))
    }

    func testCleanupOnlyRemovesFinalizedRecoveryAudioOlderThanRetention() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("record-it-recovery-tests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }

        let oldCAF = directory.appendingPathComponent("old-backup-audio.caf")
        let recentCAF = directory.appendingPathComponent("recent-backup-audio.caf")
        let unrelatedFile = directory.appendingPathComponent("keep.txt")
        XCTAssertTrue(fileManager.createFile(atPath: oldCAF.path, contents: Data()))
        XCTAssertTrue(fileManager.createFile(atPath: recentCAF.path, contents: Data()))
        XCTAssertTrue(fileManager.createFile(atPath: unrelatedFile.path, contents: Data()))

        let now = Date(timeIntervalSince1970: 2_000_000)
        try fileManager.setAttributes(
            [.modificationDate: now.addingTimeInterval(-15 * 24 * 60 * 60)],
            ofItemAtPath: oldCAF.path
        )
        try fileManager.setAttributes(
            [.modificationDate: now.addingTimeInterval(-13 * 24 * 60 * 60)],
            ofItemAtPath: recentCAF.path
        )

        try cleanupExpiredRecoveryAudio(
            in: directory,
            now: now,
            retention: 14 * 24 * 60 * 60,
            fileManager: fileManager
        )

        XCTAssertFalse(fileManager.fileExists(atPath: oldCAF.path))
        XCTAssertTrue(fileManager.fileExists(atPath: recentCAF.path))
        XCTAssertTrue(fileManager.fileExists(atPath: unrelatedFile.path))
    }

    func testUnexpectedRecoveryHelperExitIsReportedAsAFailure() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("record-it-helper-tests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }

        let helper = directory.appendingPathComponent("fake-recovery-helper")
        let script = """
        #!/bin/sh
        touch "$2"
        touch "$4"
        sleep 1
        echo "simulated recovery helper crash" >&2
        exit 1
        """
        try Data(script.utf8).write(to: helper)
        try fileManager.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: helper.path
        )

        let failure = expectation(description: "unexpected helper exit")
        let recording = RecoveryAudioRecording(
            device: CaptureAudioDevice(id: "backup", name: "Backup Mic"),
            outputURL: directory.appendingPathComponent("take-backup-audio.caf"),
            helperURL: helper
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("simulated recovery helper crash"))
            XCTAssertTrue(error.localizedDescription.contains("The main recording is unaffected."))
            failure.fulfill()
        }

        try await recording.start()
        await fulfillment(of: [failure], timeout: 3)
        try await recording.stop()
    }

    func testRecoveryHelperProblemsAreReportedWhileItKeepsRecording() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("record-it-recovery-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("helper.sh")
        let script = """
        #!/bin/sh
        touch "$2"
        touch "$4"
        echo "problem: The independent recovery microphone delivered digital silence for 3 seconds." >&2
        trap 'exit 0' TERM
        while true; do sleep 0.1; done
        """
        try Data(script.utf8).write(to: helper)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

        let problem = expectation(description: "backup problem reported")
        let recording = RecoveryAudioRecording(
            device: CaptureAudioDevice(id: "backup", name: "Backup Mic"),
            outputURL: directory.appendingPathComponent("take-backup-audio.caf"),
            helperURL: helper
        ) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "The independent recovery microphone delivered digital silence for 3 seconds."
            )
            problem.fulfill()
        }

        try await recording.start()
        await fulfillment(of: [problem], timeout: 3)
        try await recording.stop()
    }

    func testStopForceQuitsAHelperThatIgnoresSIGTERM() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("record-it-helper-tests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }
        let pidURL = directory.appendingPathComponent("helper.pid")
        // Stands in for a helper wedged in Core Audio, which can't act on SIGTERM.
        let helper = directory.appendingPathComponent("stuck-helper.sh")
        let script = """
        #!/bin/sh
        echo $$ > "\(pidURL.path)"
        trap '' TERM
        touch "$2"
        touch "$4"
        while true; do sleep 0.1; done
        """
        try Data(script.utf8).write(to: helper)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

        let recording = RecoveryAudioRecording(
            device: CaptureAudioDevice(id: "backup", name: "Backup Mic"),
            outputURL: directory.appendingPathComponent("take-backup-audio.caf"),
            helperURL: helper
        ) { _ in }
        try await recording.start()

        let stopped = expectation(description: "stop returned")
        Task {
            do {
                try await recording.stop()
            } catch {
                XCTFail("stop() threw after force quitting the helper: \(error)")
            }
            stopped.fulfill()
        }
        let outcome = await XCTWaiter().fulfillment(of: [stopped], timeout: 8)
        if outcome != .completed {
            // Don't leave the stuck stand-in running after a failure.
            if let pid = try? String(contentsOf: pidURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               let pid = Int32(pid) {
                kill(pid, SIGKILL)
            }
            XCTFail("stop() is still waiting for a recovery helper that ignores SIGTERM.")
        }
    }

    func testDiscardingTheBackupOfAFailedStartFreesTheTakeName() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("record-it-helper-tests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("helper.sh")
        let script = """
        #!/bin/sh
        touch "$2"
        touch "$4"
        trap 'exit 0' TERM
        while true; do sleep 0.1; done
        """
        try Data(script.utf8).write(to: helper)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let outputURL = recoveryAudioURL(baseName: "take", directory: directory)
        let recording = RecoveryAudioRecording(
            device: CaptureAudioDevice(id: "backup", name: "Backup Mic"),
            outputURL: outputURL,
            helperURL: helper
        ) { _ in }
        try await recording.start()

        await recording.discard()

        XCTAssertFalse(fileManager.fileExists(atPath: outputURL.path))
        let retryName = availableRecordingBaseName("take") { candidate in
            fileManager.fileExists(atPath: recoveryAudioURL(baseName: candidate, directory: directory).path)
        }
        XCTAssertEqual(retryName, "take")
    }

    func testStopAndDiscardLeaveAlonePreexistingFileWhenTheHelperNeverLaunched() async throws {
        let directory = try makeTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = recoveryAudioURL(baseName: "take", directory: directory)
        try Data("not ours".utf8).write(to: outputURL)
        let recording = RecoveryAudioRecording(
            device: CaptureAudioDevice(id: "backup", name: "Backup Mic"),
            outputURL: outputURL,
            helperURL: directory.appendingPathComponent("missing-helper")
        ) { _ in }
        do {
            try await recording.start()
            XCTFail("start() should fail without a helper.")
        } catch {}

        await recording.discard()
        do {
            try await recording.stop()
            XCTFail("stop() should report that no backup was recorded.")
        } catch {}

        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "not ours")
    }

    func testDiscardKeepsAFileThatExistedBeforeTheHelperStarted() async throws {
        let directory = try makeTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = recoveryAudioURL(baseName: "take", directory: directory)
        try Data("not ours".utf8).write(to: outputURL)
        let helper = try makeHelper(
            """
            #!/bin/sh
            touch "$2"
            touch "$4"
            trap 'exit 0' TERM
            while true; do sleep 0.1; done
            """,
            in: directory
        )
        let recording = RecoveryAudioRecording(
            device: CaptureAudioDevice(id: "backup", name: "Backup Mic"),
            outputURL: outputURL,
            helperURL: helper
        ) { _ in }
        try await recording.start()

        await recording.discard()

        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
    }

    func testAFailedStartForceQuitsAHelperThatIgnoresSIGTERM() async throws {
        let directory = try makeTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidURL = directory.appendingPathComponent("helper.pid")
        // Never becomes ready and can't act on SIGTERM, like a helper wedged in Core Audio.
        let helper = try makeHelper(
            """
            #!/bin/sh
            echo $$ > "\(pidURL.path)"
            trap '' TERM
            while true; do sleep 0.1; done
            """,
            in: directory
        )
        let recording = RecoveryAudioRecording(
            device: CaptureAudioDevice(id: "backup", name: "Backup Mic"),
            outputURL: directory.appendingPathComponent("take-backup-audio.caf"),
            helperURL: helper,
            readyTimeout: 0.5
        ) { _ in }

        do {
            try await recording.start()
            XCTFail("start() should time out waiting for the helper.")
        } catch {}

        let pid = try XCTUnwrap(Int32(
            String(contentsOf: pidURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        ))
        if kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
            XCTFail("start() left a helper that ignores SIGTERM running.")
        }
    }

    private func makeTestDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("record-it-helper-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeHelper(_ script: String, in directory: URL) throws -> URL {
        let helper = directory.appendingPathComponent("fake-helper.sh")
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        return helper
    }
}
