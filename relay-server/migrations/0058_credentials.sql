-- Atem Credentials (Atem designs/e2e-encryption.md, "What each side stores").
-- The Station keeps only the current signed statements of each device list.
-- Hashes and hmacs are 32 raw bytes; statements are the exact bytes checked at upload.

-- A manager's claim of the host that holds a pairing session (Atem #236).
-- Old clients bind without it; the host routes refuse such a session.
ALTER TABLE session_bindings ADD COLUMN IF NOT EXISTS host TEXT;
ALTER TABLE session_bindings ADD COLUMN IF NOT EXISTS genesis TEXT;

CREATE TABLE cred_directory (
    genesis_hash TEXT PRIMARY KEY REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    counter BIGINT NOT NULL CHECK (counter BETWEEN 1 AND 4611686018427387904),
    statement BYTEA NOT NULL,
    signature BYTEA NOT NULL CHECK (octet_length(signature) = 64),
    committed_at BIGINT NOT NULL
);

-- The newest manifest of every scope ever committed. A scope removed from the
-- directory keeps its row so its counter never restarts; only pinned ones are served.
CREATE TABLE cred_manifests (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    scope_hmac BYTEA NOT NULL CHECK (octet_length(scope_hmac) = 32),
    counter BIGINT NOT NULL CHECK (counter BETWEEN 1 AND 4611686018427387904),
    kid TEXT NOT NULL,
    statement BYTEA NOT NULL,
    signature BYTEA NOT NULL CHECK (octet_length(signature) = 64),
    PRIMARY KEY (genesis_hash, scope_hmac)
);

-- The design's `credentials` table: one current row per scope and name.
CREATE TABLE cred_rows (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    scope_hmac BYTEA NOT NULL CHECK (octet_length(scope_hmac) = 32),
    name_hmac BYTEA NOT NULL CHECK (octet_length(name_hmac) = 32),
    version BIGINT NOT NULL CHECK (version > 0),
    kid TEXT NOT NULL,
    value TEXT NOT NULL,
    name TEXT NOT NULL,
    statement BYTEA NOT NULL,
    signature BYTEA NOT NULL CHECK (octet_length(signature) = 64),
    PRIMARY KEY (genesis_hash, scope_hmac, name_hmac)
);

-- One grant per (device, type, scope, kid): the one of the highest dir_counter.
-- An index grant's scope_hmac is empty.
CREATE TABLE cred_grants (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    grant_type TEXT NOT NULL CHECK (grant_type IN ('index', 'scope')),
    scope_hmac BYTEA NOT NULL CHECK (octet_length(scope_hmac) IN (0, 32)),
    kid TEXT NOT NULL,
    dir_counter BIGINT NOT NULL CHECK (dir_counter BETWEEN 1 AND 4611686018427387904),
    statement BYTEA NOT NULL,
    signature BYTEA NOT NULL CHECK (octet_length(signature) = 64),
    encapped_key BYTEA NOT NULL CHECK (octet_length(encapped_key) = 32),
    ciphertext BYTEA NOT NULL,
    PRIMARY KEY (genesis_hash, device_id, grant_type, scope_hmac, kid)
);
-- A rotation deletes the grants of every device at the kid it replaced.
CREATE INDEX cred_grants_by_kid ON cred_grants (genesis_hash, grant_type, scope_hmac, kid);

-- A host's newest certificate with its ceremony values. Untrusted: a manager
-- seals only to a device key it authenticated itself.
CREATE TABLE cred_devices (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    host_trust_gen BIGINT NOT NULL CHECK (host_trust_gen > 0),
    device_pub BYTEA NOT NULL CHECK (octet_length(device_pub) = 32),
    certificate BYTEA NOT NULL,
    signature BYTEA NOT NULL CHECK (octet_length(signature) = 64),
    host_channel_pub BYTEA NOT NULL CHECK (octet_length(host_channel_pub) = 32),
    nonce_a BYTEA NOT NULL CHECK (octet_length(nonce_a) = 32),
    nonce_s BYTEA NOT NULL CHECK (octet_length(nonce_s) = 32),
    uploaded_at BIGINT NOT NULL,
    PRIMARY KEY (genesis_hash, device_id)
);

-- Which host fetched which version of a value, and when: one entry per (device,
-- scope, name, version) with its first and last fetch and their count, upserted in
-- the value read's transaction. `seq` moves on at each fetch, so a manager paging
-- by it sees every change. No foreign key: a host read must never wait on, or fail
-- with, a device-list update.
CREATE SEQUENCE cred_fetch_log_seq;
CREATE TABLE cred_fetch_log (
    genesis_hash TEXT NOT NULL,
    device_id TEXT NOT NULL,
    scope_hmac BYTEA NOT NULL CHECK (octet_length(scope_hmac) = 32),
    name_hmac BYTEA NOT NULL CHECK (octet_length(name_hmac) = 32),
    version BIGINT NOT NULL CHECK (version > 0),
    first_at BIGINT NOT NULL,
    last_at BIGINT NOT NULL,
    count BIGINT NOT NULL CHECK (count > 0),
    seq BIGINT NOT NULL DEFAULT nextval('cred_fetch_log_seq'),
    PRIMARY KEY (genesis_hash, device_id, scope_hmac, name_hmac, version)
);
ALTER SEQUENCE cred_fetch_log_seq OWNED BY cred_fetch_log.seq;
CREATE INDEX cred_fetch_log_by_list ON cred_fetch_log (genesis_hash, seq);
CREATE INDEX cred_fetch_log_by_age ON cred_fetch_log (last_at);
