import Foundation
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Tests

@Suite(.timeLimit(.minutes(1))) struct BackgroundTests {

    @Test func blockOnTheCallersThreadDoesNotWait() {
        let result = Background.finish({ 1 }) { _, block in block(false) }
        #expect(result == 1)
    }

    @Test func blockOnAnotherQueueHoldsUntilTheWorkIsDone() {
        let released = DispatchSemaphore(value: 0)
        let result = Background.finish({ () -> Int in
            Thread.sleep(forTimeInterval: 0.05)
            #expect(released.wait(timeout: .now()) == .timedOut)
            return 1
        }) { _, block in
            onThread {
                block(false)
                released.signal()
            }
        }
        #expect(result == 1)
        #expect(released.wait(timeout: .now() + 5) == .success)
    }

    @Test func expiredBlockReturnsAtOnce() {
        let returned = DispatchSemaphore(value: 0)
        let result = Background.finish({ () -> Int in
            #expect(returned.wait(timeout: .now() + 5) == .success)
            return 1
        }) { _, block in
            onThread {
                block(true)
                returned.signal()
            }
        }
        #expect(result == 1)
    }

    @Test func workErrorsStillReleaseTheBlock() {
        let released = DispatchSemaphore(value: 0)
        #expect(throws: SnappyError.corrupted) {
            try Background.finish({ throw SnappyError.corrupted }) { _, block in
                onThread {
                    block(false)
                    released.signal()
                }
            }
        }
        #expect(released.wait(timeout: .now() + 5) == .success)
    }
}
