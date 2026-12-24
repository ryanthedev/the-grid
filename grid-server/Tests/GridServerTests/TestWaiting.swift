import Foundation

// Polls `condition` until it holds and returns whether it did.
//
// Use this instead of sleeping a fixed time and then asserting that something
// happened: a fixed sleep only passes while the machine is fast enough. The
// timeout is deliberately far above any healthy run; it exists only to end a
// hang, so a test must never depend on it elapsing.
func eventually(
    timeout: TimeInterval = 30.0,
    _ condition: () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}
