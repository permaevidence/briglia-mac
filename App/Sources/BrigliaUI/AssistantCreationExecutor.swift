import os

enum AssistantCreationExecutor {
    /// Retire synchronously on dismissal, disconnect or any loss of authority,
    /// even between observations. Never register that Session again. A new
    /// connection requires a fresh Session, Lifetime, draft and exchange.
    final class Lifetime: Sendable {
        let session: AssistantCreationExchange.Session
        private enum Phase { case ready, submitted, retired }
        private let phase = OSAllocatedUnfairLock(initialState: Phase.ready)

        init(session: AssistantCreationExchange.Session) { self.session = session }

        func retire() { phase.withLock { $0 = .retired } }
        var isRetired: Bool { phase.withLock { $0 == .retired } }

        /// One submission per lifetime.
        func reserve() -> Bool {
            phase.withLock {
                guard $0 == .ready else { return false }
                $0 = .submitted
                return true
            }
        }
    }
}
