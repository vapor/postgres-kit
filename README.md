<div align="center">
<img src="https://design.vapor.codes/images/vapor-postgreskit.svg" height="96" alt="PostgresKit">
<br>

[![Documentation](https://design.vapor.codes/images/readthedocs.svg)](https://docs.vapor.codes/4.0/)
[![Team Chat](https://design.vapor.codes/images/discordchat.svg)](https://discord.gg/vapor)
[![MIT License](https://design.vapor.codes/images/mitlicense.svg)](./LICENSE)
[![Continuous Integration](https://img.shields.io/github/actions/workflow/status/vapor/postgres-kit/test.yml?event=push&style=plastic&logo=github&label=tests&logoColor=ccc)](https://github.com/vapor/postgres-kit/actions/workflows/test.yml)
[![Code Coverage](https://img.shields.io/codecov/c/github/vapor/postgres-kit?style=plastic&logo=codecov&label=codecov)](https://codecov.io/github/vapor/postgres-kit)
[![Swift 6.1+](https://design.vapor.codes/images/swift61up.svg)](https://swift.org)

</div>

<br>

PostgresKit is an [SQLKit] driver for PostgreSQL clients.

## Overview

PostgresKit supports building and serializing Postgres-dialect SQL queries using [SQLKit]'s API. PostgresKit uses [PostgresNIO] to connect and communicate with the database server asynchronously. [AsyncKit] is used to provide connection pooling.

> Important: It is strongly recommended that users who leverage PostgresKit directly (e.g. absent the Fluent ORM layer) take advantage of PostgresNIO's [PostgresClient] API for connection management rather than relying upon the legacy AsyncKit API.

### Usage

Reference this package in your `Package.swift` to include it in your project.

```swift
.package(url: "https://github.com/vapor/postgres-kit.git", from: "2.0.0")
```

### Supported Platforms

PostgresKit supports the following platforms:

- Ubuntu 20.04+
- macOS 10.15+

### Configuration

Database connection options and credentials are specified using a ``SQLPostgresConfiguration`` struct. 

```swift
import PostgresKit

let configuration = SQLPostgresConfiguration(
    hostname: "localhost",
    username: "vapor_username",
    password: "vapor_password",
    database: "vapor_database"
)
```

URL-based configuration is also supported.

```swift
guard let configuration = SQLPostgresConfiguration(url: "postgres://...") else {
    ...
}
```

To connect via unix-domain sockets, use ``SQLPostgresConfiguration/init(unixDomainSocketPath:username:password:database:)`` instead of ``SQLPostgresConfiguration/init(hostname:port:username:password:database:tls:)``.

```swift
let configuration = SQLPostgresConfiguration(
    unixDomainSocketPath: "/path/to/socket",
    username: "vapor_username",
    password: "vapor_password",
    database: "vapor_database"
)
```

### Connection Pool (Modern PostgresNIO)

You don't need a ``SQLPostgresConfiguration`` to create a `PostgresClient`, an instance of PostgresNIO's modern connection pool. Instead, use `PostgresClient`'s native configuration type:

```swift
let configuration = PostgresClient.Configuration(
    host: "localhost",
    username: "vapor_username",
    password: "vapor_password",
    database: "vapor_database",
    tls: .prefer(.makeClientConfiguration())
)
let psqlClient = PostgresClient(configuration: configuration)

// Start a Task to run the client:
let clientTask = Task { await client.run() }
// Or, if you're using ServiceLifecycle, add the client to a ServiceGroup:
await serviceGroup.addServiceUnlessShutdown(client)
```

You can then lease a `PostgresConnection` from the client:

```swift
try await client.withConnection { conn in
    print(conn) // PostgresConnection managed by PostgresClient's connection pool
}
```

> [!NOTE]
> `PostgresClient.Configuration` does not support URL-based configuration. If you want to handle URLs, you can create an instance of `SQLPostgresConfiguration` and translate it into a `PostgresClient.Configuration`:
> 
> ```swift
> extension PostgresClient.Configuration {
>   init(from configuration: PostgresConnection.Configuration) {
>     let tls: PostgresClient.Configuration.TLS = switch (configuration.tls.isEnforced, configuration.tls.isAllowed) {
>       case (true, _): .require(configuration.tls.sslContext!.configuration)
>       case (_, true): .prefer(configuration.tls.sslContext!.configuration)
>       default: .disable
>     }
> 
>     if let host = configuration.host, let port = configuration.port {
>       self.init(host: host, port: port, username: configuration.username, password: configuration.password, database: configuration.database, tls: tls)
>     } else if let socket = configuration.unixSocketPath {
>       self.init(unixSocketPath: socket, username: configuration.username, password: configuration.password, database: configuration.database)
>     } else {
>       fatalError("Preconfigured channels not supported")
>     }
>   }
> }
> 
> guard let sqlConfiguration = SQLPostgresConfiguration(url: "...") else { ... }
> let clientConfiguration = PostgresClient.Configuration(configuration: sqlConfiguration.coreConfiguration)
> ```

### Connection Pool (Legacy AsyncKit)

> [!WARNING]
> AsyncKit is deprecated; using it is strongly discouraged. You should not use this setup unless you are also working with FluentKit, which at the time of this writing is not compatible with `PostgresClient`.

Once you have a ``SQLPostgresConfiguration``, you can use it to create a connection source and pool.

```swift
let eventLoopGroup: EventLoopGroup = NIOSingletons.posixEventLoopGroup
let pools = EventLoopGroupConnectionPool(
    source: PostgresConnectionSource(configuration: configuration), 
    on: eventLoopGroup
)

// When you're done:
try await pools.shutdownAsync()
```

First create a ``PostgresConnectionSource`` using the configuration struct. This type is responsible for creating new connections to your database server as needed.

Next, use the connection source to create an `EventLoopGroupConnectionPool`. You will also need to pass an `EventLoopGroup`. For more information on creating an `EventLoopGroup`, visit [SwiftNIO's documentation]. Make sure to shutdown the connection pool before it deinitializes. 

`EventLoopGroupConnectionPool` is a collection of pools for each event loop. When using `EventLoopGroupConnectionPool` directly, random event loops will be chosen as needed.

```swift
pools.withConnection { conn in
    print(conn) // PostgresConnection on randomly chosen event loop
}
```

To get a pool for a specific event loop, use `pool(for:)`. This returns an `EventLoopConnectionPool`. 

```swift
let eventLoop: EventLoop = ...
let pool = pools.pool(for: eventLoop)

pool.withConnection { conn in
    print(conn) // PostgresConnection on eventLoop
}
```

### Pooled query pipelining

This branch pins the `in2core/postgres-nio` fork for pipelining and the `waitForReadyForQuery()` API. For Fluent integration, use the matching `codex/query-pipelining` branch of `in2core/fluent-postgres-driver`.

Configure the physical connection count and the maximum number of concurrent independent statements separately. Use the same pool for every handle in a database driver and shut it down before stopping the event loops.

```swift
configuration.coreConfiguration.options.maximumPipelineDepth = 8
let pool = PostgresConnectionPool(
    source: PostgresConnectionSource(sqlConfiguration: configuration),
    maxConnectionsPerEventLoop: 6,
    requestTimeout: .seconds(10),
    on: eventLoopGroup
)
let db = pool.database(logger: logger, on: eventLoop).sql()
// Run independent queries concurrently on db.
try await pool.shutdownAsync()
```

With the companion Fluent driver, set the same option on the configuration passed to `.postgres(configuration:...)`. Only the AsyncKit driver uses this scheduler. The existing `PostgresClient` driver and the standalone AsyncKit pool extensions retain their own checkout behavior. At depth 1 (the default), `PostgresConnectionPool` delegates directly to AsyncKit.

- Each event loop has a FIFO queue. The scheduler spreads requests over physical connections and fills the least occupied eligible pipeline. Six connections at depth 8 admit up to 48 shared operations per loop. Checkout time includes the wait for a physical connection.
- Top-level SQLKit selects, inserts, updates and deletes qualify, including Fluent's insert plus returning-ID expression. Locking selects, common table expressions, raw statements, schema changes, explicit connection leases and sessions use an exclusive connection. A waiting exclusive request prevents later shared requests from overtaking it.
- Classification uses the outer expression type. It cannot identify stateful functions or raw fragments inside typed expressions. Keep session-dependent work in `withSession` or `withConnection` and use the provided handle throughout. Use a dedicated connection for long-lived listeners. Custom expressions may adopt `PostgresPipelineExpression` only if each execution is one independent statement.
- The scheduler removes cancelled async waiters. Sent statements may still take effect. On final release it waits for PostgreSQL to finish the replies and discards a connection with an abandoned transaction. A connection failure never triggers automatic replay. On shutdown it rejects pending requests and waits for active leases, so callers must finish consuming their results.
- `try await pool.pipelineMetrics(on: eventLoop).get()` reports connection and slot usage, waiting requests, the peak shared count, timeouts, checkouts and cumulative checkout wait. It returns `nil` at depth 1.

#### Verification

Use a disposable local PostgreSQL database. The test suites create and remove database objects. Set `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB` and `POSTGRES_PORT` as needed.

```sh
swift test
swift build --build-tests -c release -Xswiftc -enable-testing
python3 Tests/PipelineLatency.py --rtt-ms 140
```

The Python helper binds only to loopback and forwards to local PostgreSQL. It delays traffic by half the requested round-trip time in each direction. The test warms up six connections, then submits 16 bound one-row selects per concurrent slot and checks every result. The fixed delay does not model packet loss, locks, or production workload variation.

One PostgreSQL 18.6 release benchmark with 140 ms of added round-trip delay gave the following results.

| Depth | Queries/s | p95 latency | Peak shared slots |
| --- | ---: | ---: | ---: |
| 1 | 41.4 | 148.9 ms | Disabled |
| 4 | 162.4 | 150.4 ms | 24 |
| 8 | 322.6 | 153.7 ms | 48 |

To test the companion Fluent checkout, configure separate disposable databases with `POSTGRES_DB_A` and `POSTGRES_DB_B` and run `POSTGRES_TEST_PIPELINE_DEPTH=8 swift test` from that checkout.

### PostgresDatabase

Both `EventLoopGroupConnectionPool` and `EventLoopConnectionPool` can be used to create instances of `PostgresDatabase`.

```swift
let postgres = pool.database(logger: ...) // PostgresDatabase
let rows = try await postgres.simpleQuery("SELECT version()")
```

Visit [PostgresNIO's docs] for more information on using `PostgresDatabase`.

### SQLDatabase

A `PostgresDatabase` can be used to create an instance of `SQLDatabase`.

```swift
let sql = postgres.sql() // SQLDatabase
let planets = try await sql.select().column("*").from("planets").all()
```

Visit [SQLKit's docs] for more information on using `SQLDatabase`. 

[SQLKit]: https://github.com/vapor/sql-kit
[SQLKit's docs]: https://api.vapor.codes/sqlkit/
[PostgresNIO]: https://github.com/vapor/postgres-nio
[PostgresNIO's docs]: https://api.vapor.codes/postgresnio/
[AsyncKit]: https://github.com/vapor/async-kit
[PostgresClient]: https://api.vapor.codes/postgresnio/postgresclient 
[SwiftNIO's documentation]: https://swiftpackageindex.com/apple/swift-nio/documentation/nio
