@preconcurrency import AsyncKit
import Logging
import NIOCore
import PostgresNIO

/// Owns the physical AsyncKit pool and, when enabled, one scheduler per event loop.
/// All database handles created for a loop share the same admission queue.
public final class PostgresConnectionPool: @unchecked Sendable {
    private let physical: EventLoopGroupConnectionPool<PostgresConnectionSource>
    private let schedulers: [ObjectIdentifier: PostgresPipelineScheduler]

    public init(
        source: PostgresConnectionSource,
        maxConnectionsPerEventLoop: Int = 1,
        requestTimeout: TimeAmount = .seconds(10),
        pruneInterval: TimeAmount? = nil,
        maxIdleTimeBeforePruning: TimeAmount = .seconds(120),
        logger: Logger = .init(label: "codes.vapor.pool"),
        on group: any EventLoopGroup
    ) {
        precondition(maxConnectionsPerEventLoop > 0)
        let physical = EventLoopGroupConnectionPool(
            source: source,
            maxConnectionsPerEventLoop: maxConnectionsPerEventLoop,
            requestTimeout: requestTimeout,
            pruneInterval: pruneInterval,
            maxIdleTimeBeforePruning: maxIdleTimeBeforePruning,
            logger: logger,
            on: group
        )
        self.physical = physical
        let depth = source.sqlConfiguration.coreConfiguration.options.maximumPipelineDepth
        self.schedulers = depth == 1 ? [:] : Dictionary(uniqueKeysWithValues: group.makeIterator().map { loop in
            (ObjectIdentifier(loop), PostgresPipelineScheduler(
                pool: physical.pool(for: loop), limit: maxConnectionsPerEventLoop, depth: depth, timeout: requestTimeout
            ))
        })
    }

    /// The loop must belong to this pool's group.
    public func database(logger: Logger, on eventLoop: any EventLoop) -> any PostgresDatabase {
        guard let scheduler = self.schedulers[ObjectIdentifier(eventLoop)] else {
            return self.physical.pool(for: eventLoop).database(logger: logger)
        }
        return PipelineDatabase(scheduler: scheduler, logger: logger)
    }

    /// Per-loop snapshot. Returns nil when pipelining is disabled.
    public func pipelineMetrics(on eventLoop: any EventLoop) -> EventLoopFuture<PipelineMetrics?> {
        guard let scheduler = self.schedulers[ObjectIdentifier(eventLoop)] else {
            return eventLoop.makeSucceededFuture(nil)
        }
        return eventLoop.submit { scheduler.metrics }
    }

    public struct PipelineMetrics: Sendable {
        public internal(set) var leasedConnections = 0
        public internal(set) var openingConnections = 0
        public internal(set) var sharedSlotsInUse = 0
        public internal(set) var exclusiveConnections = 0
        public internal(set) var waitingRequests = 0
        public internal(set) var peakSharedSlots = 0
        public internal(set) var timeouts = 0
        public internal(set) var checkouts = 0
        public internal(set) var totalWaitNanoseconds: UInt64 = 0
    }

    /// Stop admission before waiting for leased connections to drain.
    public func shutdownAsync() async throws {
        let drains = self.schedulers.values.map { $0.shutdown() }
        for drain in drains { try await drain.get() }
        try await self.physical.shutdownAsync()
    }

    @available(*, noasync, message: "Use shutdownAsync() from async code")
    public func syncShutdownGracefully() throws {
        let drains = self.schedulers.values.map { $0.shutdown() }
        for drain in drains { try drain.wait() }
        try self.physical.syncShutdownGracefully()
    }
}

struct PipelineDatabase: PostgresDatabase {
    let scheduler: PostgresPipelineScheduler
    let logger: Logger
    var eventLoop: any EventLoop { self.scheduler.eventLoop }

    func send(_ request: any PostgresRequest, logger: Logger) -> EventLoopFuture<Void> {
        self.withConnection { $0.send(request, logger: logger) }
    }

    func withConnection<T>(_ closure: @escaping (PostgresConnection) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        self.scheduler.withLease(shared: false, logger: self.logger, closure)
    }
}
