-- Pre-v0.2.0 stabilization indexes and account-purge FK fixes:
-- 1. Index shared `entity_scopes` by `(entity, entity_id)` so `held_by_others` avoids full scans.
-- 2. Make `blobs.uploader_id` nullable with `ON DELETE SET NULL` so purging an uploader's account
--    can keep blobs still referenced by active collaborators in a shared project.
-- 3. Index `contributions(author)` and make `contributions.author` nullable with `ON DELETE SET NULL`
--    so shared-project contribution pins survive their author's account purge.

CREATE INDEX IF NOT EXISTS entity_scopes_entity_id_shared_idx
    ON entity_scopes (entity, entity_id)
    WHERE scope IS NOT NULL;

ALTER TABLE blobs
    ALTER COLUMN uploader_id DROP NOT NULL,
    DROP CONSTRAINT blobs_uploader_id_fkey,
    ADD CONSTRAINT blobs_uploader_id_fkey
        FOREIGN KEY (uploader_id) REFERENCES users(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS contributions_author_idx
    ON contributions (author);

ALTER TABLE contributions
    ALTER COLUMN author DROP NOT NULL,
    DROP CONSTRAINT contributions_author_fkey,
    ADD CONSTRAINT contributions_author_fkey
        FOREIGN KEY (author) REFERENCES users(id) ON DELETE SET NULL;
