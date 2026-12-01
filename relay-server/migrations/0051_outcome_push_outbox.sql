-- A worker can discover accepted alerts across recovery roots without copying
-- their sealed envelopes. The root remains the source for revalidation.
CREATE TABLE station_outcome_push_outbox (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    receipt_hash BYTEA NOT NULL,
    receipt JSONB NOT NULL,
    created_at_ms BIGINT NOT NULL,
    expires_at_ms BIGINT NOT NULL,
    PRIMARY KEY (genesis_hash, receipt_hash)
);

CREATE INDEX station_outcome_push_outbox_expiry ON station_outcome_push_outbox(expires_at_ms);

-- These are committed verifier dispositions. The hash is a bounded, local
-- database key for the full JSONB receipt, including its signed recipient.
CREATE FUNCTION station_outcome_push_refs(push JSONB)
RETURNS TABLE (receipt_hash BYTEA, receipt JSONB, created_at_ms BIGINT, expires_at_ms BIGINT)
LANGUAGE sql STABLE STRICT AS $$
    SELECT sha256(convert_to((event->'ack')::text, 'UTF8')), event->'ack',
           (event#>>'{object,body,created_at}')::bigint,
           (event#>>'{object,body,expires_at}')::bigint
    FROM jsonb_array_elements(push->'events') AS event
    WHERE event @> '{"accepted":true,"code":"accepted","ack":{"kind":"outcome_unknown"}}'
$$;

CREATE FUNCTION station_sync_outcome_push_outbox() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- Also covers old Station binaries writing the same verified event format
    -- during rolling replacement. Ordinary membership and route writes skip it.
    WITH current_refs AS MATERIALIZED (
        SELECT * FROM station_outcome_push_refs(NEW.state->'push')
    ), removed AS (
        DELETE FROM station_outcome_push_outbox o
        WHERE o.genesis_hash = NEW.genesis_hash
          AND NOT EXISTS (SELECT 1 FROM current_refs r WHERE r.receipt_hash = o.receipt_hash)
    )
    INSERT INTO station_outcome_push_outbox
        (genesis_hash, receipt_hash, receipt, created_at_ms, expires_at_ms)
    SELECT NEW.genesis_hash, r.* FROM current_refs r
    WHERE NOT EXISTS (
        SELECT 1 FROM station_outcome_push_outbox o
        WHERE o.genesis_hash = NEW.genesis_hash AND o.receipt_hash = r.receipt_hash
          AND (o.created_at_ms, o.expires_at_ms) = (r.created_at_ms, r.expires_at_ms)
    )
    ON CONFLICT (genesis_hash, receipt_hash) DO UPDATE
        SET created_at_ms = EXCLUDED.created_at_ms, expires_at_ms = EXCLUDED.expires_at_ms;
    RETURN NULL;
END;
$$;

CREATE TRIGGER station_outcome_push_insert AFTER INSERT ON remote_recovery_roots
FOR EACH ROW WHEN (NEW.state ? 'push')
EXECUTE FUNCTION station_sync_outcome_push_outbox();
CREATE TRIGGER station_outcome_push_update AFTER UPDATE OF state ON remote_recovery_roots
FOR EACH ROW WHEN ((OLD.state->'push') IS DISTINCT FROM (NEW.state->'push'))
EXECUTE FUNCTION station_sync_outcome_push_outbox();

INSERT INTO station_outcome_push_outbox
    (genesis_hash, receipt_hash, receipt, created_at_ms, expires_at_ms)
SELECT root.genesis_hash, r.* FROM remote_recovery_roots root
CROSS JOIN LATERAL station_outcome_push_refs(root.state->'push') r;
