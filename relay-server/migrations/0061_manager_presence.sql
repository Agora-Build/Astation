-- Desktop managers report presence, so manager request notices reach an active
-- desktop first. Written under the same list transaction lock as the requests.
CREATE TABLE station_manager_presence (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    signed_at_ms BIGINT NOT NULL,
    live_until_ms BIGINT NOT NULL,
    retain_until_ms BIGINT NOT NULL,
    PRIMARY KEY (genesis_hash, device_id)
);

CREATE INDEX station_manager_presence_expiry ON station_manager_presence (retain_until_ms);
