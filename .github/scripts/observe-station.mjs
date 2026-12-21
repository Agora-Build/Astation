// Samples a Station's public routes while something changes underneath it
// (a frontend replacement, an ingress or tunnel switch): each round requests
// /health, the frontend build marker, an unauthenticated API route (expects
// 401) and a fresh identity WebSocket upgrade; optional held identity links
// record drops and reconnects. No credentials are sent. The relay ends an
// identity link that has not proved a key after 10 s; held links renew then,
// and only other closes count as drops.
//
//   node observe-station.mjs --origin https://station-dev.agora.build --duration 600 --held 2
//   node observe-station.mjs --origin https://station-dev.agora.build --via http://172.17.0.1:80 --duration 300
//   node observe-station.mjs --held 2 --settle 30 --strict false --out samples.jsonl -- node deploy-coolify.mjs
//
// --via sends every request to another transport origin with the public Host
// header, to test an ingress before the tunnel points at it. With a command
// after `--`, sampling runs while the command runs and for --settle seconds
// after it exits. Self-contained (Node 20+, no imports from this repository)
// so it can be copied to a host and run there.
import { spawn } from 'node:child_process';
import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { createWriteStream } from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import { pathToFileURL } from 'node:url';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const USER_AGENT = 'astation-station-observer/1';
export const DEFAULT_API_PATH = '/api/agent/v1/integrations/observer/hosts/observer/sessions';
const MAX_BODY = 64 * 1024;
const MAX_FRAME = 16 * 1024 * 1024;
const MAX_RUNS = 200;

function httpOrigin(name, value) {
  let url;
  try {
    url = new URL(value);
  } catch {
    throw new Error(`${name} must be an http(s) origin`);
  }
  if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password ||
      url.pathname !== '/' || url.search || url.hash) {
    throw new Error(`${name} must be an http(s) origin without credentials, path, query or fragment`);
  }
  return url.origin;
}

function seconds(name, value, { min = 0 } = {}) {
  const number = Number(value);
  if (!Number.isFinite(number) || number < min || (min > 0 && number === 0)) {
    throw new Error(`${name} must be a number of seconds${min > 0 ? ' above 0' : ''}`);
  }
  return Math.round(number * 1000);
}

export function parseArgs(argv, env = process.env) {
  const separator = argv.indexOf('--');
  const args = separator === -1 ? argv : argv.slice(0, separator);
  const command = separator === -1 ? [] : argv.slice(separator + 1);
  if (separator !== -1 && command.length === 0) throw new Error('A command must follow --');
  const options = {
    origin: env.STATION_URL?.trim() || 'https://station-dev.agora.build',
    via: null,
    intervalMs: 3000,
    durationMs: 0,
    settleMs: 30_000,
    held: 0,
    apiPath: DEFAULT_API_PATH,
    apiStatus: 401,
    timeoutMs: 10_000,
    out: null,
    strict: true,
    command,
  };
  for (let index = 0; index < args.length; index++) {
    const name = args[index];
    const value = () => {
      if (index + 1 >= args.length) throw new Error(`${name} needs a value`);
      return args[++index];
    };
    switch (name) {
      case '--origin': options.origin = value(); break;
      case '--via': options.via = value(); break;
      case '--interval': options.intervalMs = seconds(name, value(), { min: 0.01 }); break;
      case '--duration': options.durationMs = seconds(name, value()); break;
      case '--settle': options.settleMs = seconds(name, value()); break;
      case '--timeout': options.timeoutMs = seconds(name, value(), { min: 0.01 }); break;
      case '--out': options.out = value(); break;
      case '--api-path': {
        const path = value();
        if (!path.startsWith('/') || path.startsWith('//')) throw new Error('--api-path must be an absolute path');
        options.apiPath = path;
        break;
      }
      case '--api-status': {
        const status = Number(value());
        if (!Number.isInteger(status) || status < 100 || status > 599) throw new Error('--api-status must be an HTTP status');
        options.apiStatus = status;
        break;
      }
      case '--held': {
        const held = Number(value());
        if (!Number.isInteger(held) || held < 0 || held > 20) throw new Error('--held must be an integer from 0 to 20');
        options.held = held;
        break;
      }
      case '--strict': {
        const strict = value();
        if (!['true', 'false'].includes(strict)) throw new Error('--strict must be true or false');
        options.strict = strict === 'true';
        break;
      }
      default: throw new Error(`Unknown option ${name}`);
    }
  }
  options.origin = httpOrigin('--origin', options.origin);
  if (options.via) options.via = httpOrigin('--via', options.via);
  return options;
}

function errorCode(error) {
  return typeof error?.code === 'string' ? error.code : (error?.message || 'error');
}

// Every request opens its own connection, so a sample is never pinned to a
// backend by keep-alive and never reuses a connection a replacement closed.
function transport(target, path, headers) {
  const via = target.via ?? target.origin;
  const secure = via.protocol === 'https:';
  return {
    module: secure ? https : http,
    options: {
      hostname: via.hostname.replace(/^\[|\]$/g, ''),
      port: via.port || (secure ? 443 : 80),
      path,
      method: 'GET',
      agent: false,
      servername: secure ? target.origin.hostname : undefined,
      headers: { Host: target.origin.host, 'User-Agent': USER_AGENT, ...headers },
    },
  };
}

function get(target, path, timeoutMs, headers = {}) {
  return new Promise(resolve => {
    const started = performance.now();
    let done = false;
    const finish = result => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      resolve({ ms: Math.round(performance.now() - started), ...result });
    };
    const { module, options } = transport(target, path, { Accept: '*/*', 'Cache-Control': 'no-cache', ...headers });
    const request = module.request(options);
    const timer = setTimeout(() => request.destroy(Object.assign(new Error('timeout'), { code: 'TIMEOUT' })), timeoutMs);
    request.on('response', response => {
      const chunks = [];
      let size = 0;
      response.on('data', chunk => {
        size += chunk.length;
        if (size <= MAX_BODY) chunks.push(chunk);
      });
      response.on('end', () => finish({ status: response.statusCode, body: Buffer.concat(chunks).toString('utf8') }));
      response.on('error', error => finish({ status: response.statusCode, error: errorCode(error) }));
      response.on('close', () => finish({ status: response.statusCode, error: 'response closed early' }));
    });
    request.on('error', error => finish({ error: errorCode(error) }));
    request.end();
  });
}

function json(text) {
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
}

async function probeHealth(target, timeoutMs) {
  const result = await get(target, '/health', timeoutMs);
  const sample = { probe: 'health', status: result.status ?? null, ms: result.ms };
  if (result.error) return { ...sample, ok: false, error: result.error };
  const health = json(result.body);
  if (typeof health?.build_commit === 'string') sample.build_commit = health.build_commit;
  if (result.status !== 200) return { ...sample, ok: false, error: `HTTP ${result.status}` };
  if (health?.status !== 'ok') return { ...sample, ok: false, error: `relay status ${health?.status ?? 'missing'}` };
  return { ...sample, ok: true };
}

async function probeMarker(target, timeoutMs) {
  const path = `/.well-known/astation-webapp-build.json?probe=${randomUUID()}`;
  const result = await get(target, path, timeoutMs, { Pragma: 'no-cache' });
  const sample = { probe: 'marker', status: result.status ?? null, ms: result.ms };
  if (result.error) return { ...sample, ok: false, error: result.error };
  if (result.status !== 200) return { ...sample, ok: false, error: `HTTP ${result.status}` };
  const marker = json(result.body);
  if (marker?.version !== 1 || !/^[0-9a-f]{40}$/.test(marker?.source_tree ?? '')) {
    return { ...sample, ok: false, error: 'unknown build marker' };
  }
  return { ...sample, ok: true, source_tree: marker.source_tree };
}

async function probeApi(target, timeoutMs, apiPath, apiStatus) {
  const result = await get(target, apiPath, timeoutMs, { Accept: 'application/json' });
  const sample = { probe: 'api', status: result.status ?? null, ms: result.ms };
  if (result.error) return { ...sample, ok: false, error: result.error };
  return result.status === apiStatus ? { ...sample, ok: true } : { ...sample, ok: false, error: `HTTP ${result.status}` };
}

/** A masked client frame; only control frames are sent, so the payload fits in one length byte. */
export function clientFrame(opcode, payload = Buffer.alloc(0)) {
  if (payload.length > 125) throw new Error('control frame payload too large');
  const mask = randomBytes(4);
  const frame = Buffer.alloc(6 + payload.length);
  frame[0] = 0x80 | opcode;
  frame[1] = 0x80 | payload.length;
  mask.copy(frame, 2);
  for (let index = 0; index < payload.length; index++) frame[6 + index] = payload[index] ^ mask[index % 4];
  return frame;
}

/** Calls onFrame(opcode, payload) for each complete frame and returns the unparsed rest. */
export function parseFrames(buffer, onFrame) {
  let offset = 0;
  while (buffer.length - offset >= 2) {
    const second = buffer[offset + 1];
    let length = second & 0x7f;
    let header = 2;
    if (length === 126) {
      if (buffer.length - offset < 4) break;
      length = buffer.readUInt16BE(offset + 2);
      header = 4;
    } else if (length === 127) {
      if (buffer.length - offset < 10) break;
      const long = buffer.readBigUInt64BE(offset + 2);
      if (long > BigInt(MAX_FRAME)) throw new Error('frame too large');
      length = Number(long);
      header = 10;
    }
    if (length > MAX_FRAME) throw new Error('frame too large');
    const maskLength = second & 0x80 ? 4 : 0;
    const end = offset + header + maskLength + length;
    if (buffer.length < end) break;
    let payload = buffer.subarray(offset + header + maskLength, end);
    if (maskLength) {
      const mask = buffer.subarray(offset + header, offset + header + 4);
      payload = Buffer.from(payload);
      for (let index = 0; index < payload.length; index++) payload[index] ^= mask[index % 4];
    }
    onFrame(buffer[offset] & 0x0f, payload);
    offset = end;
  }
  return buffer.subarray(offset);
}

function upgrade(target, timeoutMs) {
  return new Promise(resolve => {
    const key = randomBytes(16).toString('base64');
    const started = performance.now();
    let done = false;
    const finish = result => {
      if (done) {
        result.socket?.destroy();
        return;
      }
      done = true;
      clearTimeout(timer);
      resolve({ ms: Math.round(performance.now() - started), ...result });
    };
    const { module, options } = transport(target, `/ws?role=astation&code=astation-${randomUUID()}`, {
      Connection: 'Upgrade', Upgrade: 'websocket', 'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': key,
    });
    const request = module.request(options);
    const timer = setTimeout(() => request.destroy(Object.assign(new Error('timeout'), { code: 'TIMEOUT' })), timeoutMs);
    request.on('upgrade', (response, socket, head) => {
      const accept = createHash('sha1').update(key + WS_GUID).digest('base64');
      if (response.statusCode !== 101 || response.headers['sec-websocket-accept'] !== accept) {
        socket.destroy();
        finish({ status: response.statusCode, error: 'invalid upgrade response' });
        return;
      }
      finish({ status: 101, socket, head });
    });
    request.on('response', response => {
      response.resume();
      finish({ status: response.statusCode, error: `HTTP ${response.statusCode}` });
    });
    request.on('error', error => finish({ error: errorCode(error) }));
    request.end();
  });
}

function closeSocket(socket, code = 1000) {
  const payload = Buffer.alloc(2);
  payload.writeUInt16BE(code);
  socket.on('error', () => {});
  socket.setTimeout(2000, () => socket.destroy());
  socket.resume();
  socket.end(clientFrame(0x8, payload));
}

async function probeUpgrade(target, timeoutMs) {
  const result = await upgrade(target, timeoutMs);
  const sample = { probe: 'upgrade', status: result.status ?? null, ms: result.ms };
  if (!result.socket) return { ...sample, ok: false, error: result.error };
  closeSocket(result.socket);
  return { ...sample, ok: true };
}

function authTimedOut(payload) {
  const message = json(payload.toString('utf8'));
  return message?.type === 'relayAuthResult' && message.status === 'rejected' && message.message === 'authentication timed out';
}

/**
 * Resolves once the server or the network ends the link, with the close code
 * and whether the relay ended it for the missing key proof; answers pings.
 */
function hold(socket, head) {
  return new Promise(resolve => {
    let buffer = Buffer.alloc(0);
    let code = null;
    let expired = false;
    const read = chunk => {
      try {
        buffer = parseFrames(Buffer.concat([buffer, chunk]), (opcode, payload) => {
          if (opcode === 0x1 && authTimedOut(payload)) expired = true;
          if (opcode === 0x9 && !socket.writableEnded) socket.write(clientFrame(0xa, payload));
          if (opcode === 0x8 && code === null) {
            code = payload.length >= 2 ? payload.readUInt16BE(0) : 1005;
            if (!socket.writableEnded) socket.end(clientFrame(0x8, payload.subarray(0, 2)));
          }
        });
      } catch {
        socket.destroy();
      }
    };
    socket.on('data', read);
    socket.on('error', () => {});
    socket.once('close', () => resolve({ code: code ?? 1006, expired }));
    if (head?.length) read(head);
  });
}

class HeldLink {
  constructor(index, target, timeoutMs, record, stopped) {
    Object.assign(this, { index, target, timeoutMs, record, stopped });
    this.socket = null;
  }

  async run() {
    let closed = null;
    while (!this.stopped.value) {
      const result = await upgrade(this.target, this.timeoutMs);
      if (this.stopped.value) {
        if (result.socket) closeSocket(result.socket);
        return;
      }
      if (!result.socket) {
        this.record({ probe: 'held', link: this.index, event: 'connect_failed', ok: false,
          status: result.status ?? null, error: result.error, ms: result.ms });
        await this.stopped.sleep(1000);
        continue;
      }
      const opened = performance.now();
      const event = closed === null ? 'connected' : closed.expired ? 'renewed' : 'reconnected';
      this.record({ probe: 'held', link: this.index, event, ok: true, ms: result.ms,
        ...(closed === null ? {} : { after_ms: Math.round(opened - closed.at) }) });
      this.socket = result.socket;
      const { code, expired } = await hold(result.socket, result.head);
      this.socket = null;
      if (this.stopped.value) return;
      closed = { at: performance.now(), expired };
      this.record({ probe: 'held', link: this.index, event: expired ? 'expired' : 'closed', ok: true, code,
        held_ms: Math.round(closed.at - opened) });
      // A link the server ends at once must not turn into a reconnect loop.
      if (closed.at - opened < 1000) await this.stopped.sleep(1000);
    }
  }

  close() {
    if (this.socket) closeSocket(this.socket);
  }
}

function runs(list, key, sample) {
  const last = list.at(-1);
  if (last?.[key] === sample[key]) {
    last.last = sample.t;
    last.samples++;
  } else if (list.length < MAX_RUNS) {
    list.push({ [key]: sample[key], first: sample.t, last: sample.t, samples: 1 });
  } else {
    list.truncated = true;
  }
}

export class Summary {
  constructor({ origin, via }) {
    this.origin = origin;
    this.via = via ?? null;
    this.started = null;
    this.ended = null;
    this.rounds = 0;
    this.failures = 0;
    this.failure_window = null;
    this.probes = {};
    // Run-length lists: during an overlap the frontend source alternates between builds.
    this.sources = [];
    this.builds = [];
    // Drops are closes other than the relay's key-proof expiry; reconnects follow drops.
    this.held = { connected: 0, renewals: 0, drops: 0, close_codes: {}, reconnects: 0, max_reconnect_ms: null, connect_failures: 0 };
  }

  add(sample) {
    this.started ??= sample.t;
    this.ended = sample.t;
    if (sample.ok === false) {
      this.failures++;
      this.failure_window = { first: this.failure_window?.first ?? sample.t, last: sample.t };
    }
    if (sample.probe === 'held') {
      const held = this.held;
      if (sample.event === 'connected') held.connected++;
      if (sample.event === 'renewed') held.renewals++;
      if (sample.event === 'closed') {
        held.drops++;
        held.close_codes[sample.code] = (held.close_codes[sample.code] ?? 0) + 1;
      }
      if (sample.event === 'reconnected') {
        held.reconnects++;
        held.max_reconnect_ms = Math.max(held.max_reconnect_ms ?? 0, sample.after_ms);
      }
      if (sample.event === 'connect_failed') held.connect_failures++;
      return;
    }
    const probe = this.probes[sample.probe] ??= { ok: 0, failed: 0, results: {} };
    probe[sample.ok ? 'ok' : 'failed']++;
    const result = sample.ok ? String(sample.status) : (sample.error ?? String(sample.status));
    probe.results[result] = (probe.results[result] ?? 0) + 1;
    if (sample.source_tree) runs(this.sources, 'source_tree', sample);
    if (sample.build_commit) runs(this.builds, 'build_commit', sample);
  }

  toJSON() {
    const { origin, via, started, ended, rounds, failures, failure_window, probes, sources, builds, held } = this;
    return {
      origin, via, started, ended, rounds, failures, failure_window, probes, held,
      sources: sources.truncated ? [...sources, { truncated: true }] : [...sources],
      builds: builds.truncated ? [...builds, { truncated: true }] : [...builds],
    };
  }
}

/**
 * Samples until `until` resolves (or `rounds` rounds) and returns the summary.
 * Every sample also goes to onSample as one JSON-serializable object.
 */
export async function observe({
  origin,
  via = null,
  intervalMs = 3000,
  timeoutMs = 10_000,
  held = 0,
  apiPath = DEFAULT_API_PATH,
  apiStatus = 401,
  until = new Promise(() => {}),
  rounds = Infinity,
  onSample = () => {},
  now = () => new Date(),
}) {
  const target = { origin: new URL(origin), via: via ? new URL(via) : null };
  const summary = new Summary({ origin, via });
  const record = sample => {
    const line = { t: now().toISOString(), ...sample };
    summary.add(line);
    onSample(line);
  };
  const sleepers = new Set();
  const stopped = {
    value: false,
    sleep: ms => new Promise(resolve => {
      const done = () => {
        clearTimeout(timer);
        sleepers.delete(done);
        resolve();
      };
      const timer = setTimeout(done, ms);
      sleepers.add(done);
    }),
  };
  const wake = () => [...sleepers].forEach(done => done());
  until.then(() => {
    stopped.value = true;
    wake();
  });
  const links = Array.from({ length: held }, (_, index) => new HeldLink(index + 1, target, timeoutMs, record, stopped));
  const linkRuns = links.map(link => link.run());
  let round = 0;
  while (!stopped.value && round < rounds) {
    round++;
    const started = performance.now();
    const samples = await Promise.all([
      probeHealth(target, timeoutMs),
      probeMarker(target, timeoutMs),
      probeApi(target, timeoutMs, apiPath, apiStatus),
      probeUpgrade(target, timeoutMs),
    ]);
    for (const sample of samples) record({ round, ...sample });
    summary.rounds = round;
    const rest = intervalMs - (performance.now() - started);
    if (rest > 0 && !stopped.value && round < rounds) await stopped.sleep(rest);
  }
  stopped.value = true;
  wake();
  for (const link of links) link.close();
  await Promise.all(linkRuns);
  return summary.toJSON();
}

/** A failing command keeps its status; sampling failures fail standalone runs and strict wrapped runs. */
export function exitStatus({ wrapped, commandStatus = 0, failures, strict }) {
  if (wrapped && commandStatus) return commandStatus;
  return failures > 0 && (!wrapped || strict) ? 1 : 0;
}

function describe(sample) {
  const what = sample.probe === 'held' ? `held link ${sample.link} ${sample.event}` : sample.probe;
  const detail = sample.ok === false ? (sample.error ?? `HTTP ${sample.status}`)
    : sample.code !== undefined ? `code ${sample.code}`
      : sample.after_ms !== undefined ? `after ${sample.after_ms} ms`
        : sample.source_tree ?? '';
  return `${sample.t} ${what} ${sample.ok === false ? 'FAILED' : 'ok'} ${detail}`.trim();
}

async function main(argv) {
  let options;
  try {
    options = parseArgs(argv);
  } catch (error) {
    console.error(error.message);
    return 2;
  }
  const out = options.out ? createWriteStream(options.out, { flags: 'a' }) : null;
  let resolveUntil;
  const until = new Promise(resolve => { resolveUntil = resolve; });
  let stopping = false;
  const stop = () => {
    stopping = true;
    resolveUntil();
  };
  const timers = [];
  const later = (ms, action) => timers.push(setTimeout(action, ms).unref());
  let lastSource = null;
  const onSample = sample => {
    out?.write(`${JSON.stringify(sample)}\n`);
    const sourceChanged = sample.source_tree && sample.source_tree !== lastSource;
    if (sample.source_tree) lastSource = sample.source_tree;
    if (sample.ok === false || sample.event === 'closed' || sample.event === 'reconnected' || sourceChanged) {
      console.log(`observer: ${describe(sample)}`);
    }
  };
  let child = null;
  let commandStatus = 0;
  for (const signal of ['SIGINT', 'SIGTERM']) {
    process.once(signal, () => {
      child?.kill(signal);
      stop();
    });
  }
  if (options.command.length) {
    child = spawn(options.command[0], options.command.slice(1), { stdio: 'inherit' });
    child.once('error', error => {
      console.error(`observer: could not run ${options.command[0]}: ${error.message}`);
      commandStatus = 127;
      stop();
    });
    child.once('exit', (code, signal) => {
      commandStatus = code ?? (signal ? 1 : 0);
      if (stopping) return;
      console.log(`observer: command exited with ${code ?? signal}; sampling ${options.settleMs / 1000}s more`);
      later(options.settleMs, stop);
    });
  } else if (options.durationMs) {
    later(options.durationMs, stop);
  }
  console.log(`observer: sampling ${options.origin}${options.via ? ` via ${options.via}` : ''} every ${options.intervalMs / 1000}s` +
    (options.held ? ` with ${options.held} held link(s)` : ''));
  const summary = await observe({ ...options, until, onSample });
  timers.forEach(clearTimeout);
  if (out) await new Promise(resolve => out.end(resolve));
  console.log(JSON.stringify(summary, null, 2));
  return exitStatus({ wrapped: Boolean(child), commandStatus, failures: summary.failures, strict: options.strict });
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  process.exitCode = await main(process.argv.slice(2));
}
