-- Projects are now groups (Atem's groups.md). GROUP is an SQL keyword, so the
-- column that holds a row's group is group_id.
ALTER TABLE project_repos RENAME TO group_repos;
ALTER INDEX project_repos_pkey RENAME TO group_repos_pkey;
ALTER TABLE memories RENAME COLUMN project TO group_id;
ALTER TABLE skill_versions RENAME COLUMN project TO group_id;
ALTER TABLE vaults RENAME COLUMN project TO group_id;
