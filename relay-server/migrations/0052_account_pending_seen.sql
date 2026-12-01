-- R9.9 counts pending seens across all device lists owned by one account.
-- Keep the signed bytes in their original root so older replicas see evictions too.
LOCK TABLE remote_recovery_roots IN SHARE ROW EXCLUSIVE MODE;
CREATE TABLE station_pending_seens (
    genesis_hash TEXT NOT NULL REFERENCES remote_recovery_roots(genesis_hash) ON DELETE CASCADE,
    receipt_hash BYTEA NOT NULL,
    receipt JSONB NOT NULL,
    account_subject TEXT NOT NULL,
    arrival BIGINT GENERATED ALWAYS AS IDENTITY,
    expires_at_ms NUMERIC NOT NULL,
    PRIMARY KEY (genesis_hash, receipt_hash)
);
CREATE INDEX station_pending_seens_arrival ON station_pending_seens(account_subject, arrival DESC);

-- A seen initially recorded as pending can be settled by a later hint.
-- Persist that transition, so collecting the hint cannot enqueue the seen again.
CREATE FUNCTION station_settle_pending_seens(push JSONB) RETURNS JSONB
LANGUAGE sql IMMUTABLE STRICT AS $$
    WITH events AS MATERIALIZED (
        SELECT e, e->'ack' AS ack, e#>'{object,body}' AS body, ord
        FROM jsonb_array_elements(push->'events') WITH ORDINALITY AS events(e, ord)
    ), opens AS (
        SELECT ack - ARRAY['kind','state'] AS recipient, (body->>'created_at')::numeric AS created
        FROM events WHERE e @> '{"accepted":true,"code":"accepted","ack":{"kind":"hint","state":"open"}}'
    ), resolutions AS (
        SELECT ack - ARRAY['kind','state'] AS approval
        FROM events WHERE e @> '{"accepted":true,"code":"accepted","ack":{"kind":"hint","state":"resolved"}}'
    )
    SELECT jsonb_set(push, '{events}', jsonb_agg(CASE
        WHEN NOT (s.e @> '{"accepted":true,"code":"pending","ack":{"kind":"seen"}}') THEN s.e
        WHEN r.approval IS NOT NULL THEN jsonb_set(s.e, '{code}', '"ignored_after_resolved"')
        WHEN o.recipient IS NOT NULL THEN jsonb_set(s.e, '{code}', '"applied"')
        ELSE s.e END ORDER BY s.ord))
    FROM events s
    LEFT JOIN resolutions r ON r.approval = s.ack - ARRAY['kind','device_id']
    LEFT JOIN opens o ON o.recipient = s.ack - 'kind' AND o.created = (s.body->>'created_at')::numeric
        AND (s.body->>'seen_at')::numeric BETWEEN o.created - 300000 AND o.created + 1200000
$$;

CREATE FUNCTION station_settle_root_seens() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.state := jsonb_set(NEW.state, '{push}', station_settle_pending_seens(NEW.state->'push'));
    RETURN NEW;
END;
$$;

UPDATE remote_recovery_roots SET state = jsonb_set(state, '{push}', station_settle_pending_seens(state->'push'))
WHERE state#>'{push,events}' @> '[{"code":"pending"},{"ack":{"kind":"hint"}}]';
CREATE TRIGGER station_settle_seen_insert BEFORE INSERT ON remote_recovery_roots
FOR EACH ROW WHEN (NEW.state#>'{push,events}' @> '[{"code":"pending"},{"ack":{"kind":"hint"}}]')
EXECUTE FUNCTION station_settle_root_seens();
CREATE TRIGGER station_settle_seen_update BEFORE UPDATE OF state ON remote_recovery_roots
FOR EACH ROW WHEN (OLD.state->'push' IS DISTINCT FROM NEW.state->'push'
    AND NEW.state#>'{push,events}' @> '[{"code":"pending"},{"ack":{"kind":"hint"}}]')
EXECUTE FUNCTION station_settle_root_seens();

CREATE FUNCTION station_pending_seen_refs(push JSONB)
RETURNS TABLE (receipt JSONB, received_at_ms NUMERIC, expires_at_ms NUMERIC, event_number BIGINT)
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT e->'ack', (e->>'received_at')::numeric,
           least((e->>'retain_until')::numeric, (e#>>'{object,body,created_at}')::numeric + 1200000), ord
    FROM jsonb_array_elements(push->'events') WITH ORDINALITY AS events(e, ord)
    WHERE e @> '{"accepted":true,"code":"pending","ack":{"kind":"seen"}}'
$$;

CREATE FUNCTION station_trim_pending_seens(owner_subject TEXT) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    current_ms NUMERIC := floor(extract(epoch FROM clock_timestamp()) * 1000);
    victim RECORD;
BEGIN
    FOR victim IN
        WITH overflow AS (
            SELECT arrival FROM station_pending_seens
            WHERE account_subject = owner_subject AND expires_at_ms > current_ms
            ORDER BY arrival DESC OFFSET 256
        ), removed AS (
            DELETE FROM station_pending_seens WHERE account_subject = owner_subject
              AND (expires_at_ms <= current_ms OR arrival IN (SELECT arrival FROM overflow))
            RETURNING genesis_hash, receipt
        )
        SELECT genesis_hash, jsonb_agg(receipt) AS receipts FROM removed
        GROUP BY genesis_hash ORDER BY genesis_hash
    LOOP
        UPDATE remote_recovery_roots r SET state = jsonb_set(r.state, '{push,events}', (
            SELECT coalesce(jsonb_agg(e ORDER BY ord), '[]'::jsonb)
            FROM jsonb_array_elements(r.state#>'{push,events}') WITH ORDINALITY AS events(e, ord)
            WHERE NOT (e->>'code' = 'pending' AND victim.receipts @> jsonb_build_array(e->'ack'))
        )), updated_at = now()
        WHERE r.genesis_hash = victim.genesis_hash AND r.account_subject = owner_subject;
    END LOOP;
END;
$$;

-- Earlier versions recorded the original arrival time and array order locally.
-- The root hash breaks historical ties between different lists deterministically.
INSERT INTO station_pending_seens (genesis_hash, receipt_hash, receipt, account_subject, expires_at_ms)
SELECT r.genesis_hash, sha256(convert_to(p.receipt::text, 'UTF8')), p.receipt, r.account_subject, p.expires_at_ms
FROM remote_recovery_roots r CROSS JOIN LATERAL station_pending_seen_refs(r.state->'push') p
ORDER BY p.received_at_ms, r.genesis_hash, p.event_number;
SELECT station_trim_pending_seens(account_subject) FROM (SELECT DISTINCT account_subject FROM station_pending_seens) owners;

CREATE FUNCTION station_sync_pending_seens() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    added BIGINT;
BEGIN
    -- Current writers already own this lock. A rolling-upgrade writer can
    -- arrive holding a root row first; let its host retry without a false ACK.
    IF NOT pg_try_advisory_xact_lock(hashtextextended(NEW.account_subject, TG_RELID::bigint)) THEN
        RAISE serialization_failure USING MESSAGE = 'concurrent account pending-seen update';
    END IF;
    WITH pending AS MATERIALIZED (
        SELECT p.*, sha256(convert_to(p.receipt::text, 'UTF8')) AS receipt_hash
        FROM station_pending_seen_refs(NEW.state->'push') p
    ), removed AS (
        DELETE FROM station_pending_seens saved WHERE saved.genesis_hash = NEW.genesis_hash
          AND NOT EXISTS (SELECT 1 FROM pending p WHERE p.receipt_hash = saved.receipt_hash)
    )
    INSERT INTO station_pending_seens (genesis_hash, receipt_hash, receipt, account_subject, expires_at_ms)
    SELECT NEW.genesis_hash, p.receipt_hash, p.receipt, NEW.account_subject, p.expires_at_ms
    FROM pending p WHERE NOT EXISTS (
        SELECT 1 FROM station_pending_seens saved
        WHERE saved.genesis_hash = NEW.genesis_hash AND saved.receipt_hash = p.receipt_hash
    ) ORDER BY p.event_number;
    GET DIAGNOSTICS added = ROW_COUNT;
    IF added > 0 THEN PERFORM station_trim_pending_seens(NEW.account_subject); END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER station_pending_seen_insert AFTER INSERT ON remote_recovery_roots
FOR EACH ROW WHEN (NEW.state#>'{push,events}' @> '[{"code":"pending"}]')
EXECUTE FUNCTION station_sync_pending_seens();
CREATE TRIGGER station_pending_seen_update AFTER UPDATE OF state ON remote_recovery_roots
FOR EACH ROW WHEN ((OLD.state->'push') IS DISTINCT FROM (NEW.state->'push')
    AND (OLD.state#>'{push,events}' @> '[{"code":"pending"}]'
      OR NEW.state#>'{push,events}' @> '[{"code":"pending"}]'))
EXECUTE FUNCTION station_sync_pending_seens();
