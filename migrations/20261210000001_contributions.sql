-- Decision 0008: an entity first pushed with access class "contribute", and the account that pushed
-- it. Every op of such an entity is served as a contribution, and in a shared project a commenter
-- writes only the ones they authored.
CREATE TABLE contributions (
    entity_id  UUID PRIMARY KEY,
    author     UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
