-- Decision 0008: a contribution is recorded in the scope its op was authorized against (a project,
-- or NULL for the author's own data), and served as one only where the receiving account holds the
-- entity in that scope. Keyed by entity and scope, so a pin in one project cannot reach an entity
-- of the same id held anywhere else.
ALTER TABLE contributions ADD COLUMN scope UUID;
UPDATE contributions c SET scope = es.scope
  FROM entity_scopes es
 WHERE es.user_id = c.author AND es.entity = 'todo.sealed' AND es.entity_id = c.entity_id;
ALTER TABLE contributions DROP CONSTRAINT contributions_pkey;
CREATE UNIQUE INDEX contributions_entity_scope_key ON contributions (entity_id, (COALESCE(scope, author)));
