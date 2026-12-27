-- Atem v0.20.0 scopes (scopes.md): every memory fact, skill and vault carries
-- four scope fields. The fresh start: these tables begin empty, and nothing
-- converts an earlier row.
DELETE FROM vault_entries;
DELETE FROM vaults;
DELETE FROM memories;
DELETE FROM skill_versions;

-- scope is global, host, project or repo. host holds a host's atem_id, project
-- a project's id, repo the keyed hash of a repo key; each is '' unless its
-- scope uses it. The old project column held the repo hash, machine the host.
ALTER TABLE memories RENAME COLUMN machine TO host;
ALTER TABLE memories RENAME COLUMN project TO repo;
ALTER TABLE memories ADD COLUMN project TEXT NOT NULL DEFAULT '';
DROP INDEX memories_dedup;
CREATE UNIQUE INDEX memories_dedup ON memories
    (account_id, scope, host, project, repo, content_hash)
    WHERE deleted_at IS NULL AND invalid_at IS NULL;

ALTER TABLE skill_versions RENAME COLUMN project TO repo;
ALTER TABLE skill_versions ADD COLUMN host TEXT NOT NULL DEFAULT '';
ALTER TABLE skill_versions ADD COLUMN project TEXT NOT NULL DEFAULT '';
ALTER TABLE skill_versions DROP CONSTRAINT skill_versions_pkey;
ALTER TABLE skill_versions ADD PRIMARY KEY (account_id, scope, host, project, repo, name, version);

ALTER TABLE vaults ADD COLUMN scope   TEXT NOT NULL DEFAULT 'global';
ALTER TABLE vaults ADD COLUMN host    TEXT NOT NULL DEFAULT '';
ALTER TABLE vaults ADD COLUMN project TEXT NOT NULL DEFAULT '';
ALTER TABLE vaults ADD COLUMN repo    TEXT NOT NULL DEFAULT '';
