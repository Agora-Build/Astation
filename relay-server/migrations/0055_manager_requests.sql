-- Older Station replicas may rewrite the membership checkpoint during a rollout.
-- Keep promotion decisions outside that JSON, under the same list transaction lock.
CREATE TABLE station_manager_requests (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    request_id TEXT NOT NULL,
    retain_until_ms BIGINT NOT NULL,
    record JSONB NOT NULL,
    PRIMARY KEY (genesis_hash, request_id)
);

CREATE INDEX station_manager_requests_expiry ON station_manager_requests (retain_until_ms);
