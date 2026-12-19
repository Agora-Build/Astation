import assert from "node:assert/strict";
import test from "node:test";

import {
  buildPatchContext,
  extractClaudeReview,
  extractCodexReview,
  extractCodexStream,
  modelEndpoint,
  redactSecrets,
  requestModel,
  reviewEligibility,
  validateTestedPullRequest,
} from "./ai-review.mjs";
import {
  isWorkflowChange,
  isWorkflowFile,
  reviewProviderMarker,
  reviewRequestMarker,
  reviewShaMarker,
} from "./review-automation.mjs";

process.env.EXPECTED_CI_JOBS = "Build macOS|Webapp Tests|Relay Server Tests";
process.env.GITHUB_REPOSITORY = "Agora-Build/Astation";

function validationClient({ files, pull, runOverrides = {}, jobs }) {
  const sha = "a".repeat(40);
  const run = {
    conclusion: "success",
    event: "pull_request",
    head_sha: sha,
    pull_requests: [{ head: { sha }, number: 12 }],
    workflow_id: 100,
    ...runOverrides,
  };
  return {
    client: {
      root: "/repos/Agora-Build/Astation",
      paginate: async () => files,
      request: async (path) => {
        if (path.endsWith("/actions/runs/123")) return run;
        if (path.endsWith("/actions/workflows/ci.yml")) return { id: 100 };
        if (path.endsWith("/pulls/12")) return pull;
        if (path.includes("/actions/runs/123/jobs")) {
          return {
            jobs:
              jobs ||
              ["Build macOS", "Webapp Tests", "Relay Server Tests"].map(
                (name) => ({ conclusion: "success", name }),
              ),
          };
        }
        throw new Error(`Unexpected test API path: ${path}`);
      },
    },
    run,
    sha,
  };
}

test("builds provider endpoints from configured base URLs", () => {
  assert.equal(
    modelEndpoint("claude", "https://v2.vexke.com/api/"),
    "https://v2.vexke.com/api/v1/messages",
  );
  assert.equal(
    modelEndpoint("codex", "https://v2.vexke.com/openai"),
    "https://v2.vexke.com/openai/v1/responses",
  );
});

test("detects only GitHub workflow files", () => {
  assert.equal(isWorkflowFile(".github/workflows/ci.yml"), true);
  assert.equal(isWorkflowFile(".github/scripts/ai-review.mjs"), false);
  assert.equal(isWorkflowFile("src/workflows/example.yml"), false);
  assert.equal(
    isWorkflowChange({
      filename: "ci.yml.disabled",
      previous_filename: ".github/workflows/ci.yml",
    }),
    true,
  );
});

test("extracts text from Claude and Responses API payloads", () => {
  assert.equal(
    extractClaudeReview({ content: [{ type: "text", text: "No findings." }] }),
    "No findings.",
  );
  assert.equal(
    extractCodexReview({
      output: [{ content: [{ type: "output_text", text: "One finding." }] }],
    }),
    "One finding.",
  );
});

test("extracts the completed review from a Responses API stream", () => {
  const stream = [
    "event: response.output_text.delta",
    'data: {"type":"response.output_text.delta","delta":"Partial"}',
    "",
    "event: response.completed",
    'data: {"type":"response.completed","response":{"output":[{"content":[{"type":"output_text","text":"Complete review"}]}]}}',
    "",
    "data: [DONE]",
    "",
  ].join("\n");

  assert.equal(extractCodexStream(stream), "Complete review");
});

test("falls back to Responses API text deltas", () => {
  const stream = [
    'data: {"type":"response.output_text.delta","delta":"One "}',
    "",
    'data: {"type":"response.output_text.delta","delta":"finding."}',
    "",
    "data: [DONE]",
    "",
  ].join("\n");

  assert.equal(extractCodexStream(stream), "One finding.");
});

test("surfaces failed Responses API streams", () => {
  const stream = [
    "event: response.failed",
    'data: {"type":"response.failed","response":{"error":{"message":"model failed"}}}',
    "",
  ].join("\n");

  assert.throws(() => extractCodexStream(stream), /stream failed: model failed/);
});

test("surfaces malformed Responses API streams", () => {
  assert.throws(
    () => extractCodexStream("data: {not-json}\n\n"),
    /malformed streaming event/,
  );
});

test("surfaces JSON error envelopes from the Responses API", () => {
  assert.throws(
    () => extractCodexStream('{"error":{"message":"proxy failed"}}'),
    /codex API failed: proxy failed/,
  );
});

test("redacts runtime credentials before model input or persisted output", () => {
  assert.equal(
    redactSecrets("token=review-secret and review-secret", ["review-secret"]),
    "token=[REDACTED] and [REDACTED]",
  );
});

test("keeps the file summary when patch content is truncated", () => {
  const context = buildPatchContext(
    [
      {
        additions: 100,
        deletions: 0,
        filename: "src/example.js",
        patch: "x".repeat(500),
        status: "modified",
      },
    ],
    100,
  );

  assert.match(context, /modified: src\/example\.js \(\+100 -0\)/);
  assert.match(context, /Patch content truncated/);
});

test("caps oversized changed-file summaries", () => {
  const context = buildPatchContext(
    Array.from({ length: 20 }, (_, index) => ({
      additions: 1,
      deletions: 0,
      filename: `src/${index}-${"long-name".repeat(5)}.js`,
      patch: "+const value = true;",
      status: "added",
    })),
    200,
  );

  assert.match(context, /Changed-file summary truncated/);
  assert.ok(context.length < 400);
});

test("validates the exact successful CI jobs and current PR commit", async () => {
  const sha = "a".repeat(40);
  const files = [
    { additions: 1, deletions: 0, filename: "src/example.js", status: "added" },
  ];
  const { client } = validationClient({
    files,
    pull: {
      changed_files: 1,
      head: { repo: { full_name: "Agora-Build/Astation" }, sha },
      number: 12,
      state: "open",
    },
  });

  const context = await validateTestedPullRequest(client, "123");
  assert.equal(context.pull.number, 12);
  assert.deepEqual(context.files, files);
});

function openPull(sha) {
  return {
    changed_files: 1,
    head: { repo: { full_name: "Agora-Build/Astation" }, sha },
    number: 12,
    state: "open",
  };
}

test("accepts a path-filtered skipped job only after the gate succeeded", async (t) => {
  t.after(() => delete process.env.CI_GATE_JOB);
  process.env.CI_GATE_JOB = "Branch CI Gate";
  const sha = "a".repeat(40);
  const files = [
    { additions: 1, deletions: 0, filename: "relay-server/src/lib.rs", status: "modified" },
  ];
  const filtered = [
    { conclusion: "success", name: "Branch CI Gate" },
    { conclusion: "skipped", name: "Build macOS" },
    { conclusion: "success", name: "Webapp Tests" },
    { conclusion: "success", name: "Relay Server Tests" },
  ];
  const ok = validationClient({ files, pull: openPull(sha), jobs: filtered });
  assert.equal((await validateTestedPullRequest(ok.client, "123")).pull.number, 12);

  const gateFailed = filtered.map((job) =>
    job.name === "Branch CI Gate" ? { ...job, conclusion: "failure" } : job,
  );
  const bad = validationClient({ files, pull: openPull(sha), jobs: gateFailed });
  await assert.rejects(validateTestedPullRequest(bad.client, "123"), /Branch CI Gate/);

  delete process.env.CI_GATE_JOB;
  const noGate = validationClient({ files, pull: openPull(sha), jobs: filtered });
  await assert.rejects(validateTestedPullRequest(noGate.client, "123"), /Build macOS/);
});

test("rejects workflow changes from external pull requests", async () => {
  const files = [
    {
      additions: 1,
      deletions: 0,
      filename: ".github/workflows/ci.yml",
      status: "modified",
    },
  ];
  const sha = "a".repeat(40);
  const { client } = validationClient({
    files,
    pull: {
      changed_files: 1,
      head: { repo: { full_name: "external/fork" }, sha },
      number: 12,
      state: "open",
    },
  });

  await assert.rejects(
    validateTestedPullRequest(client, "123"),
    /External pull requests may not modify workflow files/,
  );
});

test("rejects a partial changed-file listing", async () => {
  const sha = "a".repeat(40);
  const { client } = validationClient({
    files: [],
    pull: {
      changed_files: 1,
      head: { repo: { full_name: "external/fork" }, sha },
      number: 12,
      state: "open",
    },
  });

  await assert.rejects(
    validateTestedPullRequest(client, "123"),
    /refusing a partial policy check and review/,
  );
});

test("validates the tested SHA recorded by an SMT-dispatched CI run", async () => {
  const testedSha = "a".repeat(40);
  const files = [
    { additions: 1, deletions: 0, filename: "src/example.js", status: "added" },
  ];
  const { client } = validationClient({
    files,
    pull: {
      changed_files: 1,
      head: { repo: { full_name: "Agora-Build/Astation" }, sha: testedSha },
      number: 12,
      state: "open",
    },
    runOverrides: {
      event: "workflow_dispatch",
      head_sha: "f".repeat(40),
      pull_requests: [],
    },
  });

  const context = await validateTestedPullRequest(client, "123", {
    headSha: testedSha,
    pullNumber: 12,
  });
  assert.equal(context.run.head_sha, testedSha);
});

test("sends non-agent requests in each provider's native API format", async () => {
  const originalFetch = globalThis.fetch;
  const requests = [];
  globalThis.fetch = async (url, options) => {
    requests.push({ body: JSON.parse(options.body), headers: options.headers, url });
    if (url.endsWith("/v1/messages")) {
      const response = { content: [{ text: "Claude review", type: "text" }] };
      return new Response(JSON.stringify(response), { status: 200 });
    }

    const stream = [
      "event: response.completed",
      'data: {"type":"response.completed","response":{"output":[{"content":[{"type":"output_text","text":"Codex review"}]}]}}',
      "",
      "data: [DONE]",
      "",
    ].join("\n");
    return new Response(stream, {
      headers: { "content-type": "text/event-stream" },
      status: 200,
    });
  };

  try {
    assert.equal(
      await requestModel("claude", "https://gateway/api", "claude-key", "opus", "diff"),
      "Claude review",
    );
    assert.equal(
      await requestModel(
        "codex",
        "https://gateway/openai",
        "codex-key",
        "gpt-6.1-sol",
        "diff",
      ),
      "Codex review",
    );
  } finally {
    globalThis.fetch = originalFetch;
  }

  assert.equal(requests[0].url, "https://gateway/api/v1/messages");
  assert.equal(requests[0].headers["x-api-key"], "claude-key");
  assert.equal(requests[0].body.messages[0].content, "diff");
  assert.equal(requests[0].body.max_tokens, 4_096);
  assert.equal("reasoning" in requests[0].body, false);
  assert.equal(requests[1].url, "https://gateway/openai/v1/responses");
  assert.equal(requests[1].headers.Authorization, "Bearer codex-key");
  assert.equal(requests[1].body.model, "gpt-6.1-sol");
  assert.deepEqual(requests[1].body.reasoning, { effort: "xhigh" });
  assert.equal(requests[1].body.max_output_tokens, 32_768);
  assert.equal(requests[1].body.stream, true);
  assert.match(requests[1].body.instructions, /Review only the pull request metadata/);
  assert.match(requests[1].body.instructions, /Never claim to inspect a checkout/);
  assert.deepEqual(requests[1].body.input, [
    {
      content: "diff",
      role: "user",
      type: "message",
    },
  ]);
});

test("allows a configured reasoning effort for the Codex reviewer", async (t) => {
  let body;
  t.mock.method(globalThis, "fetch", async (_url, options) => {
    body = JSON.parse(options.body);
    return new Response(JSON.stringify({ output_text: "No findings." }));
  });

  assert.equal(
    await requestModel(
      "codex",
      "https://gateway/openai",
      "codex-key",
      "gpt-6.1-sol",
      "diff",
      { reasoningEffort: "high" },
    ),
    "No findings.",
  );
  assert.deepEqual(body.reasoning, { effort: "high" });
});

test("refuses a review that exhausts its reasoning and output budget", () => {
  const stream = [
    'data: {"type":"response.output_text.delta","delta":"Partial review"}',
    "",
    'data: {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}',
    "",
  ].join("\n");

  assert.throws(() => extractCodexStream(stream), /stream failed: max_output_tokens/);
});

test("reviews internal pull requests immediately after CI", () => {
  const sha = "a".repeat(40);
  const result = reviewEligibility({
    comments: [],
    now: Date.parse("2026-07-21T18:00:00Z"),
    provider: "claude",
    pull: {
      draft: false,
      head: { repo: { full_name: "Agora-Build/Astation" } },
    },
    repository: "Agora-Build/Astation",
    run: { head_sha: sha, updated_at: "2026-07-21T17:59:00Z" },
  });

  assert.equal(result.eligible, true);
});

test("delays external Codex and skips automatic external Claude", () => {
  const sha = "b".repeat(40);
  const input = {
    comments: [],
    now: Date.parse("2026-07-21T18:00:00Z"),
    pull: { draft: false, head: { repo: { full_name: "external/fork" } } },
    repository: "Agora-Build/Astation",
    run: { head_sha: sha, updated_at: "2026-07-21T16:00:01Z" },
    stabilityHours: 3,
  };

  assert.equal(reviewEligibility({ ...input, provider: "codex" }).eligible, false);
  assert.equal(reviewEligibility({ ...input, provider: "claude" }).eligible, false);
  assert.equal(
    reviewEligibility({
      ...input,
      now: Date.parse("2026-07-21T19:00:01Z"),
      provider: "codex",
    }).eligible,
    true,
  );
  assert.equal(
    reviewEligibility({
      ...input,
      now: Date.parse("2026-07-21T19:00:01Z"),
      provider: "claude",
    }).eligible,
    false,
  );
});

test("@smt review overrides external delay and draft status", () => {
  const sha = "c".repeat(40);
  const comments = [
    {
      body: reviewRequestMarker(sha, "manual"),
      user: { login: "github-actions[bot]" },
    },
  ];
  const result = reviewEligibility({
    comments,
    now: Date.parse("2026-07-21T18:00:00Z"),
    provider: "claude",
    pull: { draft: true, head: { repo: { full_name: "external/fork" } } },
    repository: "Agora-Build/Astation",
    run: { head_sha: sha, updated_at: "2026-07-21T17:59:00Z" },
    stabilityHours: 3,
  });

  assert.equal(result.eligible, true);
});

test("deduplicates a provider review for the same commit", () => {
  const sha = "d".repeat(40);
  const comments = [
    {
      body: `${reviewProviderMarker("codex")}\n${reviewShaMarker(sha)}`,
      user: { login: "github-actions[bot]" },
    },
  ];
  const result = reviewEligibility({
    comments,
    provider: "codex",
    pull: {
      draft: false,
      head: { repo: { full_name: "Agora-Build/Astation" } },
    },
    repository: "Agora-Build/Astation",
    run: { head_sha: sha, updated_at: "2026-07-21T17:00:00Z" },
  });

  assert.equal(result.eligible, false);
  assert.match(result.reason, /already reviewed/);
});
