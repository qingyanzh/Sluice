#!/usr/bin/env python3
"""Guest-only fixture for the latency readings (docs/acceptance.md 1.1.2): the test VM has no
outside network, so nodes are local HTTP CONNECT proxies that hold traffic for a set time each
way, in front of a local test site.

  127.0.0.1:8098        test site: HEAD answers 204 and keeps the connection (HTTP/1.1)
  127.0.0.1:7101..7103  proxies adding 15, 70 and 130 ms each way (round trips about 30, 140,
                        260 ms: the three latency bands), and as long again before CONNECT answers
  127.0.0.1:7104        a proxy that closes after the first answer: a pass without a round trip
"""
import asyncio

DELAYS = {7101: 0.015, 7102: 0.070, 7103: 0.130, 7104: 0.010}
CLOSES_AFTER_FIRST = {7104}


async def site(reader, writer):
    try:
        while True:
            head = await reader.readuntil(b"\r\n\r\n")
            if not head:
                break
            writer.write(b"HTTP/1.1 204 No Content\r\nServer: fixture\r\n\r\n")
            await writer.drain()
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    writer.close()


async def pump(src, dst, delay, limit=None):
    """Copies src to dst, holding each chunk `delay`; stops after `limit` chunks."""
    count = 0
    try:
        while True:
            data = await src.read(65536)
            if not data:
                break
            await asyncio.sleep(delay)
            dst.write(data)
            await dst.drain()
            count += 1
            if limit and count >= limit:
                break
    except ConnectionError:
        pass
    dst.close()


def proxy(port):
    delay = DELAYS[port]

    async def handle(reader, writer):
        try:
            head = await reader.readuntil(b"\r\n\r\n")
        except asyncio.IncompleteReadError:
            writer.close()
            return
        target = head.split(b" ")[1].decode()
        host, _, target_port = target.rpartition(":")
        await asyncio.sleep(delay)
        up_reader, up_writer = await asyncio.open_connection(host, int(target_port))
        writer.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
        await writer.drain()
        limit = 1 if port in CLOSES_AFTER_FIRST else None
        await asyncio.gather(pump(reader, up_writer, delay), pump(up_reader, writer, delay, limit))

    return handle


async def main():
    servers = [await asyncio.start_server(site, "127.0.0.1", 8098)]
    for port in DELAYS:
        servers.append(await asyncio.start_server(proxy(port), "127.0.0.1", port))
    await asyncio.gather(*(s.serve_forever() for s in servers))


asyncio.run(main())
