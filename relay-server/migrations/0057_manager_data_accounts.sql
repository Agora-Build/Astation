-- A device that a signed device list makes a current manager uses that list's data account.
-- Station adds the row when the device registers and removes it when the list ends its manager role.
CREATE TABLE IF NOT EXISTS station_manager_accounts (
    astation_id  TEXT PRIMARY KEY,
    genesis_hash TEXT NOT NULL,
    data_account TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS station_manager_accounts_by_list
    ON station_manager_accounts (genesis_hash);

-- Registration looks up the lists its login subject owns.
CREATE INDEX IF NOT EXISTS remote_recovery_roots_by_subject
    ON remote_recovery_roots (account_subject);
