-- A project's repos document (Atem v0.20.0, projects.md section 3): one sealed
-- copy per data account and digest. The Station can't read it; a project entry
-- in the device list names the digest.
CREATE TABLE IF NOT EXISTS project_repos (
    account_id TEXT NOT NULL,
    repos_hash TEXT NOT NULL,
    sealed     TEXT NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (account_id, repos_hash)
);
