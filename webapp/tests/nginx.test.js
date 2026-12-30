const assert = require("assert");
const fs = require("fs");
const path = require("path");

const config = fs.readFileSync(path.join(__dirname, "..", "nginx.conf"), "utf8");
const healthLocation = config.match(/location\s*=\s*\/health\s*\{([\s\S]*?)\}/);

assert.ok(healthLocation, "nginx must proxy the exact /health path");
assert.match(
  healthLocation[1],
  /proxy_pass\s+http:\/\/\$station_relay;/,
  "/health must use the relay upstream",
);
assert.match(
  healthLocation[1],
  /proxy_set_header\s+X-Forwarded-Proto\s+\$scheme;/,
  "/health must preserve the public request scheme",
);

for (const path of ["ws", "health"]) {
  const location = config.match(
    new RegExp(`location\\s*=\\s*\\/${path}\\s*\\{([\\s\\S]*?)\\}`),
  );
  assert.ok(location, `nginx must proxy the exact /${path} path`);
  assert.match(
    location[1],
    /proxy_next_upstream\s+error\s+timeout\s+http_502\s+http_503;/,
    `/${path} must move on to another relay replica when one refuses, fails or drains`,
  );
}

const remoteChannel = config.match(/location\s+~\s+\^\/api\/remote\/v1\/\(channels\|talk\)\$\s*\{([^}]+)\}/);
assert.ok(remoteChannel, "the native channel and a discussion need a WebSocket proxy");
assert.match(remoteChannel[1], /proxy_http_version\s+1\.1;/);
assert.match(remoteChannel[1], /proxy_set_header\s+Upgrade\s+\$http_upgrade;/);
assert.match(remoteChannel[1], /proxy_set_header\s+Connection\s+\$station_agent_connection;/);
assert.match(remoteChannel[1], /proxy_pass\s+http:\/\/\$station_relay;/,
  "forward the original URI including the genesis and host query");
assert.doesNotMatch(remoteChannel[1], /proxy_pass_request_headers\s+off|proxy_set_header\s+Authorization/i,
  "forward the native caller's Authorization header");

assert.match(
  config,
  /resolver\s+127\.0\.0\.11\s+valid=1s/,
  "nginx must promptly refresh replaced relay addresses",
);
assert.match(
  config,
  /set\s+\$station_relay\s+\$\{STATION_RELAY_UPSTREAM\};/,
  "nginx must resolve the relay alias for each request's own peer list",
);
assert.doesNotMatch(config, /upstream\s+station_relay_upstream|\szone\s/,
  "a live DNS refresh must not invalidate a shared peer generation during retry");
assert.match(config, /resolver_timeout\s+1s;/,
  "DNS lookup must fit inside the client connection budget");
const wsLocation = config.match(/location\s*=\s*\/ws\s*\{([\s\S]*?)\}/);
assert.match(wsLocation[1], /proxy_pass\s+http:\/\/\$station_relay;/,
  "forward the original URI including the role and code query");

const vaultRewrite = config.match(/location\s+~\s+\^\/api\/vault\/\[\^\/\]\+\/encryption\$\s*\{([^}]+)\}/);
assert.ok(vaultRewrite, "a migration's vault rewrite needs its own body limit");
assert.match(vaultRewrite[1], /client_max_body_size\s+16m;/, "the relay's VAULT_REWRITE_BODY_LIMIT");
assert.match(vaultRewrite[1], /proxy_request_buffering\s+off;/, "the relay authenticates before it reads the body");
assert.match(vaultRewrite[1], /proxy_pass\s+http:\/\/\$station_relay;/);

const credCommit = config.match(
  /location\s+~\s+\^\/api\/remote\/v1\/logs\/\[0-9a-f\]\+\/cred\/\(commit\|grants\)\$\s*\{([^}]+)\}/,
);
assert.ok(credCommit, "a credential commit needs its own body limit");
assert.match(credCommit[1], /client_max_body_size\s+16m;/, "the relay's MAX_COMMIT");
assert.match(credCommit[1], /proxy_request_buffering\s+off;/, "the relay checks the login before it reads the body");
assert.match(credCommit[1], /proxy_pass\s+http:\/\/\$station_relay;/);

console.log("nginx proxy tests passed");

// /metrics is scraped from each relay container directly; it must never be
// reachable through nginx (it would leak operational info).
const metricsLocation = config.match(/location\s*=\s*\/metrics\s*\{([\s\S]*?)\}/);
assert.ok(metricsLocation, "nginx must answer /metrics explicitly");
assert.match(metricsLocation[1], /return\s+404\s*;/, "/metrics must be 404 at nginx");
assert.ok(
  !/proxy_pass[^;]*metrics/.test(config),
  "nginx must not proxy /metrics to the relay",
);

const chatLocation = config.match(/location\s+\/agent\/\s*\{([\s\S]*?)\}/);
assert.ok(chatLocation, "nginx must serve Agent from the webapp image");
assert.match(chatLocation[1], /try_files\s+\$uri\s+\$uri\/\s+=404;/);
assert.doesNotMatch(chatLocation[1], /proxy_pass|\/index\.html/);
assert.match(chatLocation[1], /add_header\s+Content-Security-Policy\s+"default-src 'none';/);
assert.match(config, /types\s*\{\s*text\/javascript\s+mjs;/);
assert.match(config, /location\s*=\s*\/agent\s*\{[^}]*return\s+308\s+\/agent\/\$is_args\$args;/);
assert.match(config, /location\s+\/stoa\/session\/\s*\{\s*try_files\s+\/stoa\/index\.html\s+=404;/);
