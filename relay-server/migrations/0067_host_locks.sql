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

-- The network check (sections 2 and 3). `link` is the host's latest proved
-- link and `link_network` the keyed hash of the network it comes from;
-- `unlock_network` is that hash as it was at the last reported unlock. Station
-- keeps no address. `copies` is the mark of a second copy.
CREATE TABLE station_host_links (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    host_id TEXT NOT NULL,
    link TEXT,
    link_network BYTEA,
    unlock_network BYTEA,
    unlocked_at_ms BIGINT,
    copies BOOLEAN NOT NULL DEFAULT false,
    PRIMARY KEY (genesis_hash, host_id)
);

-- The key of those hashes: one random value, made by the first replica that
-- needs it and read by both. It never leaves the Station.
CREATE TABLE station_link_key (
    id BOOLEAN PRIMARY KEY DEFAULT true CHECK (id),
    key BYTEA NOT NULL CHECK (octet_length(key) = 32)
);
