-- Deleting a user clears that person's journal references. That maintenance
-- update must not rewrite posted amounts, dates, or descriptions.
-- The application role still cannot update a posted or cancelled journal.

CREATE OR REPLACE FUNCTION journals_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.state = 'posted' AND current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF TG_OP = 'INSERT' AND NEW.state = 'posted' AND current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE'
       AND current_user = 'zoom_migrator'
       AND NEW.company_id IS NOT DISTINCT FROM OLD.company_id
       AND NEW.accounting_date IS NOT DISTINCT FROM OLD.accounting_date
       AND NEW.description IS NOT DISTINCT FROM OLD.description
       AND NEW.reference IS NOT DISTINCT FROM OLD.reference
       AND NEW.state IS NOT DISTINCT FROM OLD.state
       AND NEW.version IS NOT DISTINCT FROM OLD.version
       AND NEW.created_at IS NOT DISTINCT FROM OLD.created_at
       AND NEW.posted_number IS NOT DISTINCT FROM OLD.posted_number
       AND NEW.posted_at IS NOT DISTINCT FROM OLD.posted_at
       AND NEW.reversal_of_journal_id IS NOT DISTINCT FROM OLD.reversal_of_journal_id
       AND NEW.reversal_reason IS NOT DISTINCT FROM OLD.reversal_reason
    THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF OLD.state = 'posted' OR OLD.state = 'cancelled' THEN
            RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
        END IF;
        IF NEW.state = 'posted' AND current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
        END IF;
        IF NEW.company_id IS DISTINCT FROM OLD.company_id
           OR NEW.created_by IS DISTINCT FROM OLD.created_by
           OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
            RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
