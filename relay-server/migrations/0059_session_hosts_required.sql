-- Every binding carries its host and device-list genesis. Bindings made
-- without them are not migrated: their hosts re-pair.
DELETE FROM session_bindings WHERE host IS NULL OR genesis IS NULL;
ALTER TABLE session_bindings ALTER COLUMN host SET NOT NULL;
ALTER TABLE session_bindings ALTER COLUMN genesis SET NOT NULL;
