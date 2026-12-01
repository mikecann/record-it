import Foundation

/// kill.sh, and so `restart.sh` and `record-it stop`, ends Record It with
/// SIGTERM. Its default action ends the process on the spot, which skips
/// `applicationShouldTerminate` and leaves a running take's files unfinished.
/// This ignores that default and hands the signal to `onSignal` on the main
/// queue instead, so it can quit the normal way.
final class TerminationSignalBridge {
    private let source: DispatchSourceSignal

    init(onSignal: @escaping @MainActor () -> Void) {
        signal(SIGTERM, SIG_IGN)
        source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { onSignal() }
        }
        source.resume()
    }

    deinit {
        source.cancel()
    }
}
