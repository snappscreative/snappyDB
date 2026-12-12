import Foundation

// MARK: - Background

package enum Background {

    // Asks the system for time to finish when the app goes to the background mid-write; without that time the work still runs, only unprotected. A Mac doesn't suspend apps that way
    package static func finish<R>(_ work: () throws -> R) rethrows -> R {
        #if os(macOS)
        return try work()
        #else
        return try finish(work) { reason, block in
            ProcessInfo.processInfo.performExpiringActivity(withReason: reason, using: block)
        }
        #endif
    }

    // The activity's block holds the time until the work is done. Apple runs it on another queue; if it ever ran on the caller's thread, waiting there would block the work forever, so it returns at once instead
    package static func finish<R>(_ work: () throws -> R, activity: (String, @escaping @Sendable (Bool) -> Void) -> Void) rethrows -> R {
        let done = DispatchSemaphore(value: 0)
        let caller = pthread_mach_thread_np(pthread_self())
        activity("SnappyDB write") { expired in
            guard !expired, pthread_mach_thread_np(pthread_self()) != caller else { return }
            done.wait()
        }
        defer { done.signal() }
        return try work()
    }
}
