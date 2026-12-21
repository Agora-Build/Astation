-- Each native manager's latest signed account state, read by a manager restored
-- from the Recovery Kit. Written under the same list transaction lock as handoffs.
CREATE TABLE station_manager_account_states (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    signer TEXT NOT NULL,
    record JSONB NOT NULL,
    PRIMARY KEY (genesis_hash, signer)
);
