"""Speaks TLS to the iPhone and hands what arrives to the engine, which listens on this Mac only.

    tls.py certificate key listen-port engine-port
"""
import asyncio
import ssl
import sys


async def pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except OSError:
        pass
    writer.close()


async def main(certificate, key, listen, engine):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(certificate, key)

    async def serve(phone_in, phone_out):
        try:
            engine_in, engine_out = await asyncio.open_connection("127.0.0.1", engine)
        except OSError:
            phone_out.close()
            return
        await asyncio.gather(pipe(phone_in, engine_out), pipe(engine_in, phone_out))

    async with await asyncio.start_server(serve, "127.0.0.1", listen, ssl=context) as server:
        await server.serve_forever()


asyncio.run(main(sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])))
