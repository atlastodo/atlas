-- An owner demoted by a claim of their project while their account was scheduled for deletion
-- (`POST /projects/:id/claim-ownership`); cancelling the deletion makes them an owner again. Any
-- other change of their role clears it.
ALTER TABLE project_members ADD COLUMN demoted_by_claim BOOLEAN NOT NULL DEFAULT FALSE;
