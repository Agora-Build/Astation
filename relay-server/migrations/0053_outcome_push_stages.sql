-- One delivery per signed recipient and SDK schedule stage. Rotating a token
-- can retry a rejection, but cannot repeat a successful stage.
CREATE TABLE station_outcome_push_stages (
    genesis_hash TEXT NOT NULL,
    receipt_hash BYTEA NOT NULL,
    stage TEXT NOT NULL CHECK (stage IN ('desktop_os', 'mobile_immediate', 'mobile')),
    destination_generation TEXT NOT NULL,
    attempt UUID NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('leased', 'sent', 'retry', 'rejected')),
    available_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (genesis_hash, receipt_hash, stage),
    FOREIGN KEY (genesis_hash, receipt_hash)
        REFERENCES station_outcome_push_outbox(genesis_hash, receipt_hash) ON DELETE CASCADE
);
