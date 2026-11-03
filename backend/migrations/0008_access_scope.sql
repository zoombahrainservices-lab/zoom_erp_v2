-- Business groups, legal-company links, business verticals, and scoped access.
-- A business group (workspace) membership grants no accounting access.
-- Accounting access is a company membership plus either an explicit
-- all-verticals grant or a list of selected verticals. Existing memberships
-- keep their role but receive no vertical grant. Existing records stay
-- unassigned (vertical_id NULL); only members granted all verticals see them.
-- Existing companies stay unlinked until an administrator links them.
-- A document's vertical is copied to its journal when it posts and cannot
-- change after the document leaves draft. A receipt can only be allocated to
-- invoices in the same vertical.

CREATE TABLE business_groups (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT business_groups_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 120
    )
);

CREATE UNIQUE INDEX business_groups_name_lower_key ON business_groups (lower(name));

CREATE TABLE business_group_administrators (
    group_id uuid NOT NULL REFERENCES business_groups (id) ON DELETE CASCADE,
    user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    granted_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (group_id, user_id)
);

ALTER TABLE companies ADD COLUMN business_group_id uuid REFERENCES business_groups (id);
CREATE INDEX companies_business_group_idx ON companies (business_group_id);

CREATE TABLE business_verticals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    code text NOT NULL,
    name text NOT NULL,
    active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT business_verticals_code_check CHECK (code ~ '^[A-Za-z0-9-]{1,12}$'),
    CONSTRAINT business_verticals_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 120
    )
);

CREATE UNIQUE INDEX business_verticals_code_key ON business_verticals (company_id, lower(code));

CREATE FUNCTION business_verticals_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id THEN
        RAISE EXCEPTION 'vertical_company_immutable' USING ERRCODE = '23514';
    END IF;
    IF lower(NEW.code) IS DISTINCT FROM lower(OLD.code) THEN
        RAISE EXCEPTION 'vertical_code_immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER business_verticals_guard
BEFORE UPDATE ON business_verticals
FOR EACH ROW
EXECUTE FUNCTION business_verticals_guard();

ALTER TABLE company_memberships
    ADD COLUMN all_verticals boolean NOT NULL DEFAULT false,
    ADD COLUMN granted_by uuid REFERENCES users (id) ON DELETE SET NULL,
    ADD COLUMN updated_at timestamptz NOT NULL DEFAULT now();

CREATE TABLE membership_verticals (
    user_id uuid NOT NULL,
    company_id uuid NOT NULL,
    vertical_id uuid NOT NULL,
    granted_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, vertical_id),
    FOREIGN KEY (user_id, company_id)
        REFERENCES company_memberships (user_id, company_id) ON DELETE CASCADE,
    FOREIGN KEY (company_id, vertical_id)
        REFERENCES business_verticals (company_id, id) ON DELETE CASCADE
);

CREATE INDEX membership_verticals_member_idx ON membership_verticals (user_id, company_id);

ALTER TABLE journals ADD COLUMN vertical_id uuid;
ALTER TABLE journals ADD CONSTRAINT journals_vertical_fkey
    FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id);
CREATE INDEX journals_vertical_idx ON journals (company_id, vertical_id);

ALTER TABLE sales_quotations ADD COLUMN vertical_id uuid;
ALTER TABLE sales_quotations ADD CONSTRAINT sales_quotations_vertical_fkey
    FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id);
CREATE INDEX sales_quotations_vertical_idx ON sales_quotations (company_id, vertical_id);

ALTER TABLE sales_invoices ADD COLUMN vertical_id uuid;
ALTER TABLE sales_invoices ADD CONSTRAINT sales_invoices_vertical_fkey
    FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id);
CREATE INDEX sales_invoices_vertical_idx ON sales_invoices (company_id, vertical_id);

ALTER TABLE customer_receipts ADD COLUMN vertical_id uuid;
ALTER TABLE customer_receipts ADD CONSTRAINT customer_receipts_vertical_fkey
    FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id);
CREATE INDEX customer_receipts_vertical_idx ON customer_receipts (company_id, vertical_id);

ALTER TABLE receipt_allocations ADD COLUMN vertical_id uuid;
ALTER TABLE receipt_allocations ADD CONSTRAINT receipt_allocations_vertical_fkey
    FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id);

-- Set only by the *_in_vertical posting functions below, for the length of
-- one call inside one transaction.
CREATE FUNCTION posting_vertical() RETURNS uuid
LANGUAGE sql
STABLE
AS $$
    SELECT NULLIF(current_setting('zoom.posting_vertical', true), '')::uuid;
$$;

CREATE FUNCTION journals_assign_vertical() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.reversal_of_journal_id IS NOT NULL THEN
        NEW.vertical_id := (
            SELECT vertical_id FROM journals WHERE id = NEW.reversal_of_journal_id
        );
    ELSIF NEW.source_kind = 'sales_invoice' THEN
        NEW.vertical_id := (SELECT vertical_id FROM sales_invoices WHERE id = NEW.source_id);
    ELSIF NEW.source_kind IN ('opening', 'customer_receipt') THEN
        NEW.vertical_id := posting_vertical();
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER journals_assign_vertical
BEFORE INSERT ON journals
FOR EACH ROW
EXECUTE FUNCTION journals_assign_vertical();

CREATE FUNCTION lock_vertical_after_draft() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.vertical_id IS DISTINCT FROM OLD.vertical_id AND OLD.state <> 'draft' THEN
        RAISE EXCEPTION 'vertical_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION lock_vertical_always() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.vertical_id IS DISTINCT FROM OLD.vertical_id THEN
        RAISE EXCEPTION 'vertical_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER journals_lock_vertical
BEFORE UPDATE ON journals
FOR EACH ROW
EXECUTE FUNCTION lock_vertical_after_draft();

CREATE TRIGGER sales_quotations_lock_vertical
BEFORE UPDATE ON sales_quotations
FOR EACH ROW
EXECUTE FUNCTION lock_vertical_after_draft();

CREATE TRIGGER sales_invoices_lock_vertical
BEFORE UPDATE ON sales_invoices
FOR EACH ROW
EXECUTE FUNCTION lock_vertical_after_draft();

CREATE TRIGGER customer_receipts_lock_vertical
BEFORE UPDATE ON customer_receipts
FOR EACH ROW
EXECUTE FUNCTION lock_vertical_always();

CREATE TRIGGER receipt_allocations_lock_vertical
BEFORE UPDATE ON receipt_allocations
FOR EACH ROW
EXECUTE FUNCTION lock_vertical_always();

CREATE FUNCTION sales_invoices_assign_vertical() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.source_quotation_id IS NOT NULL THEN
        NEW.vertical_id := (
            SELECT vertical_id FROM sales_quotations WHERE id = NEW.source_quotation_id
        );
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_invoices_assign_vertical
BEFORE INSERT ON sales_invoices
FOR EACH ROW
EXECUTE FUNCTION sales_invoices_assign_vertical();

CREATE FUNCTION customer_receipts_assign_vertical() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.vertical_id := posting_vertical();
    RETURN NEW;
END;
$$;

CREATE TRIGGER customer_receipts_assign_vertical
BEFORE INSERT ON customer_receipts
FOR EACH ROW
EXECUTE FUNCTION customer_receipts_assign_vertical();

CREATE FUNCTION receipt_allocations_assign_vertical() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    receipt_vertical uuid;
    invoice_vertical uuid;
BEGIN
    SELECT vertical_id INTO receipt_vertical FROM customer_receipts WHERE id = NEW.receipt_id;
    SELECT vertical_id INTO invoice_vertical FROM sales_invoices WHERE id = NEW.invoice_id;
    IF receipt_vertical IS DISTINCT FROM invoice_vertical THEN
        RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
    END IF;
    NEW.vertical_id := receipt_vertical;
    RETURN NEW;
END;
$$;

CREATE TRIGGER receipt_allocations_assign_vertical
BEFORE INSERT ON receipt_allocations
FOR EACH ROW
EXECUTE FUNCTION receipt_allocations_assign_vertical();

CREATE FUNCTION require_active_vertical(p_company uuid, p_vertical uuid) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_vertical IS NULL THEN
        RETURN;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM business_verticals
        WHERE id = p_vertical AND company_id = p_company AND active
    ) THEN
        RAISE EXCEPTION 'vertical_unavailable' USING ERRCODE = '23514';
    END IF;
END;
$$;

CREATE FUNCTION post_customer_receipt_in_vertical(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_amount numeric,
    p_reference text,
    p_description text,
    p_allocations jsonb,
    p_vertical uuid
) RETURNS TABLE (receipt_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_receipt uuid;
    v_journal uuid;
    v_number text;
    v_found uuid;
BEGIN
    PERFORM require_active_vertical(p_company, p_vertical);
    PERFORM set_config('zoom.posting_vertical', COALESCE(p_vertical::text, ''), true);
    SELECT posted.receipt_id, posted.journal_id, posted.document_number
    INTO v_receipt, v_journal, v_number
    FROM post_customer_receipt(
        p_company, p_actor, p_key, p_organization, p_date, p_cash_account,
        p_amount, p_reference, p_description, p_allocations
    ) AS posted;
    PERFORM set_config('zoom.posting_vertical', '', true);
    SELECT receipts.vertical_id INTO v_found FROM customer_receipts receipts WHERE receipts.id = v_receipt;
    IF v_found IS DISTINCT FROM p_vertical THEN
        RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
    END IF;
    receipt_id := v_receipt;
    journal_id := v_journal;
    document_number := v_number;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION post_opening_balance_in_vertical(
    p_company uuid,
    p_actor uuid,
    p_account uuid,
    p_date date,
    p_debit numeric,
    p_credit numeric,
    p_key text,
    p_vertical uuid
) RETURNS TABLE (journal_id uuid, posted_number bigint, journal_state text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_journal uuid;
    v_number bigint;
    v_state text;
    v_found uuid;
BEGIN
    PERFORM require_active_vertical(p_company, p_vertical);
    PERFORM set_config('zoom.posting_vertical', COALESCE(p_vertical::text, ''), true);
    SELECT posted.journal_id, posted.posted_number, posted.journal_state
    INTO v_journal, v_number, v_state
    FROM post_opening_balance(
        p_company, p_actor, p_account, p_date, p_debit, p_credit, p_key
    ) AS posted;
    PERFORM set_config('zoom.posting_vertical', '', true);
    SELECT entries.vertical_id INTO v_found FROM journals entries WHERE entries.id = v_journal;
    IF v_found IS DISTINCT FROM p_vertical THEN
        RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
    END IF;
    journal_id := v_journal;
    posted_number := v_number;
    journal_state := v_state;
    RETURN NEXT;
END;
$$;

-- Administration. Each function checks the actor's authority itself, so the
-- runtime role never writes identity tables directly.
-- Authority: 'platform' (platform administrator), 'group' (administrator of
-- the company's business group), 'company_all' / 'company_selected'
-- (company administrator with all or selected verticals), or NULL.
CREATE FUNCTION company_admin_authority(p_actor uuid, p_company uuid) RETURNS text
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    actor_platform boolean;
    member_role text;
    member_all boolean;
BEGIN
    SELECT is_platform_admin INTO actor_platform
    FROM users
    WHERE id = p_actor AND disabled_at IS NULL;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF actor_platform THEN
        RETURN 'platform';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM companies
        JOIN business_group_administrators admins
          ON admins.group_id = companies.business_group_id
        WHERE companies.id = p_company AND admins.user_id = p_actor
    ) THEN
        RETURN 'group';
    END IF;
    SELECT role, all_verticals INTO member_role, member_all
    FROM company_memberships
    WHERE user_id = p_actor AND company_id = p_company;
    IF member_role = 'company_administrator' THEN
        RETURN CASE WHEN member_all THEN 'company_all' ELSE 'company_selected' END;
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION admin_record(
    p_event text,
    p_actor uuid,
    p_target uuid,
    p_company uuid,
    p_detail text
) RETURNS void
LANGUAGE sql
AS $$
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, target_user_id, company_id, detail
    ) VALUES (p_event, 'success', p_actor, p_target, p_company, left(p_detail, 200));
$$;

CREATE FUNCTION admin_target_within_scope(p_actor uuid, p_target uuid, p_company uuid)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
    SELECT NOT EXISTS (
        SELECT 1 FROM company_memberships
        WHERE user_id = p_target AND company_id = p_company AND all_verticals
    )
    AND NOT EXISTS (
        SELECT 1 FROM membership_verticals target
        WHERE target.user_id = p_target
          AND target.company_id = p_company
          AND NOT EXISTS (
              SELECT 1 FROM membership_verticals mine
              WHERE mine.user_id = p_actor
                AND mine.company_id = p_company
                AND mine.vertical_id = target.vertical_id
          )
    );
$$;

CREATE FUNCTION admin_set_membership(
    p_actor uuid,
    p_target uuid,
    p_company uuid,
    p_role text,
    p_all_verticals boolean,
    p_verticals uuid[]
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    authority text;
    selected uuid[];
BEGIN
    authority := company_admin_authority(p_actor, p_company);
    IF authority IS NULL THEN
        RAISE EXCEPTION 'admin_forbidden' USING ERRCODE = '23514';
    END IF;
    IF p_actor = p_target THEN
        RAISE EXCEPTION 'self_change' USING ERRCODE = '23514';
    END IF;
    IF p_role IS NULL OR p_role NOT IN ('company_administrator', 'accountant', 'viewer') THEN
        RAISE EXCEPTION 'role_invalid' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM users WHERE id = p_target AND disabled_at IS NULL) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    selected := ARRAY(SELECT DISTINCT unnest(COALESCE(p_verticals, ARRAY[]::uuid[])));
    IF p_all_verticals AND cardinality(selected) > 0 THEN
        RAISE EXCEPTION 'vertical_grant_shape' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM unnest(selected) AS chosen(vertical_id)
        WHERE NOT EXISTS (
            SELECT 1 FROM business_verticals
            WHERE id = chosen.vertical_id AND company_id = p_company AND active
        )
    ) THEN
        RAISE EXCEPTION 'vertical_unavailable' USING ERRCODE = '23514';
    END IF;
    IF authority = 'company_selected' THEN
        IF p_all_verticals
           OR EXISTS (
               SELECT 1 FROM unnest(selected) AS chosen(vertical_id)
               WHERE NOT EXISTS (
                   SELECT 1 FROM membership_verticals mine
                   WHERE mine.user_id = p_actor
                     AND mine.company_id = p_company
                     AND mine.vertical_id = chosen.vertical_id
               )
           )
           OR NOT admin_target_within_scope(p_actor, p_target, p_company)
        THEN
            RAISE EXCEPTION 'outside_scope' USING ERRCODE = '23514';
        END IF;
    END IF;

    INSERT INTO company_memberships (user_id, company_id, role, all_verticals, granted_by)
    VALUES (p_target, p_company, p_role, p_all_verticals, p_actor)
    ON CONFLICT (user_id, company_id) DO UPDATE
    SET role = EXCLUDED.role,
        all_verticals = EXCLUDED.all_verticals,
        granted_by = EXCLUDED.granted_by,
        updated_at = now();
    DELETE FROM membership_verticals
    WHERE user_id = p_target AND company_id = p_company AND NOT (vertical_id = ANY(selected));
    INSERT INTO membership_verticals (user_id, company_id, vertical_id, granted_by)
    SELECT p_target, p_company, chosen, p_actor FROM unnest(selected) AS chosen
    ON CONFLICT DO NOTHING;
    PERFORM admin_record(
        'membership_granted', p_actor, p_target, p_company,
        'role ' || p_role || '; verticals '
            || CASE WHEN p_all_verticals THEN 'all' ELSE cardinality(selected)::text || ' selected' END
    );
END;
$$;

CREATE FUNCTION admin_revoke_membership(p_actor uuid, p_target uuid, p_company uuid) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    authority text;
BEGIN
    authority := company_admin_authority(p_actor, p_company);
    IF authority IS NULL THEN
        RAISE EXCEPTION 'admin_forbidden' USING ERRCODE = '23514';
    END IF;
    IF p_actor = p_target THEN
        RAISE EXCEPTION 'self_change' USING ERRCODE = '23514';
    END IF;
    IF authority = 'company_selected'
       AND NOT admin_target_within_scope(p_actor, p_target, p_company) THEN
        RAISE EXCEPTION 'outside_scope' USING ERRCODE = '23514';
    END IF;
    DELETE FROM company_memberships WHERE user_id = p_target AND company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    PERFORM admin_record('membership_revoked', p_actor, p_target, p_company, 'membership revoked');
END;
$$;

CREATE FUNCTION admin_save_vertical(
    p_actor uuid,
    p_company uuid,
    p_vertical uuid,
    p_code text,
    p_name text,
    p_active boolean
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    authority text;
    saved uuid;
BEGIN
    authority := company_admin_authority(p_actor, p_company);
    IF authority IS NULL OR authority = 'company_selected' THEN
        RAISE EXCEPTION 'admin_forbidden' USING ERRCODE = '23514';
    END IF;
    IF p_vertical IS NULL THEN
        INSERT INTO business_verticals (company_id, code, name, active)
        VALUES (p_company, btrim(p_code), btrim(p_name), COALESCE(p_active, true))
        RETURNING id INTO saved;
        PERFORM admin_record('vertical_created', p_actor, NULL, p_company, 'vertical ' || btrim(p_code));
    ELSE
        UPDATE business_verticals
        SET name = btrim(p_name), active = COALESCE(p_active, active)
        WHERE id = p_vertical AND company_id = p_company
        RETURNING id INTO saved;
        IF saved IS NULL THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        PERFORM admin_record('vertical_updated', p_actor, NULL, p_company, 'vertical updated');
    END IF;
    RETURN saved;
END;
$$;

CREATE FUNCTION admin_create_group(p_actor uuid, p_name text) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    saved uuid;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM users WHERE id = p_actor AND is_platform_admin AND disabled_at IS NULL
    ) THEN
        RAISE EXCEPTION 'admin_forbidden' USING ERRCODE = '23514';
    END IF;
    INSERT INTO business_groups (name) VALUES (btrim(p_name)) RETURNING id INTO saved;
    PERFORM admin_record('business_group_created', p_actor, NULL, NULL, 'business group created');
    RETURN saved;
END;
$$;

CREATE FUNCTION admin_link_company(p_actor uuid, p_company uuid, p_group uuid) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    current_group uuid;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM users WHERE id = p_actor AND is_platform_admin AND disabled_at IS NULL
    ) THEN
        RAISE EXCEPTION 'admin_forbidden' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM business_groups WHERE id = p_group) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    SELECT business_group_id INTO current_group FROM companies WHERE id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF current_group IS NOT NULL THEN
        RAISE EXCEPTION 'company_already_linked' USING ERRCODE = '23514';
    END IF;
    UPDATE companies SET business_group_id = p_group WHERE id = p_company;
    PERFORM admin_record('company_linked', p_actor, NULL, p_company, 'company linked to business group');
END;
$$;

CREATE FUNCTION admin_set_group_administrator(
    p_actor uuid,
    p_group uuid,
    p_target uuid,
    p_grant boolean
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM users WHERE id = p_actor AND is_platform_admin AND disabled_at IS NULL
    ) THEN
        RAISE EXCEPTION 'admin_forbidden' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM business_groups WHERE id = p_group)
       OR NOT EXISTS (SELECT 1 FROM users WHERE id = p_target AND disabled_at IS NULL) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF p_grant THEN
        INSERT INTO business_group_administrators (group_id, user_id, granted_by)
        VALUES (p_group, p_target, p_actor)
        ON CONFLICT DO NOTHING;
        PERFORM admin_record('group_administrator_granted', p_actor, p_target, NULL, 'group administrator granted');
    ELSE
        DELETE FROM business_group_administrators WHERE group_id = p_group AND user_id = p_target;
        PERFORM admin_record('group_administrator_revoked', p_actor, p_target, NULL, 'group administrator revoked');
    END IF;
END;
$$;

CREATE FUNCTION admin_create_company(p_actor uuid, p_name text, p_group uuid) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    saved uuid;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM users WHERE id = p_actor AND is_platform_admin AND disabled_at IS NULL
    ) AND NOT EXISTS (
        SELECT 1 FROM business_group_administrators admins
        JOIN users ON users.id = admins.user_id
        WHERE admins.group_id = p_group AND admins.user_id = p_actor AND users.disabled_at IS NULL
    ) THEN
        RAISE EXCEPTION 'admin_forbidden' USING ERRCODE = '23514';
    END IF;
    IF p_group IS NOT NULL AND NOT EXISTS (SELECT 1 FROM business_groups WHERE id = p_group) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    INSERT INTO companies (name, business_group_id) VALUES (btrim(p_name), p_group) RETURNING id INTO saved;
    PERFORM admin_record('company_created', p_actor, NULL, saved, 'company created');
    RETURN saved;
END;
$$;

CREATE FUNCTION admin_create_user(p_actor uuid, p_username text, p_password_hash text) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    saved uuid;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM users WHERE id = p_actor AND is_platform_admin AND disabled_at IS NULL
    ) AND NOT EXISTS (
        SELECT 1 FROM business_group_administrators WHERE user_id = p_actor
    ) AND NOT EXISTS (
        SELECT 1 FROM company_memberships
        WHERE user_id = p_actor AND role = 'company_administrator'
    ) THEN
        RAISE EXCEPTION 'admin_forbidden' USING ERRCODE = '23514';
    END IF;
    IF p_password_hash IS NULL OR p_password_hash NOT LIKE '$argon2id$%' THEN
        RAISE EXCEPTION 'password_hash_invalid' USING ERRCODE = '23514';
    END IF;
    INSERT INTO users (username, password_hash) VALUES (p_username, p_password_hash)
    RETURNING id INTO saved;
    PERFORM admin_record('user_created', p_actor, saved, NULL, 'user created');
    RETURN saved;
END;
$$;

REVOKE ALL ON FUNCTION posting_vertical() FROM PUBLIC;
REVOKE ALL ON FUNCTION require_active_vertical(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_customer_receipt_in_vertical(uuid, uuid, text, uuid, date, uuid, numeric, text, text, jsonb, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_opening_balance_in_vertical(uuid, uuid, uuid, date, numeric, numeric, text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION company_admin_authority(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_record(text, uuid, uuid, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_target_within_scope(uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_set_membership(uuid, uuid, uuid, text, boolean, uuid[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_revoke_membership(uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_save_vertical(uuid, uuid, uuid, text, text, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_create_group(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_link_company(uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_set_group_administrator(uuid, uuid, uuid, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_create_company(uuid, text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION admin_create_user(uuid, text, text) FROM PUBLIC;

-- Receipts and openings must carry a vertical decision from now on.
REVOKE EXECUTE ON FUNCTION post_customer_receipt(uuid, uuid, text, uuid, date, uuid, numeric, text, text, jsonb) FROM zoom_app;
REVOKE EXECUTE ON FUNCTION post_opening_balance(uuid, uuid, uuid, date, numeric, numeric, text) FROM zoom_app;

GRANT EXECUTE ON FUNCTION post_customer_receipt_in_vertical(uuid, uuid, text, uuid, date, uuid, numeric, text, text, jsonb, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_opening_balance_in_vertical(uuid, uuid, uuid, date, numeric, numeric, text, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION company_admin_authority(uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION admin_set_membership(uuid, uuid, uuid, text, boolean, uuid[]) TO zoom_app;
GRANT EXECUTE ON FUNCTION admin_revoke_membership(uuid, uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION admin_save_vertical(uuid, uuid, uuid, text, text, boolean) TO zoom_app;
GRANT EXECUTE ON FUNCTION admin_create_group(uuid, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION admin_link_company(uuid, uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION admin_set_group_administrator(uuid, uuid, uuid, boolean) TO zoom_app;
GRANT EXECUTE ON FUNCTION admin_create_company(uuid, text, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION admin_create_user(uuid, text, text) TO zoom_app;

REVOKE ALL ON TABLE
    business_groups,
    business_group_administrators,
    business_verticals,
    membership_verticals
FROM PUBLIC;

GRANT SELECT ON business_groups, business_group_administrators, business_verticals, membership_verticals TO zoom_app;
