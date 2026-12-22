-- K rotation v2: each manager's signed atem-account-state-v2, one per mode. A
-- stored state moves its list's encryption replica in the same transaction.
-- v1 states are dropped with their table: no compatibility.
DROP TABLE IF EXISTS station_manager_account_states;
CREATE TABLE station_manager_account_states (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    signer TEXT NOT NULL,
    mode TEXT NOT NULL CHECK (mode IN ('enabling', 'on')),
    statement BYTEA NOT NULL,
    signature BYTEA NOT NULL,
    PRIMARY KEY (genesis_hash, signer, mode)
);

-- There is no disabling any more. Such a replica returns to off (no key yet),
-- from which a manager's v2 state for the newest k_backup's first kid moves it.
DELETE FROM data_account_encryption WHERE mode = 'disabling';
ALTER TABLE data_account_encryption DROP CONSTRAINT IF EXISTS data_account_encryption_mode_check;
ALTER TABLE data_account_encryption ADD CONSTRAINT data_account_encryption_mode_check
    CHECK (mode IN ('enabling', 'on'));
