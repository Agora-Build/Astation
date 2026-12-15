import assert from 'node:assert/strict';
import test from 'node:test';
import { deployCoolify, isCoolifyDeployURL } from './deploy-coolify.mjs';

function harness(responses) {
  const requests = [];
  return {
    requests,
    options: {
      webhookURL: 'https://coolify.example/api/v1/deploy?uuid=station',
      token: 'test-token',
      sleep: async () => {},
      log: () => {},
      fetchImpl: async (url, options) => {
        requests.push({ url: String(url), ...options });
        assert.ok(responses.length, 'Unexpected API request');
        return responses.shift();
      },
    },
  };
}
const json = body => new Response(JSON.stringify(body));
const queued = () => json({ deployments: [{ deployment_uuid: 'deployment-123' }] });

test('authenticates deployment and waits for successful completion', async () => {
  const { requests, options } = harness([
    queued(), json({ status: 'queued' }), json({ status: 'in_progress' }), json({ status: 'finished' }),
  ]);
  assert.equal(await deployCoolify(options), 'deployment-123');
  assert.equal(requests.length, 4);
  assert.ok(requests.every(request => request.method === 'GET'));
  assert.equal(requests[1].url, 'https://coolify.example/api/v1/deployments/deployment-123');
  for (const request of requests) {
    assert.equal(request.headers.Authorization, 'Bearer test-token');
    assert.equal(request.redirect, 'error');
  }
});

test('triggers with POST when Coolify refuses GET', async () => {
  const { requests, options } = harness([
    new Response('Method Not Allowed', { status: 405 }), queued(), json({ status: 'finished' }),
  ]);
  assert.equal(await deployCoolify(options), 'deployment-123');
  assert.deepEqual(requests.map(request => request.method), ['GET', 'POST', 'GET']);
  assert.equal(requests[1].url, 'https://coolify.example/api/v1/deploy?uuid=station');
  assert.equal(requests[1].headers.Authorization, 'Bearer test-token');
});

test('does not retry a trigger refused for another reason', async () => {
  const { requests, options } = harness([new Response('Forbidden', { status: 403 })]);
  await assert.rejects(deployCoolify(options), /HTTP 403/);
  assert.equal(requests.length, 1);
});

test('fails when Coolify rejects authentication', async () => {
  const { options } = harness([new Response('Unauthenticated', { status: 401 })]);
  await assert.rejects(deployCoolify(options), /HTTP 401/);
});

test('does not treat a failed or cancelled deployment as success', async () => {
  for (const status of ['failed', 'cancelled-by-user']) {
    const { options } = harness([queued(), json({ status })]);
    await assert.rejects(deployCoolify(options), new RegExp(status));
  }
});

test('rejects an empty queue and bounds deployment waiting', async () => {
  const empty = harness([json({ deployments: [] })]);
  await assert.rejects(deployCoolify(empty.options), /did not return one queued deployment/);
  const pending = harness([queued(), json({ status: 'in_progress' })]);
  await assert.rejects(deployCoolify({ ...pending.options, maxPolls: 1 }), /Timed out/);
});

test('recognizes Coolify deploy webhook URLs', () => {
  assert.ok(isCoolifyDeployURL('https://coolify.example/api/v1/deploy?uuid=abc&force=false'));
  for (const url of [
    'https://coolify.example/api/v1/deploy',
    'https://coolify.example/api/v1/deploy?uuid=',
    'https://coolify.example/deploy?uuid=abc',
    'ftp://coolify.example/api/v1/deploy?uuid=abc',
    'not a url',
    '',
    undefined,
  ]) {
    assert.equal(isCoolifyDeployURL(url), false, String(url));
  }
});
