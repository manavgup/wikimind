const assert = require("node:assert/strict");
const { createServer } = require("node:net");
const { test } = require("node:test");

const {
  DAEMON_ORIGIN,
  ensureDaemonPortAvailable,
  waitForDaemon,
} = require("../dist/daemon");

test("desktop uses the gateway's HTTP origin for API and WebSocket URLs", () => {
  const origin = new URL(DAEMON_ORIGIN).origin;
  assert.equal(origin, "http://127.0.0.1:7842");
  assert.equal(new URL("/api/ingest/sources", origin).href, origin + "/api/ingest/sources");
  assert.equal(origin.replace(/^http/, "ws") + "/ws", "ws://127.0.0.1:7842/ws");
});

test("an occupied gateway port refuses startup rather than adopting another daemon", async () => {
  const { hostname } = new URL(DAEMON_ORIGIN);
  const server = createServer();
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, hostname, resolve);
  });
  const { port } = server.address();
  try {
    await assert.rejects(ensureDaemonPortAvailable(port), /Cannot start WikiMind/);
  } finally {
    await new Promise((resolve, reject) => {
      server.close((error) => error ? reject(error) : resolve());
    });
  }
  await ensureDaemonPortAvailable(port);
});

test("readiness probes the same gateway origin", async (t) => {
  const child = { exitCode: null, signalCode: null };
  const fetch = t.mock.method(globalThis, "fetch", async () => new Response(
    JSON.stringify({ status: "ok" }), { status: 200 },
  ));
  await waitForDaemon(child);
  assert.equal(fetch.mock.callCount(), 1);
  assert.equal(fetch.mock.calls[0].arguments[0], DAEMON_ORIGIN + "/health");
});

test("readiness fails without accessing another process when the child exited", async (t) => {
  const fetch = t.mock.method(globalThis, "fetch", async () => {
    throw new Error("unexpected fetch");
  });
  await assert.rejects(waitForDaemon({ exitCode: 1, signalCode: null }), /exited before becoming ready/);
  assert.equal(fetch.mock.callCount(), 0);
});
