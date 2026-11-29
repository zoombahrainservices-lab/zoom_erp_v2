-- Pending is a project lifecycle status, before Planned.
-- Existing rows stay on their current stage. The check only adds a value.

ALTER TABLE jobs DROP CONSTRAINT jobs_stage_check;

ALTER TABLE jobs
    ADD CONSTRAINT jobs_stage_check
    CHECK (stage IN ('pending', 'planned', 'in_progress', 'done', 'cancelled'));
