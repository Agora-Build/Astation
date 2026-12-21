import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { createServer } from 'node:http';
import test from 'node:test';
import { DEFAULT_API_PATH, clientFrame, exitStatus, observe, parseArgs, parseFrames } from './observe-station.mjs';

const treeA = 'a'.repeat(40);
const treeB = 'b'.repeat(40);

function serverFrame(opcode, payload = Buffer.alloc(0)) {
  return Buffer.concat([Buffer.from([0x80 | opcode, payload.length]), payload]);
}

// A stand-in Station: state.failing answers every route 502; state.host pins the Host header.
async function station(state) {
  const sockets = new Set();
  const server = createServer((request, response) => {
    state.hosts.push(request.headers.host);
    if (state.failing) return response.writeHead(502).end('bad gateway');
    const url = new URL(request.url, 'http://station.local');
    if (url.pathname === '/health') {
      response.writeHead(200, { 'Content-Type': 'application/json' });
      return response.end(JSON.stringify({ status: 'ok', build_commit: state.commit }));
    }
    if (url.pathname === '/.well-known/astation-webapp-build.json') {
      response.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      return response.end(JSON.stringify({ version: 1, source_tree: state.tree }));
    }
    if (url.pathname === DEFAULT_API_PATH) return response.writeHead(401).end();
    response.writeHead(404).end();
  });
  server.on('upgrade', (request, socket) => {
    state.hosts.push(request.headers.host);
    if (state.failing) return socket.end('HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n');
    const accept = createHash('sha1').update(`${request.headers['sec-websocket-key']}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    socket.on('error', () => {});
    let buffer = Buffer.alloc(0);
    socket.on('data', chunk => {
      buffer = parseFrames(Buffer.concat([buffer, chunk]), (opcode, payload) => {
        state.frames.push({ opcode, payload: payload.toString() });
        if (opcode === 0x8) socket.end(serverFrame(0x8, payload));
      });
    });
    state.onUpgrade?.(socket);
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return {
    origin: `http://127.0.0.1:${server.address().port}`,
    close: () => {
      for (const socket of sockets) socket.destroy();
      return new Promise(resolve => server.close(resolve));
    },
  };
}

const freshState = () => ({ tree: treeA, commit: 'c'.repeat(40), failing: false, hosts: [], frames: [] });

test('a healthy Station passes every probe through another transport with the public Host', async t => {
  const state = freshState();
  const server = await station(state);
  t.after(server.close);
  const summary = await observe({ origin: 'https://station.test', via: server.origin, intervalMs: 5, rounds: 3 });
  assert.equal(summary.failures, 0);
  assert.equal(summary.rounds, 3);
  for (const probe of ['health', 'marker', 'api', 'upgrade']) assert.equal(summary.probes[probe].ok, 3, probe);
  assert.deepEqual(summary.probes.api.results, { 401: 3 });
  assert.deepEqual(summary.probes.upgrade.results, { 101: 3 });
  assert.deepEqual(summary.sources.map(run => [run.source_tree, run.samples]), [[treeA, 3]]);
  assert.deepEqual(summary.builds.map(run => run.build_commit), [state.commit]);
  assert.deepEqual([...new Set(state.hosts)], ['station.test']);
  // Fresh upgrades end with a masked normal closure.
  assert.ok(state.frames.some(frame => frame.opcode === 0x8));
});

test('an outage is counted per probe and bounded by its first and last failed sample', async t => {
  const state = freshState();
  const server = await station(state);
  t.after(server.close);
  const samples = [];
  const summary = await observe({
    origin: server.origin, intervalMs: 5, rounds: 4,
    onSample: sample => {
      samples.push(sample);
      // Rounds 2 and 3 fail; the frontend source changes after the outage.
      if (sample.probe === 'upgrade') {
        state.failing = sample.round === 1 || sample.round === 2;
        if (sample.round === 3) state.tree = treeB;
      }
    },
  });
  assert.equal(summary.failures, 8);
  for (const probe of ['health', 'marker', 'api', 'upgrade']) {
    assert.equal(summary.probes[probe].failed, 2, probe);
    assert.equal(summary.probes[probe].results['HTTP 502'], 2, probe);
  }
  const failed = samples.filter(sample => sample.ok === false);
  assert.deepEqual(summary.failure_window, { first: failed[0].t, last: failed.at(-1).t });
  assert.deepEqual(summary.sources.map(run => run.source_tree), [treeA, treeB]);
});

test('an unreachable transport records the connection error', async () => {
  const closed = await station(freshState());
  const origin = closed.origin;
  await closed.close();
  const summary = await observe({ origin, intervalMs: 5, rounds: 1, timeoutMs: 2000 });
  assert.equal(summary.failures, 4);
  assert.equal(summary.probes.health.results.ECONNREFUSED, 1);
  assert.equal(summary.probes.upgrade.results.ECONNREFUSED, 1);
});

test('held links answer pings, record a drop with its close code and reconnect', async t => {
  const state = freshState();
  let upgrades = 0;
  state.onUpgrade = socket => {
    upgrades++;
    socket.write(serverFrame(0x9, Buffer.from('keepalive')));
    // The first held link is retired the way a draining relay does it.
    if (upgrades === 1) setTimeout(() => socket.end(serverFrame(0x8, Buffer.from([0x03, 0xf4]))), 50);
  };
  const server = await station(state);
  t.after(server.close);
  let stop;
  const until = new Promise(resolve => { stop = resolve; });
  const events = [];
  // A long interval keeps the fresh upgrade probe to the first round, so held links make every later upgrade.
  const summary = await observe({
    origin: server.origin, intervalMs: 60_000, held: 1, until,
    onSample: sample => {
      if (sample.probe !== 'held') return;
      events.push(sample.event);
      if (sample.event === 'reconnected') stop();
    },
  });
  assert.deepEqual(events.slice(0, 3), ['connected', 'closed', 'reconnected']);
  assert.equal(summary.failures, 0);
  assert.equal(summary.held.drops, 1);
  assert.deepEqual(summary.held.close_codes, { 1012: 1 });
  assert.equal(summary.held.reconnects, 1);
  assert.equal(summary.held.connect_failures, 0);
  assert.ok(state.frames.some(frame => frame.opcode === 0xa && frame.payload === 'keepalive'), 'pong echoes the ping');
});

test("the relay's key-proof expiry renews a held link without counting a drop", async t => {
  const state = freshState();
  let upgrades = 0;
  const expiry = JSON.stringify({ type: 'relayAuthResult', status: 'rejected', message: 'authentication timed out' });
  state.onUpgrade = socket => {
    upgrades++;
    if (upgrades === 1) {
      setTimeout(() => socket.end(Buffer.concat([serverFrame(0x1, Buffer.from(expiry)), serverFrame(0x8, Buffer.from([0x03, 0xe8]))])), 30);
    }
  };
  const server = await station(state);
  t.after(server.close);
  let stop;
  const until = new Promise(resolve => { stop = resolve; });
  const events = [];
  const summary = await observe({
    origin: server.origin, intervalMs: 60_000, held: 1, until,
    onSample: sample => {
      if (sample.probe !== 'held') return;
      events.push(sample.event);
      if (sample.event === 'renewed') stop();
    },
  });
  assert.deepEqual(events.slice(0, 3), ['connected', 'expired', 'renewed']);
  assert.equal(summary.held.renewals, 1);
  assert.equal(summary.held.drops, 0);
  assert.equal(summary.held.reconnects, 0);
  assert.deepEqual(summary.held.close_codes, {});
});

test('arguments default to the Station origin and normalize transports', () => {
  const options = parseArgs([], { STATION_URL: 'https://station-dev.agora.build' });
  assert.equal(options.origin, 'https://station-dev.agora.build');
  assert.equal(options.via, null);
  assert.equal(options.intervalMs, 3000);
  assert.equal(options.strict, true);
  assert.deepEqual(options.command, []);

  const wrapped = parseArgs(['--via', 'http://172.17.0.1:80', '--held', '2', '--interval', '0.5', '--settle', '30',
    '--strict', 'false', '--', 'node', 'deploy.mjs'], {});
  assert.equal(wrapped.via, 'http://172.17.0.1');
  assert.equal(wrapped.held, 2);
  assert.equal(wrapped.intervalMs, 500);
  assert.equal(wrapped.settleMs, 30_000);
  assert.equal(wrapped.strict, false);
  assert.deepEqual(wrapped.command, ['node', 'deploy.mjs']);

  for (const argv of [
    ['--origin', 'https://station.test/path'], ['--origin', 'ftp://station.test'], ['--via', 'http://user:pw@host'],
    ['--interval', '0'], ['--held', '-1'], ['--strict', 'yes'], ['--api-path', 'api'], ['--api-status', '9'],
    ['--unknown'], ['--duration'], ['--'],
  ]) {
    assert.throws(() => parseArgs(argv, {}), undefined, argv.join(' '));
  }
});

test('a failed command keeps its status and only strict wrapped runs fail on samples', () => {
  assert.equal(exitStatus({ wrapped: true, commandStatus: 3, failures: 0, strict: true }), 3);
  assert.equal(exitStatus({ wrapped: true, commandStatus: 0, failures: 2, strict: false }), 0);
  assert.equal(exitStatus({ wrapped: true, commandStatus: 0, failures: 2, strict: true }), 1);
  assert.equal(exitStatus({ wrapped: false, failures: 1, strict: false }), 1);
  assert.equal(exitStatus({ wrapped: false, failures: 0, strict: true }), 0);
});

test('masked client frames parse back and partial frames wait for more data', () => {
  const frame = clientFrame(0x9, Buffer.from('hello'));
  const frames = [];
  const rest = parseFrames(Buffer.concat([frame, frame.subarray(0, 3)]), (opcode, payload) => frames.push([opcode, payload.toString()]));
  assert.deepEqual(frames, [[0x9, 'hello']]);
  assert.equal(rest.length, 3);
  const long = Buffer.concat([Buffer.from([0x82, 126, 0x01, 0x00]), Buffer.alloc(256, 7)]);
  parseFrames(long, (opcode, payload) => frames.push([opcode, payload.length]));
  assert.deepEqual(frames.at(-1), [0x2, 256]);
  assert.throws(() => clientFrame(0x9, Buffer.alloc(126)), /too large/);
});
