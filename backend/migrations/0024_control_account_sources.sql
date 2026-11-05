-- Receivables and payables control accounts move only through customer or supplier documents,
-- so every movement belongs to a party balance. A newly posted manual journal, account-level
-- opening, bank adjustment, or any other source that touches one of them is rejected at commit.
-- Reversals of earlier entries stay allowed so history can still be corrected. Existing posted
-- journals are not changed. Only a connection that logged in as the owner role is exempt:
-- PostgreSQL 18 runs a deferred trigger as the SECURITY DEFINER role that queued it, so
-- current_user would exempt every posting function.
CREATE FUNCTION journals_control_source_trigger() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF session_user = 'zoom_migrator'
       OR NEW.state <> 'posted'
       OR NEW.reversal_of_journal_id IS NOT NULL
       OR (TG_OP = 'UPDATE' AND OLD.state = 'posted') THEN
        RETURN NULL;
    END IF;
    IF EXISTS (
        SELECT 1
        FROM journal_lines l
        JOIN control_accounts c ON c.account_id = l.account_id AND c.company_id = NEW.company_id
        WHERE l.journal_id = NEW.id
          AND (
              (c.role = 'accounts_receivable' AND COALESCE(NEW.source_kind, '') NOT IN (
                  'sales_invoice', 'customer_receipt', 'customer_credit', 'customer_charge',
                  'customer_refund', 'party_opening'
              ))
              OR (c.role = 'accounts_payable' AND COALESCE(NEW.source_kind, '') NOT IN (
                  'supplier_bill', 'supplier_payment', 'supplier_credit', 'supplier_charge',
                  'supplier_refund', 'party_opening'
              ))
          )
    ) THEN
        RAISE EXCEPTION 'control_account_requires_document' USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION journals_control_source_trigger() FROM PUBLIC;

CREATE CONSTRAINT TRIGGER journals_control_source
AFTER INSERT OR UPDATE OF state ON journals
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW
EXECUTE FUNCTION journals_control_source_trigger();
