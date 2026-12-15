import AsyncKit
import Logging
import NIOCore
import NIOPosix
@testable import PostgresKit
import SQLKit
import Testing

extension AllSuites {
    @Suite struct PipelineTests {
        private let loop = MultiThreadedEventLoopGroup.singleton.next()
        private let logger = Logger(label: "test.pipeline")

        private func pool(depth: Int = 8, count: Int = 1, timeout: TimeAmount = .seconds(5)) -> PostgresConnectionPool {
            var configuration = SQLPostgresConfiguration.test
            configuration.coreConfiguration.options.maximumPipelineDepth = depth
            return PostgresConnectionPool(
                source: .init(sqlConfiguration: configuration), maxConnectionsPerEventLoop: count,
                requestTimeout: timeout, on: self.loop
            )
        }

        private func withPool(
            depth: Int = 8, count: Int = 1, timeout: TimeAmount = .seconds(5),
            _ body: (PostgresConnectionPool, any PostgresDatabase) async throws -> Void
        ) async throws {
            let pool = self.pool(depth: depth, count: count, timeout: timeout)
            do {
                try await body(pool, pool.database(logger: self.logger, on: self.loop))
                try await pool.shutdownAsync()
            } catch {
                try? await pool.shutdownAsync()
                throw error
            }
        }

        @Test func eligibility() {
            struct Independent: PostgresPipelineExpression {
                func serialize(to serializer: inout SQLSerializer) { serializer.write("SELECT 1") }
            }
            let table = SQLIdentifier("example")
            let insert = SQLInsert(table: table)
            let returning = SQLReturning(SQLColumn("id"))
            #expect(allowsPostgresPipelining(Independent()))
            #expect(allowsPostgresPipelining(SQLSelect()))
            #expect(allowsPostgresPipelining(insert))
            #expect(allowsPostgresPipelining(SQLUpdate(table: table)))
            #expect(allowsPostgresPipelining(SQLDelete(table: table)))
            #expect(allowsPostgresPipelining(SQLList([insert, returning], separator: SQLRaw(" "))))
            #expect(!allowsPostgresPipelining(SQLList([insert, SQLRaw("COMMIT")])))
            #expect(!allowsPostgresPipelining(SQLRaw("BEGIN")))
            #expect(!allowsPostgresPipelining(SQLQueryString("LISTEN changes")))
            var locked = SQLSelect()
            locked.lockingClause = SQLLockingClause.update
            #expect(!allowsPostgresPipelining(locked))
        }

        @Test(arguments: [1, 2, 8])
        func handlesShareAWindow(depth: Int) async throws {
            try await self.withPool(depth: depth, count: 2) { pool, db in
                let other = pool.database(logger: self.logger, on: self.loop)
                let queries = try await self.loop.submit {
                    (0..<48).map { token -> EventLoopFuture<Int?> in
                        let sql = (token.isMultiple(of: 2) ? db : other).sql()
                        return sql.select().column(SQLBind(token), as: "n")
                            .column(SQLFunction("pg_sleep", args: [SQLLiteral.numeric("0.002")]))
                            .first(decodingColumn: "n", as: Int.self)
                    }
                }.get()
                for (i, future) in queries.enumerated() {
                    #expect(try await future.get() == i)
                }
                let metrics = try await pool.pipelineMetrics(on: self.loop).get()
                if depth == 1 {
                    #expect(metrics == nil)
                } else {
                    #expect(metrics?.peakSharedSlots == depth * 2)
                    #expect(metrics?.checkouts == 48)
                    #expect(metrics?.timeouts == 0)
                }
            }
        }

        @Test func exclusiveRequestCannotBeOvertaken() async throws {
            try await self.withPool { pool, db in
                let sql = db.sql()
                let result = try await self.loop.submit {
                    let before: EventLoopFuture<Void> = sql.select()
                        .column(SQLFunction("pg_sleep", args: [SQLLiteral.numeric("0.02")])).run()
                    let exclusive = db.withConnection { _ in
                        pool.pipelineMetrics(on: self.loop)
                    }
                    let after: EventLoopFuture<Void> = sql.select().column(SQLLiteral.numeric("1")).run()
                    return (before, exclusive, after)
                }.get()
                try await result.0.get()
                let snapshot = try await result.1.get()
                #expect(snapshot?.sharedSlotsInUse == 0)
                #expect(snapshot?.exclusiveConnections == 1)
                #expect(snapshot?.waitingRequests == 1)
                try await result.2.get()
            }
        }

        @Test func waitersCancelAndTimeoutWithoutTakingSlots() async throws {
            try await self.withPool(timeout: .milliseconds(300)) { pool, db in
                let sql = db.sql()
                try await sql.withSession { session in
                    let cancelled = Task { try await sql.select().column(SQLLiteral.numeric("1")).run() }
                    let deadline = NIODeadline.now() + .seconds(2)
                    while try await pool.pipelineMetrics(on: self.loop).get()?.waitingRequests == 0 {
                        try #require(NIODeadline.now() < deadline)
                        try Task.checkCancellation()
                        await Task.yield()
                    }
                    cancelled.cancel()
                    await #expect(throws: CancellationError.self) { try await cancelled.value }
                    await #expect(throws: ConnectionPoolTimeoutError.self) {
                        try await sql.raw("SELECT 2").run()
                    }
                    try await session.raw("SELECT 3").run()
                    let snapshot = try await pool.pipelineMetrics(on: self.loop).get()
                    #expect(snapshot?.timeouts == 1)
                    #expect(snapshot?.waitingRequests == 0)
                }
                try await sql.select().column(SQLLiteral.numeric("4")).run()
            }
        }

        @Test func saturationHonoursPhysicalLimitAndTimeout() async throws {
            try await self.withPool(depth: 2, count: 2, timeout: .milliseconds(300)) { pool, db in
                let scheduler = try #require((db as? PipelineDatabase)?.scheduler)
                let gate = self.loop.makePromise(of: Void.self)
                let held = (0..<4).map { _ -> EventLoopFuture<Void> in
                    scheduler.withLease(shared: true, logger: self.logger) { _ in gate.futureResult }
                }
                await #expect(throws: ConnectionPoolTimeoutError.self) {
                    try await db.sql().select().column(SQLLiteral.numeric("5")).run()
                }
                let snapshot = try await pool.pipelineMetrics(on: self.loop).get()
                gate.succeed(())
                try await EventLoopFuture.whenAllSucceed(held, on: self.loop).get()
                #expect(snapshot?.leasedConnections == 2)
                #expect(snapshot?.sharedSlotsInUse == 4)
                #expect(snapshot?.waitingRequests == 0)
                #expect(snapshot?.timeouts == 1)
                try await db.sql().raw("SELECT 1").run()
            }
        }

        @Test func cancellingAStreamingConsumerAllowsExclusiveReuse() async throws {
            try await self.withPool { pool, db in
                let firstRow = self.loop.makePromise(of: Void.self)
                let stream = Task {
                    let query = db.sql().select().column(
                        SQLFunction("generate_series", args: [SQLLiteral.numeric("1"), SQLLiteral.numeric("100000")]),
                        as: "n"
                    )
                    try await query.run { row in
                        if (try? row.decode(column: "n", as: Int.self)) == 1 { firstRow.succeed(()) }
                    }
                }
                try await firstRow.futureResult.get()
                stream.cancel()
                await #expect(throws: CancellationError.self) { try await stream.value }
                try await db.sql().withSession { session in
                    let value = try await session.raw("SELECT 42 AS n").first(decodingColumn: "n", as: Int.self)
                    #expect(value == 42)
                    let snapshot = try await pool.pipelineMetrics(on: self.loop).get()
                    #expect(snapshot?.exclusiveConnections == 1)
                    #expect(snapshot?.sharedSlotsInUse == 0)
                }
            }
        }

        @Test func errorsAndAbandonedTransaction() async throws {
            try await self.withPool { _, db in
                let sql = db.sql()
                let (bad, good) = try await self.loop.submit {
                    let bad: EventLoopFuture<Void> = sql.select().column(SQLRaw("1 / 0")).run()
                    let good: EventLoopFuture<Int?> = sql.select().column(SQLBind(42), as: "n")
                        .first(decodingColumn: "n", as: Int.self)
                    return (bad, good)
                }.get()
                await #expect(throws: PSQLError.self) { try await bad.get() }
                #expect(try await good.get() == 42)
                let previous = try await db.withConnection { connection in
                    connection.query("BEGIN", logger: self.logger).map { _ in connection.id }
                }.get()
                let next = try await db.withConnection { $0.eventLoop.makeSucceededFuture($0.id) }.get()
                #expect(previous != next)
                try await db.withConnection { connection in connection.close() }.get()
                try await sql.raw("SELECT 1").run()
            }
        }

        @Test func shutdownRejectsWaitersAndDrainsActiveWork() async throws {
            let pool = self.pool()
            let db = pool.database(logger: self.logger, on: self.loop)
            let release = self.loop.makePromise(of: Void.self)
            let acquired = self.loop.makePromise(of: Void.self)
            let active = db.withConnection { _ in
                acquired.succeed(())
                return release.futureResult
            }
            active.whenFailure { error in acquired.fail(error) }
            try await acquired.futureResult.get()
            let pending: EventLoopFuture<Void> = db.sql().select().column(SQLLiteral.numeric("1")).run()
            let shutdown = Task { try await pool.shutdownAsync() }
            await #expect(throws: ConnectionPoolError.self) { try await pending.get() }
            release.succeed(())
            try await active.get()
            try await shutdown.value
            await #expect(throws: ConnectionPoolError.self) { try await db.sql().raw("SELECT 1").run() }
        }
    }
}
