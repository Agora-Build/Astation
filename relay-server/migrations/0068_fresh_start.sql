-- The fresh start of v0.20.0 (designs/projects/README.md, section 8). Every
-- earlier device list ends here, with all that hangs on one or is sealed under
-- its account key. Nothing is converted, and only the lists' hashes are kept:
-- every device and host pairs once more. Rows that name another table go first,
-- so no delete here depends on a cascade.

-- What a list's hosts left: mail, link and lock statements, unlock custody.
DELETE FROM station_host_mail;
DELETE FROM station_host_mailboxes;
DELETE FROM station_host_links;
DELETE FROM station_host_locks;
DELETE FROM station_custody_challenges;
DELETE FROM station_custody_slots;

-- A list's credentials: statements, grants, host certificates, fetch log.
DELETE FROM cred_fetch_log;
DELETE FROM cred_devices;
DELETE FROM cred_grants;
DELETE FROM cred_rows;
DELETE FROM cred_manifests;
DELETE FROM cred_directory;

-- A list's managers.
DELETE FROM station_manager_account_states;
DELETE FROM station_manager_offers;
DELETE FROM station_manager_presence;
DELETE FROM station_manager_handoffs;
DELETE FROM station_manager_requests;
-- A device that a list made a manager shares that list's data account. It
-- returns to its own, as when a list ends the role (manager_accounts::release).
UPDATE astation_accounts a SET data_account = a.astation_id FROM station_manager_accounts m
    WHERE a.astation_id = m.astation_id AND a.data_account = m.data_account;
DELETE FROM station_manager_accounts;

-- Push receipts kept beside a list.
DELETE FROM station_outcome_push_stages;
DELETE FROM station_outcome_push_outbox;
DELETE FROM station_pending_seens;

-- Rooms proved for a list, and the pairing sessions bound to one.
DELETE FROM station_room_proofs;
DELETE FROM station_proved_room_owners;
DELETE FROM session_bindings;

-- A list's Agora.Build binding at this Station, and its services' keys. What
-- Portal itself provisioned (station_integration_policy) stays.
DELETE FROM station_binding_room_consents;
DELETE FROM station_binding_challenges;
DELETE FROM station_applied_binding_releases;
DELETE FROM station_binding_release_requests;
DELETE FROM station_native_binding_transitions;
DELETE FROM station_integration_provisioning;
DELETE FROM station_service_keys;

-- Recovery plans prepared for a list. The Station's own recovery generation
-- (station_delegated_recovery) and its reporting journal stay.
DELETE FROM station_delegated_replacement_feeds;
DELETE FROM station_delegated_service_components;
DELETE FROM station_delegated_copy_reservations;
DELETE FROM station_delegated_recovery_signatures;
DELETE FROM station_delegated_recovery_memberships;
DELETE FROM station_delegated_service_drafts;
DELETE FROM station_delegated_snapshot_stops;
DELETE FROM station_delegated_signer_reports;
DELETE FROM station_delegated_signer_challenges;
DELETE FROM station_delegated_native_recovery;
DELETE FROM station_delegated_recovered_stops;
DELETE FROM station_delegated_recovery_plans;
DELETE FROM station_delegated_observed_reservations;

-- The lists themselves: entries and head, key backups, host routes, device
-- enrollments, verifier reports, control ledgers and feeds. Only each list's hash
-- is kept: an app from before v0.20.0 sends its old first entry again, and it must
-- not become its account's one list.
CREATE TABLE ended_device_lists (
    genesis_hash TEXT PRIMARY KEY CHECK (genesis_hash ~ '^[0-9a-f]{64}$')
);
INSERT INTO ended_device_lists (genesis_hash) SELECT genesis_hash FROM remote_recovery_roots;
DELETE FROM remote_recovery_roots;

-- The account key's state, and the rows sealed under that key. 0066 emptied
-- the last four; they are emptied again for a database that ran it earlier.
DELETE FROM data_account_encryption;
DELETE FROM project_repos;
DELETE FROM vault_entries;
DELETE FROM vaults;
DELETE FROM memories;
DELETE FROM skill_versions;

-- A replica's verifier inventory may only widen, and verifier version 3 lists
-- fewer actions than before: each replica reports again from nothing.
DELETE FROM station_verifier_replicas;
DELETE FROM station_verifier_rosters;
