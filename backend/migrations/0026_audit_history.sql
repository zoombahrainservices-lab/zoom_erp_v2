-- Events written before this migration have no document columns. The API derives their
-- document from the linked journal or attachment and never fills these columns in later.
ALTER TABLE security_audit_events
    ADD COLUMN document_kind text,
    ADD COLUMN document_id uuid,
    ADD CONSTRAINT security_audit_events_document_check CHECK (
        (document_kind IS NULL) = (document_id IS NULL)
        AND (
            document_kind IS NULL OR document_kind IN (
                'sales_quotation',
                'sales_invoice',
                'customer_receipt',
                'customer_credit',
                'customer_charge',
                'customer_refund',
                'supplier_bill',
                'supplier_payment',
                'supplier_credit',
                'supplier_charge',
                'supplier_refund',
                'direct_expense',
                'party_opening',
                'bank_transfer'
            )
        )
    );

CREATE INDEX security_audit_events_company_time_idx
    ON security_audit_events (company_id, occurred_at DESC, id DESC);

-- The runtime role only appends, including through SECURITY DEFINER functions, so the
-- check uses session_user. Foreign key actions, test cleanup, and restores run as the
-- migrator or a superuser and are allowed.
CREATE FUNCTION security_audit_events_append_only() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF session_user <> 'zoom_migrator'
       AND NOT COALESCE((SELECT rolsuper FROM pg_roles WHERE rolname = session_user), false)
    THEN
        RAISE EXCEPTION 'audit_events_append_only' USING ERRCODE = '42501';
    END IF;
    IF TG_LEVEL = 'STATEMENT' THEN
        RETURN NULL;
    ELSIF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER security_audit_events_no_change
    BEFORE UPDATE OR DELETE ON security_audit_events
    FOR EACH ROW EXECUTE FUNCTION security_audit_events_append_only();

CREATE TRIGGER security_audit_events_no_truncate
    BEFORE TRUNCATE ON security_audit_events
    FOR EACH STATEMENT EXECUTE FUNCTION security_audit_events_append_only();

CREATE FUNCTION security_audit_events_stamp() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF session_user <> 'zoom_migrator'
       AND NOT COALESCE((SELECT rolsuper FROM pg_roles WHERE rolname = session_user), false)
    THEN
        NEW.occurred_at := now();
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER security_audit_events_stamp
    BEFORE INSERT ON security_audit_events
    FOR EACH ROW EXECUTE FUNCTION security_audit_events_stamp();

REVOKE UPDATE, DELETE, TRUNCATE ON security_audit_events FROM zoom_app;

-- The About screen reports the applied schema version.
GRANT SELECT (version, description, installed_on, success, checksum) ON _sqlx_migrations TO zoom_app;
