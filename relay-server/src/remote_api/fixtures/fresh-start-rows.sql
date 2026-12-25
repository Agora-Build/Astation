-- One row in every table beside a published list ({genesis}), as a database
-- holds them before migration 0068. Test values only.

-- Kept.
INSERT INTO astation_keys (astation_id, public_key, registered_at, last_verified_at) VALUES ('account-test', '04aa', 1, 1);
INSERT INTO account_identities (issuer, subject, principal) VALUES ('https://auth.test', 'alice', 'alice');
-- `tablet` shares the list's data account as a manager; the desks are a merged group.
INSERT INTO astation_accounts (astation_id, agora_user, label, data_account, registered_at, last_seen_at) VALUES
    ('account-test', 'alice', 'Mac', 'account-test', 1, 1),
    ('tablet', 'alice', 'Phone', 'account-test', 1, 1),
    ('desk-a', 'alice', 'Desk A', 'desk-a', 1, 1),
    ('desk-b', 'alice', 'Desk B', 'desk-a', 1, 1);
INSERT INTO account_merge_requests (request_id, agora_user, requester_astation_id, target_astation_id, mode, status, created_at, expires_at)
    VALUES ('merge-1', 'alice', 'desk-b', 'desk-a', 'online', 'completed', 1, 2);
INSERT INTO device_push_tokens (device_id, platform, token, token_digest, generation) VALUES ('account-test', 'fcm', 'token', repeat('a', 64), 'g1');
INSERT INTO station_link_key (key) VALUES (decode(repeat('00', 32), 'hex'));
INSERT INTO station_delegated_recovery (origin, generation, ready, reason) VALUES ('https://station.test', 1, true, 'initialized');
INSERT INTO station_integration_policy (binding, checkpoint) VALUES ('portal', '{}');
INSERT INTO station_integration_feed_poll (binding, not_before) VALUES ('portal', now());
INSERT INTO station_integration_quota (binding, integration_id, second, used) VALUES ('portal', 'i-1', 1, 1);
INSERT INTO station_delegated_availability_fences (issuer, portal_origin, station_origin, account, minimum_cursor)
    VALUES ('https://auth.test', 'https://portal.test', 'https://station.test', '', 1);
INSERT INTO station_delegated_reporting (binding, events) VALUES ('portal', '[]');
INSERT INTO station_delegated_report_resumptions (binding, resume_id) VALUES ('portal', '11111111-1111-4111-8111-111111111111');
INSERT INTO station_delegated_reporting_history (origin, binding, first_generation, evidence_hash, journal)
    VALUES ('https://station.test', 'portal', 1, 'hash', '{}');

-- Ended: a list's hosts.
INSERT INTO station_host_mailboxes (mailbox_id, origin, genesis_hash, recovery_generation, host_id, host_trust_gen)
    VALUES ('mailbox-1', 'https://station.test', '{genesis}', 1, 'host-a', 1);
INSERT INTO station_host_mail (mailbox_id, position, sender, object_id, object_hash, sealed_object, wire_bytes, expires_at)
    VALUES ('mailbox-1', 1, 'host-b', 'object-1', decode(repeat('00', 32), 'hex'), '{}', 1, 1);
INSERT INTO station_host_links (genesis_hash, host_id) VALUES ('{genesis}', 'host-a');
INSERT INTO station_host_locks (genesis_hash, host_id, counter, statement, signature)
    VALUES ('{genesis}', 'host-a', 1, '\x00', decode(repeat('00', 64), 'hex'));
INSERT INTO station_custody_slots (genesis_hash, host_id, device_id, object) VALUES ('{genesis}', 'host-a', 'phone', '\x00');
INSERT INTO station_custody_challenges (challenge, genesis_hash, device_id, expires_at_ms) VALUES ('challenge-1', '{genesis}', 'phone', 1);

-- Ended: a list's credentials.
INSERT INTO cred_directory (genesis_hash, counter, statement, signature, committed_at)
    VALUES ('{genesis}', 1, '\x00', decode(repeat('00', 64), 'hex'), 1);
INSERT INTO cred_manifests (genesis_hash, scope_hmac, counter, kid, statement, signature)
    VALUES ('{genesis}', decode(repeat('00', 32), 'hex'), 1, 'kid', '\x00', decode(repeat('00', 64), 'hex'));
INSERT INTO cred_rows (genesis_hash, scope_hmac, name_hmac, version, kid, value, name, statement, signature)
    VALUES ('{genesis}', decode(repeat('00', 32), 'hex'), decode(repeat('00', 32), 'hex'), 1, 'kid', 'value', 'name', '\x00',
        decode(repeat('00', 64), 'hex'));
INSERT INTO cred_grants (genesis_hash, device_id, grant_type, scope_hmac, kid, dir_counter, statement, signature, encapped_key, ciphertext)
    VALUES ('{genesis}', 'host-a', 'index', '\x', 'kid', 1, '\x00', decode(repeat('00', 64), 'hex'), decode(repeat('00', 32), 'hex'), '\x00');
INSERT INTO cred_devices (genesis_hash, device_id, host_trust_gen, device_pub, certificate, signature, host_channel_pub, nonce_a, nonce_s, uploaded_at)
    VALUES ('{genesis}', 'host-a', 1, decode(repeat('00', 32), 'hex'), '\x00', decode(repeat('00', 64), 'hex'),
        decode(repeat('00', 32), 'hex'), decode(repeat('00', 32), 'hex'), decode(repeat('00', 32), 'hex'), 1);
INSERT INTO cred_fetch_log (genesis_hash, device_id, scope_hmac, name_hmac, version, first_at, last_at, count)
    VALUES ('{genesis}', 'host-a', decode(repeat('00', 32), 'hex'), decode(repeat('00', 32), 'hex'), 1, 1, 1, 1);

-- Ended: a list's managers.
INSERT INTO station_manager_requests (genesis_hash, request_id, retain_until_ms, record) VALUES ('{genesis}', 'request-1', 1, '{}');
INSERT INTO station_manager_handoffs (genesis_hash, target, record) VALUES ('{genesis}', 'tablet', '{}');
INSERT INTO station_manager_presence (genesis_hash, device_id, signed_at_ms, live_until_ms, retain_until_ms) VALUES ('{genesis}', 'account-test', 1, 1, 1);
INSERT INTO station_manager_offers (genesis_hash, offer_id, retain_until_ms, record) VALUES ('{genesis}', 'offer-1', 1, '{}');
INSERT INTO station_manager_account_states (genesis_hash, signer, mode, statement, signature) VALUES ('{genesis}', 'phone', 'on', '\x00', '\x00');
INSERT INTO station_manager_accounts (astation_id, genesis_hash, data_account) VALUES ('tablet', '{genesis}', 'account-test');

-- Ended: push receipts.
INSERT INTO station_outcome_push_outbox (genesis_hash, receipt_hash, receipt, created_at_ms, expires_at_ms) VALUES ('{genesis}', '\x00', '{}', 1, 2);
INSERT INTO station_outcome_push_stages (genesis_hash, receipt_hash, stage, destination_generation, attempt, state, available_at)
    VALUES ('{genesis}', '\x00', 'mobile', 'g1', '11111111-1111-4111-8111-111111111111', 'sent', now());
INSERT INTO station_pending_seens (genesis_hash, receipt_hash, receipt, account_subject, expires_at_ms) VALUES ('{genesis}', '\x00', '{}', 'alice', 1);

-- Ended: rooms and pairing sessions.
INSERT INTO station_room_proofs (station_origin, issuer, genesis_hash, host_id, carrier, room, nonce)
    VALUES ('https://station.test', 'https://auth.test', '{genesis}', 'host-a', 'relay', 'room', decode(repeat('00', 32), 'hex'));
INSERT INTO station_proved_room_owners (station_origin, issuer, genesis_hash, room, account_subject)
    VALUES ('https://station.test', 'https://auth.test', '{genesis}', 'room', 'ab' || repeat('0', 26));
INSERT INTO session_bindings (session_id, astation_id, created_at, last_used_at, host, genesis) VALUES ('session-1', 'account-test', 1, 1, 'host-a', '{genesis}');

-- Ended: a list's Agora.Build binding and its services' keys.
INSERT INTO station_binding_challenges (issuer, station_origin, subject, nonce, challenge, expires_at)
    VALUES ('https://auth.test', 'https://station.test', 'alice', 'nonce-1', '{}', 1);
INSERT INTO station_binding_room_consents (issuer, station_origin, nonce, owner_subject, auth_time, expires_at)
    VALUES ('https://auth.test', 'https://station.test', 'nonce-1', 'alice', 0, 1000);
INSERT INTO station_binding_release_requests (issuer, portal_origin, station_origin, release_id, account, account_id, genesis, binding_id, version)
    VALUES ('https://auth.test', 'https://portal.test', 'https://station.test', 'release-1', 'owner', 'account-test', '{genesis}', 'binding-1', 1);
INSERT INTO station_applied_binding_releases (issuer, portal_origin, station_origin, release_id, account_id, genesis, version, report)
    VALUES ('https://auth.test', 'https://portal.test', 'https://station.test', 'release-1', 'account-test', '{genesis}', 2,
        jsonb_build_object('state', 'binding_changed', 'bindingState', 'released', 'accountId', 'account-test',
            'genesisHash', '{genesis}', 'version', 2));
INSERT INTO station_native_binding_transitions (issuer, portal_origin, station_origin, account_id, genesis, version, nonce, proof_hash, report, retired_routes)
    VALUES ('https://auth.test', 'https://portal.test', 'https://station.test', 'account-test', '{genesis}', 1, 'nonce-1',
        decode(repeat('00', 32), 'hex'),
        jsonb_build_object('state', 'binding_changed', 'bindingState', 'bound', 'accountId', 'account-test',
            'genesisHash', '{genesis}', 'version', 1),
        '[]');
INSERT INTO station_integration_provisioning (binding, integration_id, context) VALUES ('portal', 'i-1', '{"genesis":"{genesis}"}');
INSERT INTO station_service_keys (context, sealed) VALUES ('["station-service-key-v1",{"genesis":"{genesis}"}]', 'sealed');

-- Ended: recovery plans prepared for a list.
INSERT INTO station_delegated_recovery_plans (origin, generation, genesis_hash, plan_id, candidate_feed_id, source_hash, retained)
    VALUES ('https://station.test', 1, '{genesis}', 'plan-1', 'feed-1', 'hash', '{}');
INSERT INTO station_delegated_recovered_stops (plan_id, record_id, record) VALUES ('plan-1', 'record-1', '{}');
INSERT INTO station_delegated_native_recovery (plan_id, evidence_hash, archive) VALUES ('plan-1', 'hash', '{}');
INSERT INTO station_delegated_recovery_memberships (plan_id, seq, membership) VALUES ('plan-1', 1, '{}');
INSERT INTO station_delegated_recovery_signatures (plan_id, record_id, original_record_id, evidence_hash, record, membership_seq)
    VALUES ('plan-1', 'record-1', 'original-1', 'hash', '{}', 1);
INSERT INTO station_delegated_signer_challenges (plan_id, signer, slot, membership_head, challenge, expires_at)
    VALUES ('plan-1', 'phone', 'slot', '{}', '{}', 1);
INSERT INTO station_delegated_signer_reports (plan_id, connection, challenge, submission, submission_hash, accepted_at)
    VALUES ('plan-1', 1, '{}', '{}', 'hash', 1);
INSERT INTO station_delegated_snapshot_stops (plan_id, reconstruction_hash, records) VALUES ('plan-1', 'hash', '[]');
INSERT INTO station_delegated_service_drafts (plan_id, source_hash, bodies, bodies_hash) VALUES ('plan-1', 'hash', '[]', 'hash');
INSERT INTO station_delegated_copy_reservations (plan_id, original_id, manager, principal, review_hash, issued_at)
    VALUES ('plan-1', 'original-1', 'phone', 'alice', 'hash', 1);
INSERT INTO station_delegated_service_components (plan_id, source_hash, bodies_hash, membership_seq, membership_hash, records_hash, records)
    VALUES ('plan-1', 'hash', 'hash', 1, 'hash', 'hash', '[{}]');
INSERT INTO station_delegated_replacement_feeds (plan_id, cut_hash, captured_ms, feed_hash, feed) VALUES ('plan-1', 'hash', 1, 'hash', '{}');
INSERT INTO station_delegated_observed_reservations (origin, account_id, genesis_hash, service_id, key_hash, highest_ms)
    VALUES ('https://station.test', 'account-test', '{genesis}', 'svc-1', 'hash', 1);

-- Ended: the account key's state and the rows sealed under it.
INSERT INTO data_account_encryption (data_account, mode, kid, updated_at) VALUES ('account-test', 'on', '0123abcd', 1);
INSERT INTO project_repos (account_id, repos_hash, sealed) VALUES ('account-test', 'hash', 'sealed');
INSERT INTO vaults (vault_id, work_session_id, created_by) VALUES ('v-1', 'account-test', 'host-a');
INSERT INTO vault_entries (vault_id, entry_no, version, kind, writer_id, content) VALUES ('v-1', 1, 1, 'content', 'host-a', 'sealed');
INSERT INTO memories (id, account_id, scope, content, content_hash, source_agent, source_machine, created_at)
    VALUES ('m-1', 'account-test', 'global', 'sealed', 'hash', 'agent', 'host-a', 1);
INSERT INTO skill_versions (account_id, scope, name, version, files, content_hash, source_agent, source_machine, created_at)
    VALUES ('account-test', 'global', 'skill', 1, '{}', 'hash', 'agent', 'host-a', 1);

-- Ended: the replicas' verifier reports.
INSERT INTO station_verifier_rosters (origin, generation, replicas) VALUES ('https://station.test', 1, '["replica-1"]');
INSERT INTO station_verifier_replicas (origin, replica_id, roster_generation, recovery_generation, connection, connection_generation, highest_inventory, expires_at)
    VALUES ('https://station.test', 'replica-1', 1, 1, 'connection-1', 1, '{}', now());
