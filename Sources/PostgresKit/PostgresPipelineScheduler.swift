@preconcurrency import AsyncKit
import Logging
import NIOCore
import PostgresNIO

/// Mutable state lives exclusively on the physical pool's event loop. Clients
/// receive a connection only after a slot has been reserved on that loop.
final class PostgresPipelineScheduler: @unchecked Sendable {
    private final class Request: Sendable {
        let shared: Bool
        let logger: Logger
        let start = NIODeadline.now()
        let promise: EventLoopPromise<PostgresConnection>

        init(shared: Bool, logger: Logger, on loop: any EventLoop) {
            self.shared = shared
            self.logger = logger
            self.promise = loop.makePromise()
        }
    }

    private final class Lease {
        let connection: PostgresConnection
        var users = 0
        var exclusive = false
        var draining = false

        init(_ connection: PostgresConnection) {
            self.connection = connection
        }
    }

    private let pool: EventLoopConnectionPool<PostgresConnectionSource>
    private let limit: Int
    private let depth: Int
    private let timeout: TimeAmount
    private var leases: [Lease] = []
    private var waiting = CircularBuffer<Request>()
    private var opening = 0
    private var pumping = false
    private var stopped: EventLoopPromise<Void>?
    private var totals = PostgresConnectionPool.PipelineMetrics()

    var eventLoop: any EventLoop { self.pool.eventLoop }

    var metrics: PostgresConnectionPool.PipelineMetrics {
        self.eventLoop.preconditionInEventLoop()
        var snapshot = self.totals
        snapshot.leasedConnections = self.leases.count
        snapshot.openingConnections = self.opening
        snapshot.waitingRequests = self.waiting.count
        return snapshot
    }

    init(pool: EventLoopConnectionPool<PostgresConnectionSource>, limit: Int, depth: Int, timeout: TimeAmount) {
        self.pool = pool
        self.limit = limit
        self.depth = depth
        self.timeout = timeout
    }

    func withLease<T>(
        shared: Bool, logger: Logger, _ body: @escaping (PostgresConnection) -> EventLoopFuture<T>
    ) -> EventLoopFuture<T> {
        let request = self.acquire(shared: shared, logger: logger)
        // PostgresDatabase.withConnection supports unconstrained result types.
        // AsyncKit's bridge preserves that contract even for a future on another loop.
        return request.promise.futureResult.flatMapAlways { result in
            switch result {
            case .success(let connection):
                return body(connection).always { _ in self.release(connection) }
            case .failure(let error):
                return self.eventLoop.makeFailedFuture(error)
            }
        }
    }

    func withLease<T: Sendable>(
        shared: Bool, logger: Logger, _ body: @Sendable (PostgresConnection) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let request = self.acquire(shared: shared, logger: logger)
        let connection = try await withTaskCancellationHandler {
            try await request.promise.futureResult.get()
        } onCancel: {
            self.eventLoop.execute { self.remove(request, error: CancellationError()) }
        }
        defer { self.release(connection) }
        try Task.checkCancellation()
        return try await body(connection)
    }

    private func acquire(shared: Bool, logger: Logger) -> Request {
        let request = Request(shared: shared, logger: logger, on: self.eventLoop)
        if self.eventLoop.inEventLoop {
            self.enqueue(request)
        } else {
            self.eventLoop.execute { self.enqueue(request) }
        }
        return request
    }

    private func enqueue(_ request: Request) {
        guard self.stopped == nil else {
            request.promise.fail(ConnectionPoolError.shutdown)
            return
        }
        let deadline = request.start + self.timeout
        guard NIODeadline.now() < deadline else {
            self.totals.timeouts += 1
            request.promise.fail(ConnectionPoolTimeoutError.connectionRequestTimeout)
            return
        }
        self.waiting.append(request)
        let timeout = self.eventLoop.scheduleTask(deadline: deadline) {
            self.remove(request, error: ConnectionPoolTimeoutError.connectionRequestTimeout)
        }
        request.promise.futureResult.whenComplete { _ in timeout.cancel() }
        self.pump()
    }

    private func remove(_ request: Request, error: any Error) {
        guard let index = self.waiting.firstIndex(where: { $0 === request }) else { return }
        self.waiting.remove(at: index)
        if error is ConnectionPoolTimeoutError { self.totals.timeouts += 1 }
        request.promise.fail(error)
        self.pump()
    }

    private func pump() {
        self.eventLoop.preconditionInEventLoop()
        // AsyncKit can immediately return a warm connection. Promise callbacks
        // can also submit a new request before succeed() returns.
        guard !self.pumping else { return }
        self.pumping = true
        defer { self.pumping = false }

        while let request = self.waiting.first, self.stopped == nil {
            if NIODeadline.now() >= request.start + self.timeout {
                self.remove(request, error: ConnectionPoolTimeoutError.connectionRequestTimeout)
                continue
            }
            let candidate = self.leases.lazy.filter {
                !$0.draining && !$0.exclusive && !$0.connection.isClosed
                    && ($0.users == 0 || (request.shared && $0.users < self.depth))
            }.min { $0.users < $1.users }

            // Spread work across physical connections before filling their windows.
            if candidate?.users != 0, self.leases.count + self.opening < self.limit,
                self.opening < self.waiting.count
            {
                self.opening += 1
                self.pool.requestConnection(logger: request.logger).whenComplete { result in
                    self.opening -= 1
                    switch result {
                    case .success(let connection):
                        self.leases.append(Lease(connection))
                    case .failure(let error):
                        self.remove(request, error: error)
                    }
                    self.pump()
                }
                continue
            }

            // A waiting exclusive request blocks later shared admissions until a
            // connection drains. Existing statements keep making progress.
            guard let lease = candidate, lease.users == 0 || self.waiting.count > self.opening else { break }
            self.waiting.removeFirst()
            lease.users += 1
            lease.exclusive = !request.shared
            if request.shared {
                self.totals.sharedSlotsInUse += 1
                self.totals.peakSharedSlots = max(self.totals.peakSharedSlots, self.totals.sharedSlotsInUse)
            } else {
                self.totals.exclusiveConnections += 1
            }
            self.totals.checkouts += 1
            self.totals.totalWaitNanoseconds &+= NIODeadline.now().uptimeNanoseconds - request.start.uptimeNanoseconds
            request.promise.succeed(lease.connection)
        }

        // An acquisition may finish after its waiter timed out or was cancelled.
        self.leases.removeAll { lease in
            guard lease.users == 0 && !lease.draining else { return false }
            self.pool.releaseConnection(lease.connection)
            return true
        }
        if self.leases.isEmpty && self.opening == 0 {
            self.stopped?.succeed(())
        }
    }

    private func release(_ connection: PostgresConnection) {
        guard self.eventLoop.inEventLoop else {
            self.eventLoop.execute { self.release(connection) }
            return
        }
        guard let lease = self.leases.first(where: { $0.connection === connection }) else {
            preconditionFailure("Releasing a connection that is not leased")
        }
        if lease.exclusive {
            self.totals.exclusiveConnections -= 1
        } else {
            self.totals.sharedSlotsInUse -= 1
        }
        lease.users -= 1
        if lease.users == 0 {
            // Consumer completion can precede ReadyForQuery, especially on cancellation.
            lease.draining = true
            connection.waitForReadyForQuery().flatMap { idle in
                idle ? self.eventLoop.makeSucceededVoidFuture() : connection.close()
            }.whenComplete { _ in
                self.leases.removeAll { $0.connection === connection }
                self.pool.releaseConnection(connection)
                self.pump()
            }
        }
        self.pump()
    }

    func shutdown() -> EventLoopFuture<Void> {
        self.eventLoop.flatSubmit {
            if let stopped = self.stopped { return stopped.futureResult }
            let stopped = self.eventLoop.makePromise(of: Void.self)
            self.stopped = stopped
            while let request = self.waiting.popFirst() {
                request.promise.fail(ConnectionPoolError.shutdown)
            }
            self.pump()
            return stopped.futureResult
        }
    }
}
