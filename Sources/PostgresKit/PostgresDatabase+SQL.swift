import Logging
import PostgresNIO
import SQLKit

extension PostgresDatabase {
    @inlinable
    public func sql(queryLogLevel: Logger.Level? = .debug) -> some SQLDatabase {
        self.sql(encodingContext: .default, decodingContext: .default, queryLogLevel: queryLogLevel)
    }

    public func sql(
        encodingContext: PostgresEncodingContext<some PostgresJSONEncoder>,
        decodingContext: PostgresDecodingContext<some PostgresJSONDecoder>,
        queryLogLevel: Logger.Level? = .debug
    ) -> some SQLDatabase {
        PostgresSQLDatabase(
            database: self,
            encodingContext: encodingContext,
            decodingContext: decodingContext,
            queryLogLevel: queryLogLevel
        )
    }
}

private struct PostgresSQLDatabase<PDatabase: PostgresDatabase, E: PostgresJSONEncoder, D: PostgresJSONDecoder> {
    let database: PDatabase
    let encodingContext: PostgresEncodingContext<E>
    let decodingContext: PostgresDecodingContext<D>
    let queryLogLevel: Logger.Level?
}

extension PostgresSQLDatabase: SQLDatabase, PostgresDatabase {
    var logger: Logger {
        self.database.logger
    }

    var eventLoop: any EventLoop {
        self.database.eventLoop
    }

    var version: (any SQLDatabaseReportedVersion)? {
        nil  // PSQL doesn't send version in wire protocol, must use SQL to read it
    }

    var dialect: any SQLDialect {
        PostgresDialect()
    }

    private func prepare(_ query: any SQLExpression) throws -> PostgresQuery {
        let (sql, binds) = self.serialize(query)
        if let queryLogLevel = self.queryLogLevel {
            self.logger.log(level: queryLogLevel, "Executing query", metadata: ["sql": .string(sql), "binds": .array(binds.map { .string("\($0)") })])
        }
        var bindings = PostgresBindings(capacity: binds.count)
        for bind in binds {
            try PostgresDataTranslation.encode(value: bind, in: self.encodingContext, to: &bindings)
        }
        return .init(unsafeSQL: sql, binds: bindings)
    }

    func execute(sql query: any SQLExpression, _ onRow: @escaping @Sendable (any SQLRow) -> Void) -> EventLoopFuture<Void> {
        self.eventLoop.makeCompletedFuture { try self.prepare(query) }.flatMap { statement in
            if let database = self.database as? PipelineDatabase, allowsPostgresPipelining(query) {
                return database.scheduler.withLease(shared: true, logger: self.logger) { connection in
                    connection.query(statement.pipelined(), logger: self.logger) {
                        onRow($0.sql(decodingContext: self.decodingContext))
                    }.map { _ in }
                }
            }
            return self.database.withConnection { connection in
                connection.query(statement, logger: connection.logger) {
                    onRow($0.sql(decodingContext: self.decodingContext))
                }.map { _ in }
            }
        }
    }

    func execute(
        sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> Void
    ) async throws {
        let statement = try self.prepare(query)
        if let database = self.database as? PipelineDatabase {
            let shared = allowsPostgresPipelining(query)
            try await database.scheduler.withLease(shared: shared, logger: self.logger) { connection in
                let rows = try await connection.query(shared ? statement.pipelined() : statement, logger: self.logger)
                for try await row in rows {
                    onRow(row.sql(decodingContext: self.decodingContext))
                }
                try Task.checkCancellation()
            }
        } else {
            _ = try await self.database.withConnection { connection in
                connection.query(statement, logger: connection.logger) {
                    onRow($0.sql(decodingContext: self.decodingContext))
                }
            }.get()
        }
    }

    func send(_ request: any PostgresRequest, logger: Logger) -> EventLoopFuture<Void> {
        self.database.send(request, logger: logger)
    }

    func withConnection<T>(_ closure: @escaping (PostgresConnection) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        self.database.withConnection(closure)
    }

    func withSession<R: Sendable>(_ closure: @escaping @Sendable (any SQLDatabase) async throws -> R) async throws -> R {
        if let database = self.database as? PipelineDatabase {
            return try await database.scheduler.withLease(shared: false, logger: self.logger) { connection in
                try await closure(connection.sql(
                    encodingContext: self.encodingContext,
                    decodingContext: self.decodingContext,
                    queryLogLevel: self.queryLogLevel,
                    logger: self.logger
                ))
            }
        }
        return try await self.withConnection { c in
            c.eventLoop.makeFutureWithTask {
                try await closure(c.sql(
                    encodingContext: self.encodingContext,
                    decodingContext: self.decodingContext,
                    queryLogLevel: self.queryLogLevel
                ))
            }
        }.get()
    }
}
