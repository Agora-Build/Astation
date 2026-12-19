-- Unlock custody: one host's copy for one custodian, the exact bytes the
-- host's custody_put carried. Not tied to a recovery generation: a restored
-- Station keeps serving the copies it holds.
CREATE TABLE station_custody_slots (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    host_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    object BYTEA NOT NULL CHECK (octet_length(object) BETWEEN 1 AND 16384),
    PRIMARY KEY (genesis_hash, host_id, device_id)
);

-- A custodian's single-use challenge for reading its own copies.
CREATE TABLE station_custody_challenges (
    challenge TEXT PRIMARY KEY,
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    expires_at_ms BIGINT NOT NULL
);

CREATE INDEX station_custody_challenges_device
    ON station_custody_challenges(genesis_hash, device_id);
