import Foundation

public struct SafetyRegistry: Sendable {
    public static let allRules: [SafetyRule] = [
        SafetyRule(
            id: "heap_allocation",
            name: "Heap Allocation in Real-Time Callback",
            severity: .error,
            patterns: [
                "malloc(",
                "calloc(",
                "realloc(",
                "free(",
                "Array(",
                "String(",
                "Dictionary(",
                "Data(",
                "Set(",
                ".append(",
                ".insert("
            ],
            explanation: "Dynamic memory allocation causes non-deterministic thread latency due to kernel heap locks, leading directly to buffer under-runs (audio pops, clicks, or dropouts).",
            remedy: "Pre-allocate all buffers, arrays, and structs during setup before starting the audio IO proc. Use fixed-size stack buffers or pre-sized memory pools."
        ),

        SafetyRule(
            id: "swift_concurrency",
            name: "Swift Concurrency / Async Context Hop",
            severity: .error,
            patterns: [
                "Task {",
                "Task{",
                "Task(",
                "Task.detached",
                "await ",
                "async ",
                "@MainActor"
            ],
            explanation: "The real-time audio thread must run synchronously with bounded latency. Yielding control via async/await or spawning Swift Tasks allocates and hops onto cooperative thread pools, violating real-time audio deadlines.",
            remedy: "Keep audio callbacks purely synchronous. Communicate with async actors or UI layers using relaxed atomics or lock-free single-producer single-consumer (SPSC) ring buffers."
        ),

        SafetyRule(
            id: "blocking_locks",
            name: "Blocking Mutex / Queue Synchronization",
            severity: .error,
            patterns: [
                "DispatchQueue.main.sync",
                "DispatchQueue.main.async",
                "DispatchQueue.global",
                ".sync {",
                ".sync(",
                "pthread_mutex_lock",
                "NSLock",
                "NSRecursiveLock",
                "os_unfair_lock_lock",
                "OSAllocatedUnfairLock",
                "semaphore.wait",
                "DispatchSemaphore"
            ],
            explanation: "Acquiring mutexes, unfair locks, or dispatching onto GCD queues inside a real-time IO callback can allocate or trigger priority inversion, stalling the audio thread past its buffer deadline.",
            remedy: "Use relaxed C11/Clang atomics (`TapControl`) or lock-free ring buffers inside the audio IO callback. Reserve `OSAllocatedUnfairLock` for non-real-time state shared across UI and helper threads."
        ),

        SafetyRule(
            id: "rt_logging_io",
            name: "Logging or I/O in Real-Time Callback",
            severity: .error,
            patterns: [
                "print(",
                "debugPrint(",
                "NSLog(",
                "os_log(",
                "Logger("
            ],
            explanation: "Logging APIs format strings on the heap, acquire internal locks, and perform kernel/IPC I/O, causing severe real-time audio dropouts.",
            remedy: "Never log directly inside an audio IO callback. Record counters or timestamps atomically and inspect/log them from a non-real-time thread."
        ),

        SafetyRule(
            id: "objc_dispatch",
            name: "Dynamic Objective-C Message Dispatch",
            severity: .warning,
            patterns: [
                "@objc",
                "objc_msgSend",
                "NSClassFromString",
                "performSelector",
                "NotificationCenter.default"
            ],
            explanation: "Dynamic Objective-C messaging involves method cache misses, class table locks, and ARC retain/release runtime overhead that can introduce unbounded jitter.",
            remedy: "Use pure Swift value structs, C atomics, or static C-function pointers inside the audio callback loop."
        )
    ]
}
