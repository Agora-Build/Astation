import assert from 'node:assert/strict';
import test from 'node:test';
import { deploymentSettingsFromEnv, healthProblems, settingsFromEnv, waitForHealth, verifyAgentChat, verifyFrontendBuild, verifyStoa } from './verify-station.mjs';

const healthy = { status: 'ok', knowledge_store: 'postgres', redis: 'ok', replicas: 2 };

test('a healthy cluster has no problems', () => {
  assert.deepEqual(healthProblems(healthy, { minReplicas: 2, requireRedis: true }), []);
});

test('redis and the replica count are checked', () => {
  assert.deepEqual(healthProblems({ ...healthy, redis: 'disabled', replicas: 1 }, { minReplicas: 2, requireRedis: true }), [
    'relay redis is disabled, expected ok',
    'relay reports 1 live replica(s), expected at least 2',
  ]);
  assert.deepEqual(healthProblems({ ...healthy, redis: 'disabled', replicas: 1 }, { minReplicas: 1, requireRedis: false }), []);
  assert.deepEqual(healthProblems({ ...healthy, knowledge_store: 'memory' }, { minReplicas: 1, requireRedis: true }), [
    'relay knowledge store is memory, expected postgres',
  ]);
  assert.deepEqual(healthProblems({ status: 'draining' }, { minReplicas: 1, requireRedis: false }), [
    'relay status is draining',
    'relay knowledge store is undefined, expected postgres',
    'relay reports 0 live replica(s), expected at least 1',
  ]);
  // Legacy health responses remain accepted when Redis and replica checks are disabled.
  assert.deepEqual(healthProblems({ status: 'ok', knowledge_store: 'postgres' }), []);
  assert.deepEqual(healthProblems({ ...healthy, redis: 'unavailable' }, { requireRedis: true }), [
    'relay redis is unavailable, expected ok',
  ]);
});

test('settings come from the environment', () => {
  assert.deepEqual(settingsFromEnv({}), {
    origin: 'https://station.agora.build',
    minReplicas: 0,
    requireRedis: false,
    expectedCommit: null,
    expectedWebappTree: null,
  });
  assert.deepEqual(
    settingsFromEnv({ STATION_URL: 'https://x.test', STATION_MIN_REPLICAS: '2', STATION_REQUIRE_REDIS: '1' }),
    { origin: 'https://x.test', minReplicas: 2, requireRedis: true, expectedCommit: null, expectedWebappTree: null },
  );
  assert.throws(() => settingsFromEnv({ STATION_MIN_REPLICAS: 'two' }), /STATION_MIN_REPLICAS/);
});

test('deployment requires an explicit HTTPS origin and a valid hosted build gate', () => {
  assert.throws(() => deploymentSettingsFromEnv({}), /STATION_URL is required/);
  for (const origin of ['not a URL', 'http://station.test', 'https://user:password@station.test',
    'https://station.test/path', 'https://station.test?key=value', 'https://station.test#fragment']) {
    assert.throws(() => deploymentSettingsFromEnv({ STATION_URL: origin }), /STATION_URL/);
  }
  const env = { STATION_URL: 'https://station-dev.agora.build', STATION_MIN_REPLICAS: '2', STATION_REQUIRE_REDIS: '1' };
  assert.deepEqual(deploymentSettingsFromEnv(env), {
    origin: env.STATION_URL, minReplicas: 2, requireRedis: true, expectedCommit: null, expectedWebappTree: null,
    hostedAgentApi: 'false', devHostWork: 'false',
  });
  assert.equal(deploymentSettingsFromEnv({ ...env, STATION_HOSTED_AGENT_API: 'true' }).hostedAgentApi, 'true');
  assert.throws(() => deploymentSettingsFromEnv({ ...env, STATION_HOSTED_AGENT_API: '1' }), /STATION_HOSTED_AGENT_API/);
});

test('the dev host-work image requires the dev origin and hosted API', () => {
  const env = { STATION_URL: 'https://station-dev.agora.build', STATION_HOSTED_AGENT_API: 'true', STATION_DEV_HOST_WORK: 'true' };
  assert.equal(deploymentSettingsFromEnv(env).devHostWork, 'true');
  assert.throws(() => deploymentSettingsFromEnv({ ...env, STATION_HOSTED_AGENT_API: 'false' }), /requires/);
  assert.throws(() => deploymentSettingsFromEnv({ ...env, STATION_URL: 'https://station.agora.build' }), /requires/);
  assert.throws(() => deploymentSettingsFromEnv({ ...env, STATION_DEV_HOST_WORK: '1' }), /STATION_DEV_HOST_WORK/);
});

test('build verification is optional and rejects a stale or missing commit', () => {
  const expectedCommit = 'a'.repeat(40);
  assert.deepEqual(healthProblems(healthy), []);
  assert.deepEqual(healthProblems(healthy, { expectedCommit }), [
    `relay build commit is missing, expected ${expectedCommit}`,
  ]);
  assert.deepEqual(healthProblems({ ...healthy, build_commit: 'b'.repeat(40) }, { expectedCommit }), [
    `relay build commit is ${'b'.repeat(40)}, expected ${expectedCommit}`,
  ]);
  assert.deepEqual(healthProblems({ ...healthy, build_commit: expectedCommit }, { expectedCommit }), []);
});

test('expected build settings require a full commit and accept uppercase input', () => {
  assert.equal(settingsFromEnv({ STATION_EXPECTED_COMMIT: ` ${'A'.repeat(40)} ` }).expectedCommit, 'a'.repeat(40));
  assert.equal(settingsFromEnv({ STATION_EXPECTED_COMMIT: ' ' }).expectedCommit, null);
  for (const value of ['main', 'unknown', 'abcdef0', 'g'.repeat(40)]) {
    assert.throws(() => settingsFromEnv({ STATION_EXPECTED_COMMIT: value }), /STATION_EXPECTED_COMMIT/);
  }
});

test('the expected webapp tree must be a full Git object name', () => {
  assert.equal(settingsFromEnv({ STATION_EXPECTED_WEBAPP_TREE: ` ${'E'.repeat(40)} ` }).expectedWebappTree, 'e'.repeat(40));
  assert.equal(settingsFromEnv({ STATION_EXPECTED_WEBAPP_TREE: '' }).expectedWebappTree, null);
  assert.throws(() => settingsFromEnv({ STATION_EXPECTED_WEBAPP_TREE: 'main' }), /STATION_EXPECTED_WEBAPP_TREE/);
});

test('the frontend build marker is read uncached and must match the expected tree', async () => {
  const tree = 'e'.repeat(40);
  const requests = [];
  const marker = body => async (url, init) => {
    requests.push({ url: new URL(url), init });
    return new Response(JSON.stringify(body), { headers: { 'Content-Type': 'application/json' } });
  };
  const log = () => {};
  assert.equal(await verifyFrontendBuild({ origin: 'https://station.test', fetchImpl: marker({ version: 1, source_tree: tree }), log }), tree);
  assert.equal(await verifyFrontendBuild({ origin: 'https://station.test', expectedWebappTree: tree,
    fetchImpl: marker({ version: 1, source_tree: tree }), log }), tree);
  assert.equal(requests[0].url.pathname, '/.well-known/astation-webapp-build.json');
  assert.notEqual(requests[0].url.searchParams.get('probe'), requests[1].url.searchParams.get('probe'));
  assert.equal(requests[0].init.headers['Cache-Control'], 'no-cache');
  assert.equal(requests[0].init.redirect, 'error');
  await assert.rejects(verifyFrontendBuild({ origin: 'https://station.test', expectedWebappTree: tree,
    fetchImpl: marker({ version: 1, source_tree: 'f'.repeat(40) }), log }), /serves webapp tree f+, expected e+/);
  await assert.rejects(verifyFrontendBuild({ origin: 'https://station.test', fetchImpl: marker({ version: 1 }), log }), /malformed/);
  await assert.rejects(verifyFrontendBuild({ origin: 'https://station.test', log,
    fetchImpl: async () => new Response('bad gateway', { status: 502 }) }), /HTTP 502/);
});

test('health waits for the requested build after a rollout', async () => {
  const expectedCommit = 'a'.repeat(40);
  const responses = [
    { ...healthy, build_commit: 'b'.repeat(40) },
    { ...healthy, build_commit: expectedCommit },
  ];
  const logs = [];
  const health = await waitForHealth({
    origin: 'https://station.test', minReplicas: 2, requireRedis: true, expectedCommit,
    fetchImpl: async () => new Response(JSON.stringify(responses.shift())),
    sleep: async () => {}, log: message => logs.push(message), attempts: 2,
  });
  assert.equal(health.build_commit, expectedCommit);
  assert.match(logs[0], /Waiting.*build commit/);
});

test('waitForHealth polls until the cluster is healthy', async () => {
  const responses = [
    new Response('{}', { status: 502 }),
    new Response(JSON.stringify({ ...healthy, replicas: 1 })),
    new Response(JSON.stringify(healthy)),
  ];
  const logs = [];
  const health = await waitForHealth({
    origin: 'https://station.test',
    minReplicas: 2,
    requireRedis: true,
    fetchImpl: async () => responses.shift(),
    sleep: async () => {},
    log: line => logs.push(line),
    attempts: 5,
  });
  assert.equal(health.replicas, 2);
  assert.equal(logs.length, 3);
});

test('waitForHealth gives up', async () => {
  await assert.rejects(
    waitForHealth({
      origin: 'https://station.test',
      minReplicas: 1,
      requireRedis: true,
      fetchImpl: async () => new Response('{}', { status: 503 }),
      sleep: async () => {},
      log: () => {},
      attempts: 2,
    }),
    /did not become healthy: \/health returned HTTP 503/,
  );
});

test('rolling health observes the new build before a continuous mixed-build settle window', async () => {
  const expectedCommit = 'a'.repeat(40), oldCommit = 'b'.repeat(40);
  const samples = [oldCommit, oldCommit, expectedCommit, oldCommit, expectedCommit, oldCommit];
  let clock = 0, calls = 0;
  const result = await waitForHealth({
    origin: 'https://station.test', minReplicas: 2, requireRedis: true,
    expectedCommit, stableForMs: 15_000, allowMixedBuilds: true,
    now: () => clock, sleep: async ms => { clock += ms; }, log() {},
    fetchImpl: async () => {
      calls++;
      return new Response(JSON.stringify({ ...healthy, build_commit: samples.shift() }));
    },
  });
  assert.equal(calls, 6, 'old replicas alone cannot start the settle window');
  assert.equal(clock, 25_000);
  assert.equal(result.build_commit, oldCommit, 'a surviving old build remains healthy during rolling replacement');
});

test('a rollout failure resets both the health window and the observed replacement', async () => {
  for (const failure of ['http', 'fetch', 'replicas']) {
    const expectedCommit = 'a'.repeat(40), oldCommit = 'b'.repeat(40);
    let clock = 0, calls = 0;
    await waitForHealth({
      origin: 'https://station.test', minReplicas: 2, requireRedis: true,
      expectedCommit, stableForMs: 10_000, allowMixedBuilds: true,
      now: () => clock, sleep: async ms => { clock += ms; }, log() {},
      fetchImpl: async () => {
        calls++;
        if (calls === 2) {
          if (failure === 'http') return new Response('', { status: 502 });
          if (failure === 'fetch') throw new Error('connection lost');
          return new Response(JSON.stringify({ ...healthy, replicas: 1 }));
        }
        return new Response(JSON.stringify({ ...healthy,
          build_commit: calls === 1 || calls >= 5 ? expectedCommit : oldCommit }));
      },
    });
    assert.equal(calls, 7, failure);
    assert.equal(clock, 30_000, failure);
  }
});

test('a rolling update cannot pass by serving only the preceding build', async () => {
  await assert.rejects(waitForHealth({
    origin: 'https://station.test', expectedCommit: 'a'.repeat(40),
    stableForMs: 30_000, allowMixedBuilds: true, attempts: 3,
    sleep: async () => {}, log() {},
    fetchImpl: async () => new Response(JSON.stringify({ ...healthy, build_commit: 'b'.repeat(40) })),
  }), /has not been observed/);
});

test('health fetch failures retain the DNS error code', async () => {
  const logs = [];
  await assert.rejects(waitForHealth({
    origin: 'https://station.test',
    fetchImpl: async () => { throw new TypeError('fetch failed', { cause: { code: 'ENOTFOUND' } }); },
    sleep: async () => {}, log: line => logs.push(line), attempts: 1,
  }), /Relay did not become healthy: fetch failed \(ENOTFOUND\)/);
  assert.match(logs[0], /ENOTFOUND/);
});

function chatAsset(path) {
  const values = {
    '/agent/': ['text/html', '<!doctype html><form id="composer"></form>'],
    '/agent/chat.css': ['text/css', ':root { --paper: white; }'],
    '/agent/chat-core.mjs': ['text/javascript', 'export class Conversation {}'],
    '/agent/chat.mjs': ['text/javascript', 'import "./chat-core.mjs";'],
    '/agent/markdown.mjs': ['text/javascript', 'export function renderMarkdown() {}'],
    '/agent/vendor/commonmark.min.js': ['application/javascript', 'commonmark'],
    '/agent/mark.svg': ['image/svg+xml', '<svg></svg>'],
  };
  const [mime, text] = values[path];
  return new Response(text, { headers: {
    'content-type': `${mime}; charset=utf-8`,
    'cache-control': 'no-store', 'referrer-policy': 'no-referrer',
    'x-content-type-options': 'nosniff',
    'content-security-policy': "default-src 'none'; script-src 'self'; connect-src 'none'; frame-ancestors 'none'",
  } });
}

test('production verification checks the chat webapp and every asset on the same origin', async () => {
  const paths = [];
  await verifyAgentChat({ origin: 'https://station.test', log: () => {}, fetchImpl: async (url, options) => {
    assert.equal(url.origin, 'https://station.test');
    assert.equal(options.redirect, 'error');
    paths.push(url.pathname);
    return chatAsset(url.pathname);
  } });
  assert.deepEqual(paths.sort(), ['/agent/', '/agent/chat.css', '/agent/chat-core.mjs', '/agent/chat.mjs', '/agent/markdown.mjs', '/agent/vendor/commonmark.min.js', '/agent/mark.svg'].sort());
});

test('production verification rejects an undeployed page, SPA fallback and wrong JavaScript MIME', async () => {
  for (const broken of [
    () => new Response('Not found', { status: 404 }),
    () => new Response('<!doctype html><html>RTC</html>', { headers: { 'content-type': 'text/html' } }),
    () => new Response('export {}', { headers: { 'content-type': 'application/octet-stream' } }),
  ]) {
    await assert.rejects(verifyAgentChat({ origin: 'https://station.test', log: () => {}, fetchImpl: async url =>
      url.pathname === '/agent/chat.mjs' ? broken() : chatAsset(url.pathname),
    }), /Agent chat/);
  }
});

test('production verification requires the chat webapp privacy headers, CSP and actual page', async () => {
  for (const change of [
    response => response.headers.delete('cache-control'),
    response => response.headers.delete('referrer-policy'),
    response => response.headers.delete('x-content-type-options'),
    response => response.headers.set('content-security-policy', "connect-src 'self'; " + response.headers.get('content-security-policy')),
    response => response.headers.set('content-security-policy', "default-src *; script-src 'unsafe-inline'"),
  ]) {
    await assert.rejects(verifyAgentChat({ origin: 'https://station.test', log: () => {}, fetchImpl: async url => {
      const response = chatAsset(url.pathname);
      if (url.pathname === '/agent/') change(response);
      return response;
    } }), /Agent chat/);
  }
  await assert.rejects(verifyAgentChat({ origin: 'https://station.test', log: () => {}, fetchImpl: async url => {
    const response = chatAsset(url.pathname);
    return url.pathname === '/agent/' ? new Response('<!doctype html><html>RTC</html>', { headers: response.headers }) : response;
  } }), /expected asset/);
});

test('Stoa verification checks the app and its media modules and rejects missing or fallback assets', async () => {
  const assets = {
    '/stoa/': ['text/html', '<main id="stoa-home">Stoa</main>'],
    '/stoa/style.css': ['text/css', '.stoa-home {}'],
    '/stoa/app.mjs': ['text/javascript', 'sessionIdFromPath'],
    '/stoa/session-link.mjs': ['text/javascript', 'sessionIdFromInput'],
    '/stoa/rtc/channel.mjs': ['text/javascript', 'joinChannel'],
    '/stoa/rtc/codec.mjs': ['text/javascript', 'preferredCodec'],
    '/stoa/rtc/screen-share.mjs': ['text/javascript', 'class ScreenPublisher {}'],
  };
  const paths = [];
  const fetchImpl = async (url, options) => {
    assert.equal(url.origin, 'https://station.test');
    assert.equal(options.redirect, 'error');
    paths.push(url.pathname);
    const [mime, text] = assets[url.pathname];
    return new Response(text, { headers: { 'content-type': mime } });
  };
  const settings = { origin: 'https://station.test', log() {}, fetchImpl };
  await verifyStoa(settings);
  assert.deepEqual(paths.sort(), Object.keys(assets).sort());
  for (const response of [
    new Response('Not found', { status: 404 }),
    new Response('<html>Wrong app</html>', { headers: { 'content-type': 'text/html' } }),
    new Response('Wrong module', { headers: { 'content-type': 'text/javascript' } }),
  ]) {
    await assert.rejects(verifyStoa({ ...settings, fetchImpl: async (url, options) =>
      url.pathname === '/stoa/rtc/channel.mjs' ? response : fetchImpl(url, options),
    }), /Stoa/);
  }
});
