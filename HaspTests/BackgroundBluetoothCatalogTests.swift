import Foundation
import Synchronization

@main @MainActor
enum BackgroundBluetoothCatalogTests {
    static func main() async {
        testCoalescing()
        await testMisses()
    }

    private static func testCoalescing() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let catalog = BackgroundBluetoothCatalog {
            precondition(!Thread.isMainThread, "Profiler must run off the UI thread")
            calls.withLock { $0 += 1 }
            started.signal()
            precondition(release.wait(timeout: .now() + 5) == .success)
            return ["001122334455": .trackpad]
        }
        var updated = false
        catalog.refresh {
            precondition(Thread.isMainThread)
            updated = true
        }
        precondition(started.wait(timeout: .now() + 3) == .success)
        // A hung profiler must neither stall UI reads nor queue more profilers.
        for _ in 0..<100 {
            precondition(catalog.values.isEmpty)
            catalog.refresh { preconditionFailure("Duplicate refresh") }
        }
        var heartbeat = false
        DispatchQueue.main.async { heartbeat = true }
        pump(until: { heartbeat })
        precondition(!updated)
        precondition(calls.withLock { $0 == 1 })
        release.signal()
        pump(until: { updated })
        precondition(catalog.values == ["001122334455": .trackpad])
        catalog.refresh { preconditionFailure("Fresh cache should be reused") }
        precondition(calls.withLock { $0 == 1 })
        print("ok: UI responsive during blocked refresh; requests coalesced; result delivered on main")
    }

    private static func testMisses() async {
        // A successful report can leave a paired device unclassified.
        // Its miss is cached even when positives expire or another device pairs.
        let misses = BackgroundBluetoothCatalog(lifetime: 0) { [:] }
        let first: Set<String> = ["001122334455"]
        let second: Set<String> = ["aabbccddeeff"]
        precondition(misses.refresh(addresses: first) {})
        await misses.finishRefresh()
        precondition(!misses.refresh(addresses: first) {})
        precondition(misses.refresh(addresses: first.union(second)) {})
        await misses.finishRefresh()
        precondition(!misses.refresh(addresses: first.union(second)) {})

        let unavailable = BackgroundBluetoothCatalog(lifetime: 0) { nil }
        precondition(unavailable.refresh(addresses: first) {})
        await unavailable.finishRefresh()
        precondition(unavailable.refresh(addresses: first) {}, "A failed profiler run must not cache a permanent miss")
        await unavailable.finishRefresh()
        print("ok: unclassified addresses cached, new devices refresh, failed reports remain retryable")
    }

    private static func pump(until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(condition(), "Main queue callback did not arrive")
    }
}
