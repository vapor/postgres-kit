#!/usr/bin/env python3
"""Run the pooled benchmark through a fixed-delay loopback TCP proxy."""

import argparse
import asyncio
import os
import sys


async def run(port, rtt_ms):
    async def forward(reader, writer):
        loop = asyncio.get_running_loop()
        try:
            while data := await reader.read(65536):
                # Delay each chunk independently so requests can overlap.
                loop.call_later(rtt_ms / 2000, writer.write, data)
            await asyncio.sleep(rtt_ms / 2000)
        finally:
            writer.close()

    async def accept(client_reader, client_writer):
        server_reader, server_writer = await asyncio.open_connection("127.0.0.1", port)
        await asyncio.gather(forward(client_reader, server_writer), forward(server_reader, client_writer))

    async with await asyncio.start_server(accept, "127.0.0.1", 0) as proxy:
        env = dict(os.environ, POSTGRES_HOSTNAME="127.0.0.1", POSTGRES_PIPELINE_BENCHMARK="1",
                   POSTGRES_PORT=str(proxy.sockets[0].getsockname()[1]))
        process = await asyncio.create_subprocess_exec(
            "swift", "test", "-c", "release", "--skip-build", "--filter", "pipelineBenchmark", env=env
        )
        return await process.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=int(os.environ.get("POSTGRES_PORT", "5432")))
    parser.add_argument("--rtt-ms", type=int, choices=range(2001), metavar="0..2000", default=140)
    args = parser.parse_args()
    sys.exit(asyncio.run(run(args.port, args.rtt_ms)))
