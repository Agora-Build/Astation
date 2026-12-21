import { randomUUID } from 'node:crypto';
import { pathToFileURL } from 'node:url';

export function healthProblems(health, { minReplicas = 0, requireRedis = false, expectedCommit = null } = {}) {
  const problems = [];
  if (health.status !== 'ok') problems.push(`relay status is ${health.status}`);
  // Atem Memory sync must be durable in production: an in-memory store
  // (DATABASE_URL missing) would silently lose every account's data on restart.
  if (health.knowledge_store !== 'postgres') {
    problems.push(`relay knowledge store is ${health.knowledge_store}, expected postgres`);
  }
  // Several replicas share rooms and sessions only through Redis.
  if (requireRedis && health.redis !== 'ok') {
    problems.push(`relay redis is ${health.redis ?? 'missing'}, expected ok`);
  }
  // minReplicas 0 = not checked (a relay that predates multi-replica reports no count).
  const replicas = Number(health.replicas ?? 0);
  if (minReplicas > 0 && replicas < minReplicas) {
    problems.push(`relay reports ${replicas} live replica(s), expected at least ${minReplicas}`);
  }
  if (expectedCommit && health.build_commit !== expectedCommit) {
    problems.push(`relay build commit is ${health.build_commit ?? 'missing'}, expected ${expectedCommit}`);
  }
  return problems;
}

export function settingsFromEnv(env = process.env) {
  const raw = env.STATION_MIN_REPLICAS || '0';
  const minReplicas = Number(raw);
  if (!Number.isInteger(minReplicas) || minReplicas < 0) {
    throw new Error(`STATION_MIN_REPLICAS must be a non-negative integer, got ${raw}`);
  }
  const expectedCommit = env.STATION_EXPECTED_COMMIT?.trim().toLowerCase() || null;
  if (expectedCommit && !/^[0-9a-f]{40}$/.test(expectedCommit)) {
    throw new Error('STATION_EXPECTED_COMMIT must be a full 40-character Git commit');
  }
  const expectedWebappTree = env.STATION_EXPECTED_WEBAPP_TREE?.trim().toLowerCase() || null;
  if (expectedWebappTree && !/^[0-9a-f]{40}$/.test(expectedWebappTree)) {
    throw new Error('STATION_EXPECTED_WEBAPP_TREE must be a full 40-character Git tree');
  }
  return {
    origin: env.STATION_URL?.trim() || 'https://station.agora.build',
    minReplicas,
    requireRedis: env.STATION_REQUIRE_REDIS === '1',
    expectedCommit,
    expectedWebappTree,
  };
}

export function deploymentSettingsFromEnv(env = process.env) {
  const origin = env.STATION_URL?.trim();
  if (!origin) throw new Error('STATION_URL is required: set the deployment Station origin in repository variables');
  let url;
  try {
    url = new URL(origin);
  } catch {
    throw new Error('STATION_URL must be an HTTPS origin');
  }
  if (url.protocol !== 'https:' || url.origin !== origin) {
    throw new Error('STATION_URL must be an HTTPS origin without credentials, path, query or fragment');
  }
  const hostedAgentApi = env.STATION_HOSTED_AGENT_API || 'false';
  if (!['true', 'false'].includes(hostedAgentApi)) {
    throw new Error('STATION_HOSTED_AGENT_API must be true or false');
  }
  const devHostWork = env.STATION_DEV_HOST_WORK || 'false';
  if (!['true', 'false'].includes(devHostWork)) throw new Error('STATION_DEV_HOST_WORK must be true or false');
  if (devHostWork === 'true' && (origin !== 'https://station-dev.agora.build' || hostedAgentApi !== 'true')) {
    throw new Error('Dev host work requires station-dev.agora.build and STATION_HOSTED_AGENT_API=true');
  }
  return { ...settingsFromEnv({ ...env, STATION_URL: origin }), hostedAgentApi, devHostWork };
}

async function fetchHealth(origin, fetchImpl) {
  const response = await fetchImpl(new URL('/health', origin), { signal: AbortSignal.timeout(30_000) });
  const health = await response.json().catch(() => ({}));
  return { ok: response.ok, status: response.status, health };
}

/** Poll /health until the cluster is healthy (after a relay deploy). */
export async function waitForHealth({
  origin,
  minReplicas,
  requireRedis,
  expectedCommit = null,
  fetchImpl = fetch,
  sleep = ms => new Promise(resolve => setTimeout(resolve, ms)),
  log = console.log,
  attempts = 36,
  stableForMs = 0,
  allowMixedBuilds = false,
  now = () => performance.now(),
}) {
  if (!Number.isFinite(stableForMs) || stableForMs < 0) throw new Error('stableForMs must be non-negative');
  let last = 'no response';
  let healthySince = null;
  let buildObserved = false;
  for (let attempt = 0; attempt < attempts; attempt++) {
    try {
      const { ok, status, health } = await fetchHealth(origin, fetchImpl);
      const problems = ok
        ? healthProblems(health, { minReplicas, requireRedis,
          expectedCommit: allowMixedBuilds ? null : expectedCommit })
        : [`/health returned HTTP ${status}`];
      if (problems.length === 0) {
        buildObserved ||= !expectedCommit || health.build_commit === expectedCommit;
        if (buildObserved) {
          healthySince ??= now();
          const elapsed = now() - healthySince;
          if (elapsed >= stableForMs) {
            log(`Relay healthy: redis ${health.redis ?? 'n/a'}, ${health.replicas ?? 'n/a'} live replica(s), build ${health.build_commit ?? 'unknown'}; stable for ${Math.floor(elapsed / 1_000)}s`);
            return health;
          }
          last = `healthy for ${Math.floor(elapsed / 1_000)}s, waiting for ${stableForMs / 1_000}s`;
        } else {
          last = `relay build ${expectedCommit} has not been observed`;
        }
      } else {
        last = problems.join('; ');
        healthySince = null;
        buildObserved = false;
      }
    } catch (error) {
      healthySince = null;
      buildObserved = false;
      last = error.message;
      // Node's fetch message omits DNS, connection and TLS failure codes.
      const code = error.cause?.code;
      if (typeof code === 'string' && /^[A-Z][A-Z0-9_]{0,63}$/.test(code)) last += ` (${code})`;
    }
    log(`Waiting for relay health: ${last}`);
    await sleep(5_000);
  }
  throw new Error(`Relay did not become healthy: ${last}`);
}

export async function verifyAgentChat({ origin, fetchImpl = fetch, log = console.log }) {
  const assets = [
    ['/agent/', 'text/html', 'id="composer"'],
    ['/agent/chat.css', 'text/css', '--paper'],
    ['/agent/chat-core.mjs', 'text/javascript', 'class Conversation'],
    ['/agent/chat.mjs', 'text/javascript', 'chat-core.mjs'],
    ['/agent/markdown.mjs', 'text/javascript', 'renderMarkdown'],
    ['/agent/vendor/commonmark.min.js', 'application/javascript', 'commonmark'],
    ['/agent/mark.svg', 'image/svg+xml', '<svg'],
  ];
  await Promise.all(assets.map(async ([path, mime, marker]) => {
    const response = await fetchImpl(new URL(path, origin), {
      redirect: 'error', signal: AbortSignal.timeout(30_000),
    });
    if (!response.ok) throw new Error(`Agent chat ${path} returned HTTP ${response.status}`);
    const contentType = response.headers.get('content-type')?.split(';')[0].trim();
    if (contentType !== mime) throw new Error(`Agent chat ${path} has MIME type ${contentType}, expected ${mime}`);
    if (!response.headers.get('cache-control')?.split(',').map(value => value.trim()).includes('no-store') ||
        response.headers.get('referrer-policy') !== 'no-referrer' ||
        response.headers.get('x-content-type-options') !== 'nosniff') {
      throw new Error(`Agent chat ${path} is missing privacy or MIME protection headers`);
    }
    if (path === '/agent/') {
      const directives = (response.headers.get('content-security-policy') ?? '').split(';').map(value => value.trim());
      for (const directive of ["default-src 'none'", "script-src 'self'", "connect-src 'none'", "frame-ancestors 'none'"]) {
        const name = directive.split(' ')[0];
        // The browser honors the first occurrence of each directive.
        if (directives.find(value => value.split(/\s+/)[0].toLowerCase() === name) !== directive) {
          throw new Error(`Agent chat is missing CSP directive ${directive}`);
        }
      }
    }
    if (!(await response.text()).includes(marker)) throw new Error(`Agent chat ${path} did not return its expected asset`);
    log(`${path}: HTTP ${response.status}, ${mime}`);
  }));
}

export async function verifyStoa({ origin, fetchImpl = fetch, log = console.log }) {
  const assets = [
    ['/stoa/', 'text/html', 'id="stoa-home"'],
    ['/stoa/style.css', 'text/css', '.stoa-home'],
    ['/stoa/app.mjs', 'text/javascript', 'sessionIdFromPath'],
    ['/stoa/session-link.mjs', 'text/javascript', 'sessionIdFromInput'],
    ['/stoa/rtc/channel.mjs', 'text/javascript', 'joinChannel'],
    ['/stoa/rtc/codec.mjs', 'text/javascript', 'preferredCodec'],
    ['/stoa/rtc/screen-share.mjs', 'text/javascript', 'class ScreenPublisher'],
  ];
  await Promise.all(assets.map(async ([path, mime, marker]) => {
    const response = await fetchImpl(new URL(path, origin), {
      redirect: 'error', signal: AbortSignal.timeout(30_000),
    });
    if (!response.ok) throw new Error(`Stoa ${path} returned HTTP ${response.status}`);
    if (response.headers.get('content-type')?.split(';')[0].trim() !== mime) {
      throw new Error(`Stoa ${path} has an incorrect MIME type`);
    }
    if (!(await response.text()).includes(marker)) throw new Error(`Stoa ${path} did not return its expected asset`);
    log(`${path}: HTTP ${response.status}, ${mime}`);
  }));
}

/** The frontend's build marker, uncached; with an expected tree, it must match. */
export async function verifyFrontendBuild({ origin, expectedWebappTree = null, fetchImpl = fetch, log = console.log }) {
  const url = new URL('/.well-known/astation-webapp-build.json', origin);
  url.searchParams.set('probe', randomUUID());
  const response = await fetchImpl(url, {
    headers: { 'Cache-Control': 'no-cache', Pragma: 'no-cache' },
    redirect: 'error', signal: AbortSignal.timeout(30_000),
  });
  if (!response.ok) throw new Error(`Frontend build marker returned HTTP ${response.status}`);
  const marker = await response.json().catch(() => null);
  if (marker?.version !== 1 || !/^[0-9a-f]{40}$/.test(marker?.source_tree ?? '')) {
    throw new Error('Frontend build marker is missing or malformed');
  }
  if (expectedWebappTree && marker.source_tree !== expectedWebappTree) {
    throw new Error(`Frontend serves webapp tree ${marker.source_tree}, expected ${expectedWebappTree}`);
  }
  log(`Frontend webapp tree: ${marker.source_tree}`);
  return marker.source_tree;
}

export async function verifyStation({ origin, minReplicas, requireRedis, expectedCommit = null, expectedWebappTree = null }) {
  for (const path of ['/', '/health']) {
    const response = await fetch(new URL(path, origin), { signal: AbortSignal.timeout(30_000) });
    if (!response.ok) throw new Error(`${path} returned HTTP ${response.status}`);
    if (path === '/health') {
      const health = await response.json();
      const problems = healthProblems(health, { minReplicas, requireRedis, expectedCommit });
      if (problems.length) throw new Error(`Relay health: ${problems.join('; ')}`);
      console.log(
        `Relay health: ${health.status}; vault store: ${health.vault_store}; ` +
          `knowledge store: ${health.knowledge_store}; redis: ${health.redis ?? 'n/a'}; replicas: ${health.replicas ?? 'n/a'}; ` +
          `version: ${health.version ?? 'unknown'}; build: ${health.build_commit ?? 'unknown'}`,
      );
    } else if (!(await response.text()).toLowerCase().includes('<!doctype html>')) {
      throw new Error('Station did not return the webapp HTML');
    }
    console.log(`${path}: HTTP ${response.status}`);
  }

  await Promise.all([verifyFrontendBuild({ origin, expectedWebappTree }), verifyAgentChat({ origin }), verifyStoa({ origin })]);

  for (const path of ['/ws', '//ws']) {
    const url = new URL(origin);
    url.pathname = path;
    url.protocol = url.protocol === 'https:' ? 'wss:' : 'ws:';
    url.searchParams.set('role', 'astation');
    url.searchParams.set('code', `astation-${randomUUID()}`);
    await new Promise((resolve, reject) => {
      const socket = new WebSocket(url);
      const timer = setTimeout(() => {
        reject(new Error('Identity WebSocket connection timed out'));
        socket.close();
      }, 15_000);
      socket.addEventListener('open', () => {
        clearTimeout(timer);
        console.log(`Identity WebSocket ${path}: connected`);
        socket.close();
        resolve();
      }, { once: true });
      socket.addEventListener('error', () => {
        clearTimeout(timer);
        reject(new Error('Identity WebSocket connection failed'));
      }, { once: true });
    });
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const run = async () => {
    if (process.argv.includes('--check-deployment')) {
      const { origin, hostedAgentApi, devHostWork } = deploymentSettingsFromEnv();
      console.log(`Deployment Station: ${origin}; hosted agent API: ${hostedAgentApi}; dev host work: ${devHostWork}`);
      return;
    }
    const settings = settingsFromEnv();
    if (process.argv.includes('--wait-health')) {
      await waitForHealth(settings);
    } else {
      await verifyStation(settings);
    }
  };
  run().catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
