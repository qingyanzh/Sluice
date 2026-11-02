import AppKit

/// Native menus run a nested event-tracking loop. Swift concurrency's main-queue
/// jobs may wait until tracking ends, so deliver probe results through a run-loop
/// block that participates in both normal and menu tracking modes.
enum InteractiveMainActor {
    nonisolated static func run<Value>(_ body: @escaping @MainActor () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                MainActor.assumeIsolated { continuation.resume(returning: body()) }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
}
