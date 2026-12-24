-- The host lock (designs/projects/host-lock-station.md). The newest
-- atem-host-lock-v1 statement of each host id of a list, the exact bytes checked
-- at upload. A removed host keeps its row, so its counter never goes back.
CREATE TABLE station_host_locks (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    host_id TEXT NOT NULL,
    counter BIGINT NOT NULL CHECK (counter BETWEEN 1 AND 4611686018427387904),
    statement BYTEA NOT NULL,
    signature BYTEA NOT NULL CHECK (octet_length(signature) = 64),
    PRIMARY KEY (genesis_hash, host_id)
);
