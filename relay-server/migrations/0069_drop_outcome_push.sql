-- v0.20.0 hosts send no outcome_unknown hints: the provider queue kept for
-- them (0051, 0053) goes, with the triggers that filled it.
DROP TRIGGER station_outcome_push_update ON remote_recovery_roots;
DROP TRIGGER station_outcome_push_insert ON remote_recovery_roots;
DROP FUNCTION station_sync_outcome_push_outbox();
DROP FUNCTION station_outcome_push_refs(JSONB);
DROP TABLE station_outcome_push_stages;
DROP TABLE station_outcome_push_outbox;
