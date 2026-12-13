-- The latest sealed manager handoff per target, kept beside the membership root
-- and written under the same list transaction lock as manager requests.
CREATE TABLE station_manager_handoffs (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    target TEXT NOT NULL,
    record JSONB NOT NULL,
    PRIMARY KEY (genesis_hash, target)
);
