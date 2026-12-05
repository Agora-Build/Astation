-- A new recovery generation starts a new delivery history. Old positions
-- cannot refer to objects admitted after a database restore.
CREATE TABLE station_host_mailboxes (
    mailbox_id TEXT PRIMARY KEY,
    origin TEXT NOT NULL,
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    recovery_generation BIGINT NOT NULL CHECK (recovery_generation > 0),
    host_id TEXT NOT NULL,
    host_trust_gen BIGINT NOT NULL CHECK (host_trust_gen > 0),
    head BIGINT NOT NULL DEFAULT 0 CHECK (head BETWEEN 0 AND 9007199254740991),
    UNIQUE (origin, genesis_hash, recovery_generation, host_id, host_trust_gen)
);

CREATE TABLE station_host_mail (
    mailbox_id TEXT NOT NULL REFERENCES station_host_mailboxes(mailbox_id) ON DELETE CASCADE,
    position BIGINT NOT NULL CHECK (position BETWEEN 1 AND 9007199254740991),
    sender TEXT NOT NULL,
    object_id TEXT NOT NULL,
    object_hash BYTEA NOT NULL CHECK (octet_length(object_hash) = 32),
    sealed_object JSONB NOT NULL,
    wire_bytes INTEGER NOT NULL CHECK (wire_bytes BETWEEN 1 AND 524013),
    expires_at BIGINT NOT NULL CHECK (expires_at > 0),
    PRIMARY KEY (mailbox_id, position),
    UNIQUE (mailbox_id, sender, object_id)
);

CREATE INDEX station_host_mail_expiry ON station_host_mail(expires_at);
