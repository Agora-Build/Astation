import { pathToFileURL } from 'node:url';

/** True for a Coolify deploy webhook: an http(s) /api/v1/deploy URL with a uuid. */
export function isCoolifyDeployURL(webhookURL) {
  let url;
  try {
    url = new URL(webhookURL);
  } catch {
    return false;
  }
  return (
    (url.protocol === 'https:' || url.protocol === 'http:') &&
    url.pathname === '/api/v1/deploy' &&
    Boolean(url.searchParams.get('uuid'))
  );
}

export async function deployCoolify({
  webhookURL,
  token,
  fetchImpl = fetch,
  sleep = ms => new Promise(resolve => setTimeout(resolve, ms)),
  log = console.log,
  maxPolls = 90,
}) {
  if (!webhookURL || !token) {
    throw new Error('COOLIFY_WEBHOOK_URL and COOLIFY_API_TOKEN are required');
  }
  if (!isCoolifyDeployURL(webhookURL)) {
    throw new Error('Expected a Coolify /api/v1/deploy?uuid=... URL');
  }
  const webhook = new URL(webhookURL);
  const send = (url, method) => fetchImpl(url, {
    method,
    headers: { Authorization: `Bearer ${token}`, Accept: 'application/json' },
    signal: AbortSignal.timeout(30_000),
    redirect: 'error',
  });
  const read = async response => {
    if (!response.ok) {
      throw new Error(`Coolify API returned HTTP ${response.status}`);
    }
    return response.json();
  };
  const request = async url => read(await send(url, 'GET'));

  // Coolify versions differ on the deploy trigger's method: older ones take
  // GET, and newer ones answer it 405 and take POST.
  let trigger = await send(webhook, 'GET');
  if (trigger.status === 405) {
    await trigger.body?.cancel();
    trigger = await send(webhook, 'POST');
  }
  const queued = await read(trigger);
  const deployments = queued.deployments;
  if (!Array.isArray(deployments) || deployments.length !== 1 || !deployments[0].deployment_uuid) {
    throw new Error('Coolify did not return one queued deployment');
  }
  const uuid = deployments[0].deployment_uuid;
  const statusURL = new URL(`/api/v1/deployments/${encodeURIComponent(uuid)}`, webhook);
  log(`Coolify deployment ${uuid} queued`);
  let previousStatus;
  for (let attempt = 0; attempt < maxPolls; attempt++) {
    const { status } = await request(statusURL);
    if (status !== previousStatus) log(`Coolify deployment status: ${status}`);
    previousStatus = status;
    if (status === 'finished') return uuid;
    if (!['queued', 'in_progress'].includes(status)) {
      throw new Error(`Coolify deployment ended with status: ${status}`);
    }
    await sleep(10_000);
  }
  throw new Error('Timed out waiting for Coolify deployment');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  deployCoolify({
    webhookURL: process.env.COOLIFY_WEBHOOK_URL,
    token: process.env.COOLIFY_API_TOKEN,
  }).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
