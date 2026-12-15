import Logging
import NIOCore
import NIOPosix
import PostgresKit
import SQLKit
import Testing

extension AllSuites {
    /// Set POSTGRES_PORT to the loopback latency proxy port to measure a simulated WAN.
    @Test(.enabled(if: env("POSTGRES_PIPELINE_BENCHMARK") == "1"))
    func pipelineBenchmark() async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let logger = Logger(label: "test.pipeline.benchmark")
        let rounds = 16
        for depth in [1, 4, 8] {
            var configuration = SQLPostgresConfiguration.test
            configuration.coreConfiguration.options.maximumPipelineDepth = depth
            let pool = PostgresConnectionPool(
                source: .init(sqlConfiguration: configuration), maxConnectionsPerEventLoop: 6, on: loop
            )
            let sql = pool.database(logger: logger, on: loop).sql(queryLogLevel: nil)
            do {
                for repetitions in [1, rounds] {
                    let start = NIODeadline.now()
                    let samples = try await withThrowingTaskGroup(of: [Int64].self) { group in
                        for slot in 0..<(6 * depth) {
                            group.addTask {
                                var times = [Int64]()
                                for offset in 0..<repetitions {
                                    let token = slot * repetitions + offset
                                    let sent = NIODeadline.now()
                                    let result = try await sql.select().column(SQLBind(token), as: "n")
                                        .first(decodingColumn: "n", as: Int.self)
                                    times.append((NIODeadline.now() - sent).nanoseconds)
                                    #expect(result == token)
                                }
                                return times
                            }
                        }
                        var all = [Int64]()
                        for try await times in group { all += times }
                        return all
                    }
                    let elapsed = (NIODeadline.now() - start).nanoseconds
                    if repetitions == rounds {
                        let qps = Double(samples.count) * 1e9 / Double(elapsed)
                        let p95 = Double(samples.sorted()[(95 * samples.count - 1) / 100]) / 1e6
                        let metrics = try await pool.pipelineMetrics(on: loop).get()
                        print("pipeline-result depth=\(depth) qps=\(qps) p95_ms=\(p95) peak=\(metrics?.peakSharedSlots ?? 0)")
                    }
                }
                try await pool.shutdownAsync()
            } catch {
                try? await pool.shutdownAsync()
                throw error
            }
        }
    }
}
