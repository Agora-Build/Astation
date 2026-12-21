-- A current manager's offer of manager access to one enrolled device, and the first
-- signed answer. Written under the same list transaction lock as manager requests.
CREATE TABLE station_manager_offers (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    offer_id TEXT NOT NULL,
    retain_until_ms BIGINT NOT NULL,
    record JSONB NOT NULL,
    PRIMARY KEY (genesis_hash, offer_id)
);

CREATE INDEX station_manager_offers_expiry ON station_manager_offers (retain_until_ms);
