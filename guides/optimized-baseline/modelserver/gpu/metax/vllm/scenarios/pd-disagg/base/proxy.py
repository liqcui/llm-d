#!/opt/conda/bin/python
"""Disaggregated prefill/decode proxy for the InferenceService router role.

Implements vLLM's disaggregated-serving handshake:

  1. send the client request to the prefill server with max_tokens=1 and
     kv_transfer_params={"do_remote_decode": true}. The prefill server computes
     the prompt, saves its KV blocks and returns, in its own response, the
     descriptors of those blocks (remote_block_ids, remote_engine_id,
     remote_host, remote_port, tp_size, remote_num_tokens);
  2. forward the *original* request to the decode server together with those
     descriptors, so the decode server pulls the KV blocks over NIXL instead of
     recomputing the prompt.

A prefill response without kv_transfer_params fails the request: falling back to
a decode-only run would silently hide a broken KV path.

Configuration comes from PREFILL_URL / DECODE_URL (the two role Services) and
PORT (default 8000).
"""

import asyncio
import json
import logging
import os

from aiohttp import ClientSession, ClientTimeout, web

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("pd-proxy")

PREFILL_URL = os.environ["PREFILL_URL"].rstrip("/")
DECODE_URL = os.environ["DECODE_URL"].rstrip("/")
PORT = int(os.environ.get("PORT", "8000"))

# The gateway in front applies the timeout the client actually sees; this one is
# only a backstop against a wedged engine.
TIMEOUT = ClientTimeout(total=3600, sock_connect=10)
HEALTH_TIMEOUT = ClientTimeout(total=5)

ORCHESTRATED = ("/v1/chat/completions", "/v1/completions")
HOP_BY_HOP = {"host", "content-length", "connection", "transfer-encoding"}


def _describe(params: dict) -> str:
    return (
        f"engine={params.get('remote_engine_id')} "
        f"host={params.get('remote_host')}:{params.get('remote_port')} "
        f"tp={params.get('tp_size')} "
        f"blocks={len(params.get('remote_block_ids') or [])} "
        f"tokens={params.get('remote_num_tokens')}"
    )


async def _prefill(session: ClientSession, path: str, body: dict) -> dict:
    """Run the prefill half and return the kv_transfer_params it produced."""
    prefill_body = dict(body)
    prefill_body["max_tokens"] = 1
    prefill_body["stream"] = False
    prefill_body.pop("stream_options", None)
    prefill_body.pop("min_tokens", None)
    prefill_body["kv_transfer_params"] = {"do_remote_decode": True}

    async with session.post(PREFILL_URL + path, json=prefill_body) as resp:
        text = await resp.text()
        if resp.status != 200:
            log.error("prefill failed: HTTP %s %.500s", resp.status, text)
            raise web.HTTPBadGateway(
                text=f"prefill failed: HTTP {resp.status}: {text[:500]}"
            )

    params = json.loads(text).get("kv_transfer_params")
    if not params:
        log.error("prefill returned no kv_transfer_params: %.500s", text)
        raise web.HTTPBadGateway(text="prefill returned no kv_transfer_params")
    log.info("prefill ok: %s", _describe(params))
    return params


async def orchestrate(request: web.Request) -> web.StreamResponse:
    session: ClientSession = request.app["session"]
    path = request.path
    try:
        body = await request.json()
    except Exception:
        raise web.HTTPBadRequest(text="request body must be JSON")

    params = await _prefill(session, path, body)

    decode_body = dict(body)
    decode_body["kv_transfer_params"] = params

    if not body.get("stream"):
        async with session.post(DECODE_URL + path, json=decode_body) as resp:
            return web.Response(
                body=await resp.read(),
                status=resp.status,
                headers={
                    "Content-Type": resp.headers.get(
                        "Content-Type", "application/json"
                    )
                },
            )

    upstream = await session.post(DECODE_URL + path, json=decode_body)
    if upstream.status != 200:
        text = await upstream.text()
        upstream.release()
        log.error("decode failed: HTTP %s %.500s", upstream.status, text)
        raise web.HTTPBadGateway(
            text=f"decode failed: HTTP {upstream.status}: {text[:500]}"
        )

    out = web.StreamResponse(
        status=200,
        headers={
            "Content-Type": upstream.headers.get(
                "Content-Type", "text/event-stream"
            )
        },
    )
    await out.prepare(request)
    try:
        async for chunk in upstream.content.iter_any():
            await out.write(chunk)
    finally:
        upstream.release()
    await out.write_eof()
    return out


async def _ready(session: ClientSession, base: str) -> bool:
    try:
        async with session.get(base + "/health", timeout=HEALTH_TIMEOUT) as resp:
            return resp.status == 200
    except Exception as exc:  # any failure means "not serving"
        log.warning("health of %s failed: %s", base, exc)
        return False


async def health(request: web.Request) -> web.Response:
    """Ready only when both halves answer: the router cannot serve a request
    without a prefill server and a decode server."""
    session: ClientSession = request.app["session"]
    prefill_ok, decode_ok = await asyncio.gather(
        _ready(session, PREFILL_URL), _ready(session, DECODE_URL)
    )
    if prefill_ok and decode_ok:
        return web.Response(text="ok\n")
    return web.Response(
        status=503, text=f"not ready: prefill={prefill_ok} decode={decode_ok}\n"
    )


async def passthrough(request: web.Request) -> web.Response:
    """Everything else (models, metrics, tokenize, ...) goes to the decode
    server, which holds the same model."""
    session: ClientSession = request.app["session"]
    headers = {k: v for k, v in request.headers.items() if k.lower() not in HOP_BY_HOP}
    async with session.request(
        request.method,
        DECODE_URL + request.path_qs,
        data=await request.read(),
        headers=headers,
    ) as resp:
        return web.Response(
            body=await resp.read(),
            status=resp.status,
            headers={"Content-Type": resp.headers.get("Content-Type", "application/json")},
        )


async def on_startup(app: web.Application) -> None:
    app["session"] = ClientSession(timeout=TIMEOUT)
    log.info("serving on :%d prefill=%s decode=%s", PORT, PREFILL_URL, DECODE_URL)


async def on_cleanup(app: web.Application) -> None:
    await app["session"].close()


def main() -> None:
    app = web.Application()
    app.on_startup.append(on_startup)
    app.on_cleanup.append(on_cleanup)
    app.router.add_get("/health", health)
    for path in ORCHESTRATED:
        app.router.add_post(path, orchestrate)
    app.router.add_route("*", "/{tail:.*}", passthrough)
    web.run_app(app, host="0.0.0.0", port=PORT, access_log=log)


if __name__ == "__main__":
    main()
