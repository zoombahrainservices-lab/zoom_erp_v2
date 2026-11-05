-- Central reference numbers.
--
-- Scope of one counter: workspace + vertical (or explicit group context) + document type.
-- The workspace is the company's business group. A company that is not linked to a
-- group is its own workspace. Linking a company later does not merge an old series.
-- The year is stored on the issued reference and is not part of the counter key.
-- Counters do not restart in January or at a financial-year boundary.
--
-- Display, uppercase, hyphens:
--   vertical: ZGC-{VERTICAL}-{TYPE}-{YEAR}-{NUMBER}
--   explicit group context: ZGC-{TYPE}-{YEAR}-{NUMBER}
-- ZGC is the group prefix. It is not repeated as a vertical code.
-- A missing vertical is not numbered as the group.
--
-- The numeric value is stored separately from the formatted text.
-- Padding is at least six digits. After 999999 the text grows (1000000) and does not wrap.
-- The largest issuable number is 9223372036854775806. The next candidate may be stored
-- as 9223372036854775807 only to mark the series exhausted. Allocation raises
-- reference_series_exhausted instead of wrapping.
--
-- A number is consumed only when the issuing transaction commits. Rollback, including
-- a failed post after allocation, returns the counter and the allocation row.
-- A committed number is never issued again after cancellation, reversal, or correction.
-- Gaps can exist when a transaction commits and the document is later voided.
-- This is not a promise of gapless numbering.
--
-- Legacy PREFIX-NUMBER values already stored on documents are left unchanged.
-- supplier_document_number stays the supplier's own invoice number.

CREATE TABLE reference_vertical_codes (
    code text PRIMARY KEY,
    name text NOT NULL,
    is_group boolean NOT NULL DEFAULT false,
    logo_key text NOT NULL,
    CONSTRAINT reference_vertical_codes_code_check CHECK (code ~ '^[A-Z]{3}$'),
    CONSTRAINT reference_vertical_codes_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 120
    )
);

INSERT INTO reference_vertical_codes (code, name, is_group, logo_key) VALUES
    ('REA', 'Zoom Real Estate', false, 'real-estate'),
    ('EVN', 'Zoom Events', false, 'events'),
    ('ADV', 'Zoom Advertising', false, 'advertising'),
    ('PRS', 'Zoom Professional Services', false, 'professional-services'),
    ('BCN', 'Zoom Business Consultancy', false, 'business-consultancy'),
    ('ECM', 'Zoom E-Commerce', false, 'e-commerce'),
    ('SFS', 'Zoom Software Solutions', false, 'software-solutions'),
    ('TSL', 'Zoom Technology Solutions', false, 'technology-solutions'),
    ('SPT', 'Zoom Sports', false, 'sports'),
    ('EDT', 'Zoom Education & Training', false, 'education-training'),
    ('LOG', 'Zoom Logistics', false, 'logistics'),
    ('WHS', 'Zoom Warehousing', false, 'warehousing'),
    ('ZGC', 'Zoom Group of Companies', true, 'group');

-- legacy_kind is the value passed to allocate_document_number.
-- code is the display type. customer_charge and supplier_charge both display DBN
-- and share one counter. direction says which way the charge runs.
-- implemented means a current workflow allocates this type. Registering OPS, PRP,
-- TRF, PAYR, AST, or STK does not create those business transactions.
CREATE TABLE reference_document_types (
    legacy_kind text PRIMARY KEY,
    code text NOT NULL,
    name text NOT NULL,
    allocation_event text NOT NULL,
    financial boolean NOT NULL,
    implemented boolean NOT NULL,
    direction text,
    CONSTRAINT reference_document_types_code_check CHECK (code ~ '^[A-Z0-9]{2,4}$'),
    CONSTRAINT reference_document_types_direction_check CHECK (
        direction IS NULL OR direction IN (
            'customer_additional_charge',
            'supplier_additional_charge'
        )
    )
);

INSERT INTO reference_document_types
    (legacy_kind, code, name, allocation_event, financial, implemented, direction)
VALUES
    ('party', 'PTY', 'Party', 'Successful creation of the party, or the first link of that existing party to a vertical or to the explicit group context.', false, true, NULL),
    ('contact', 'CON', 'Contact', 'Successful creation of the contact when a vertical or explicit group context is supplied.', false, true, NULL),
    ('future_operation', 'OPS', 'Operation or job', 'Not implemented. A free-text operation reference on a quotation is not this series.', false, false, NULL),
    ('quotation', 'QTN', 'Quotation', 'Issue.', false, true, NULL),
    ('future_proposal', 'PRP', 'Proposal', 'Not implemented. Issue would be the allocation event if a proposal document is added later.', false, false, NULL),
    ('invoice', 'INV', 'Customer invoice', 'Issue, which posts the invoice journal.', true, true, NULL),
    ('bill', 'BIL', 'Supplier bill', 'Official post. supplier_document_number remains the supplier''s external number.', true, true, NULL),
    ('receipt', 'RCT', 'Customer receipt', 'Official post.', true, true, NULL),
    ('payment', 'PAY', 'Supplier payment', 'Official post.', true, true, NULL),
    ('expense', 'EXP', 'Expense', 'Official post.', true, true, NULL),
    ('customer_credit', 'CRN', 'Customer credit note', 'Official post.', true, true, NULL),
    ('supplier_credit', 'SCN', 'Supplier credit note', 'Official post.', true, true, NULL),
    ('customer_charge', 'DBN', 'Customer additional charge', 'Official post. Shares the DBN counter with supplier additional charges.', true, true, 'customer_additional_charge'),
    ('supplier_charge', 'DBN', 'Supplier additional charge', 'Official post. Shares the DBN counter with customer additional charges.', true, true, 'supplier_additional_charge'),
    ('customer_refund', 'CRF', 'Customer refund', 'Official post.', true, true, NULL),
    ('supplier_refund', 'SRF', 'Supplier refund', 'Official post.', true, true, NULL),
    ('journal', 'JNL', 'Journal entry', 'Successful posting. posted_number stays the company day-book sequence. business_reference is this series when the context is registered.', true, true, NULL),
    ('future_transfer', 'TRF', 'Bank or cash transfer', 'Not implemented.', true, false, NULL),
    ('future_payroll', 'PAYR', 'Payroll run', 'Not implemented. No payroll transactions are created.', true, false, NULL),
    ('future_asset', 'AST', 'Fixed asset', 'Not implemented. No asset register is created.', true, false, NULL),
    ('future_stock', 'STK', 'Stock movement', 'Not implemented. An inventory classification on a bill does not create a stock quantity.', true, false, NULL),
    ('receivable_opening', 'ROP', 'Customer receivable opening', 'Official post of a party opening.', true, true, NULL),
    ('payable_opening', 'POP', 'Supplier payable opening', 'Official post of a party opening.', true, true, NULL);

CREATE TABLE reference_vertical_bindings (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    vertical_id uuid NOT NULL,
    official_code text NOT NULL REFERENCES reference_vertical_codes (code),
    bound_by uuid REFERENCES users (id) ON DELETE SET NULL,
    bound_at timestamptz NOT NULL DEFAULT now(),
    explicit boolean NOT NULL DEFAULT false,
    PRIMARY KEY (company_id, vertical_id),
    UNIQUE (company_id, official_code),
    FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT reference_vertical_bindings_not_group CHECK (official_code <> 'ZGC')
);

CREATE TABLE reference_series (
    workspace_id uuid NOT NULL,
    vertical_code text NOT NULL,
    document_type text NOT NULL,
    next_number bigint NOT NULL,
    exhausted boolean NOT NULL DEFAULT false,
    last_allocated_number bigint,
    last_allocated_reference text,
    last_allocated_year integer,
    last_allocated_at timestamptz,
    format_version integer NOT NULL DEFAULT 1,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (workspace_id, vertical_code, document_type),
    CONSTRAINT reference_series_number_check CHECK (
        next_number >= 1 AND next_number <= 9223372036854775807
    ),
    CONSTRAINT reference_series_last_check CHECK (
        last_allocated_number IS NULL OR last_allocated_number >= 1
    ),
    CONSTRAINT reference_series_vertical_check CHECK (
        vertical_code = '' OR vertical_code ~ '^[A-Z]{3}$'
    ),
    CONSTRAINT reference_series_type_check CHECK (document_type ~ '^[A-Z0-9]{2,4}$'),
    CONSTRAINT reference_series_not_zgc_vertical CHECK (vertical_code <> 'ZGC')
);

CREATE TABLE reference_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id uuid NOT NULL,
    company_id uuid NOT NULL REFERENCES companies (id),
    vertical_id uuid,
    vertical_code text NOT NULL,
    group_context boolean NOT NULL,
    document_type text NOT NULL,
    direction text,
    legacy_kind text NOT NULL,
    series_number bigint NOT NULL,
    reference_year integer NOT NULL,
    reference_text text NOT NULL,
    source_table text,
    source_id uuid,
    document_date date NOT NULL,
    format_version integer NOT NULL DEFAULT 1,
    allocated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT reference_allocations_number_check CHECK (series_number >= 1),
    CONSTRAINT reference_allocations_year_check CHECK (reference_year BETWEEN 1900 AND 9999),
    CONSTRAINT reference_allocations_group_check CHECK (
        (group_context AND vertical_code = '' AND vertical_id IS NULL)
        OR (NOT group_context AND vertical_code <> '' AND vertical_code <> 'ZGC')
    ),
    CONSTRAINT reference_allocations_text_check CHECK (
        reference_text !~ '^ZGC-ZGC-'
        AND (
            reference_text ~ '^ZGC-[A-Z0-9]{2,4}-[0-9]{4}-[0-9]{6,}$'
            OR reference_text ~ '^ZGC-[A-Z]{3}-[A-Z0-9]{2,4}-[0-9]{4}-[0-9]{6,}$'
        )
    ),
    UNIQUE (workspace_id, reference_text),
    UNIQUE (workspace_id, vertical_code, document_type, series_number)
);

CREATE UNIQUE INDEX reference_allocations_source_key
    ON reference_allocations (source_table, source_id)
    WHERE source_id IS NOT NULL;

CREATE TABLE reference_series_audit (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id uuid NOT NULL,
    vertical_code text NOT NULL,
    document_type text NOT NULL,
    action text NOT NULL,
    previous_next bigint,
    new_next bigint,
    series_number bigint,
    reference_text text,
    reason text NOT NULL DEFAULT '',
    actor_user_id uuid,
    company_id uuid,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT reference_series_audit_action_check CHECK (
        action IN ('initialize', 'advance', 'allocate')
    )
);

CREATE TABLE reference_legacy_counters (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    document_kind text NOT NULL,
    prefix text NOT NULL,
    next_number bigint NOT NULL,
    noted_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, document_kind)
);

CREATE TABLE reference_legacy_journal_counters (
    company_id uuid PRIMARY KEY REFERENCES companies (id) ON DELETE CASCADE,
    last_number bigint NOT NULL,
    noted_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE reference_high_water (
    workspace_id uuid NOT NULL,
    vertical_code text NOT NULL,
    document_type text NOT NULL,
    next_number bigint NOT NULL,
    source_note text NOT NULL,
    PRIMARY KEY (workspace_id, vertical_code, document_type),
    CONSTRAINT reference_high_water_number_check CHECK (next_number >= 1)
);

CREATE TABLE reference_cutover_gaps (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid REFERENCES companies (id) ON DELETE CASCADE,
    vertical_id uuid,
    document_kind text,
    reason text NOT NULL,
    detail text NOT NULL,
    noted_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE reference_settings (
    id boolean PRIMARY KEY DEFAULT true,
    business_timezone text NOT NULL DEFAULT 'Asia/Bahrain',
    CONSTRAINT reference_settings_one_row CHECK (id),
    CONSTRAINT reference_settings_timezone_check CHECK (business_timezone = 'Asia/Bahrain')
);

INSERT INTO reference_settings (business_timezone) VALUES ('Asia/Bahrain');

CREATE TABLE party_references (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    vertical_id uuid,
    group_context boolean NOT NULL DEFAULT false,
    reference_text text NOT NULL,
    series_number bigint NOT NULL,
    reference_year integer NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT party_references_context_check CHECK (
        (group_context AND vertical_id IS NULL) OR (NOT group_context AND vertical_id IS NOT NULL)
    )
);

CREATE UNIQUE INDEX party_references_vertical_key
    ON party_references (organization_id, vertical_id)
    WHERE vertical_id IS NOT NULL;

CREATE UNIQUE INDEX party_references_group_key
    ON party_references (organization_id)
    WHERE group_context;

ALTER TABLE organization_contacts
    ADD COLUMN reference_text text,
    ADD COLUMN reference_year integer,
    ADD COLUMN series_number bigint,
    ADD COLUMN vertical_id uuid,
    ADD COLUMN group_context boolean NOT NULL DEFAULT false;

ALTER TABLE sales_quotations ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE sales_invoices ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE supplier_bills ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE direct_expenses ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE customer_receipts ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE supplier_payments ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE customer_corrections ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE supplier_corrections ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE customer_refunds ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE supplier_refunds ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE journals ADD COLUMN group_numbering boolean NOT NULL DEFAULT false;
ALTER TABLE journals ADD COLUMN business_reference text;

CREATE UNIQUE INDEX journals_business_reference_key
    ON journals (company_id, business_reference)
    WHERE business_reference IS NOT NULL;

ALTER TABLE journals ADD CONSTRAINT journals_group_numbering_check CHECK (
    NOT group_numbering OR vertical_id IS NULL
);

CREATE FUNCTION reference_workspace(p_company uuid) RETURNS uuid
LANGUAGE sql
STABLE
AS $$
    SELECT COALESCE(business_group_id, id) FROM companies WHERE id = p_company;
$$;

CREATE FUNCTION reference_pad(p_number bigint) RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
BEGIN
    IF p_number IS NULL OR p_number < 1 THEN
        RAISE EXCEPTION 'reference_number_invalid' USING ERRCODE = '23514';
    END IF;
    IF p_number < 1000000 THEN
        RETURN lpad(p_number::text, 6, '0');
    END IF;
    RETURN p_number::text;
END;
$$;

CREATE FUNCTION format_business_reference(
    p_vertical text,
    p_type text,
    p_year integer,
    p_number bigint
) RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    padded text;
BEGIN
    IF p_year IS NULL OR p_year < 1900 OR p_year > 9999 THEN
        RAISE EXCEPTION 'reference_year_invalid' USING ERRCODE = '23514';
    END IF;
    padded := reference_pad(p_number);
    IF p_vertical IS NULL OR p_vertical = '' THEN
        RETURN 'ZGC-' || p_type || '-' || p_year::text || '-' || padded;
    END IF;
    IF p_vertical = 'ZGC' THEN
        RAISE EXCEPTION 'numbering_context_conflict' USING ERRCODE = '23514';
    END IF;
    RETURN 'ZGC-' || p_vertical || '-' || p_type || '-' || p_year::text || '-' || padded;
END;
$$;

-- Sets the transaction-local context read by allocate_document_number.
-- p_group true with a vertical is rejected. A null vertical without p_group
-- is left for the allocator to reject. It is not turned into the group context.
CREATE FUNCTION reference_context(
    p_vertical uuid,
    p_date date,
    p_group boolean,
    p_source uuid
) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF COALESCE(p_group, false) AND p_vertical IS NOT NULL THEN
        RAISE EXCEPTION 'numbering_context_conflict' USING ERRCODE = '23514';
    END IF;
    PERFORM set_config('zoom.posting_vertical', COALESCE(p_vertical::text, ''), true);
    PERFORM set_config('zoom.document_date', COALESCE(p_date::text, ''), true);
    PERFORM set_config(
        'zoom.group_numbering',
        CASE WHEN COALESCE(p_group, false) THEN 'explicit' ELSE '' END,
        true
    );
    PERFORM set_config('zoom.reference_source', COALESCE(p_source::text, ''), true);
END;
$$;

CREATE OR REPLACE FUNCTION allocate_document_number(p_company uuid, p_kind text) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    kind_row reference_document_types%ROWTYPE;
    v_vertical uuid;
    v_date date;
    v_group boolean;
    v_source uuid;
    v_workspace uuid;
    v_code text;
    v_year integer;
    v_next bigint;
    v_exhausted boolean;
    v_text text;
    v_existing text;
    v_timezone text;
    v_table text;
BEGIN
    SELECT * INTO kind_row FROM reference_document_types WHERE legacy_kind = p_kind;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'document_kind' USING ERRCODE = '23514';
    END IF;
    IF NOT kind_row.implemented THEN
        RAISE EXCEPTION 'reference_type_not_implemented' USING ERRCODE = '23514';
    END IF;

    v_group := current_setting('zoom.group_numbering', true) = 'explicit';
    v_vertical := NULLIF(current_setting('zoom.posting_vertical', true), '')::uuid;
    v_date := NULLIF(current_setting('zoom.document_date', true), '')::date;
    v_source := NULLIF(current_setting('zoom.reference_source', true), '')::uuid;

    IF v_group AND v_vertical IS NOT NULL THEN
        RAISE EXCEPTION 'numbering_context_conflict' USING ERRCODE = '23514';
    END IF;
    IF NOT v_group AND v_vertical IS NULL THEN
        RAISE EXCEPTION 'numbering_context_required' USING ERRCODE = '23514';
    END IF;
    IF v_date IS NULL THEN
        IF kind_row.financial OR p_kind IN ('quotation') THEN
            RAISE EXCEPTION 'document_date_required' USING ERRCODE = '23514';
        END IF;
        SELECT business_timezone INTO v_timezone FROM reference_settings;
        v_date := (now() AT TIME ZONE v_timezone)::date;
    END IF;
    v_year := EXTRACT(YEAR FROM v_date)::integer;

    SELECT COALESCE(business_group_id, id) INTO v_workspace
    FROM companies WHERE id = p_company;
    IF v_workspace IS NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;

    IF v_group THEN
        v_code := '';
    ELSE
        SELECT official_code INTO v_code
        FROM reference_vertical_bindings
        WHERE company_id = p_company AND vertical_id = v_vertical;
        IF v_code IS NULL THEN
            RAISE EXCEPTION 'vertical_unmapped' USING ERRCODE = '23514';
        END IF;
    END IF;

    v_table := CASE p_kind
        WHEN 'quotation' THEN 'sales_quotations'
        WHEN 'invoice' THEN 'sales_invoices'
        WHEN 'receipt' THEN 'customer_receipts'
        WHEN 'bill' THEN 'supplier_bills'
        WHEN 'expense' THEN 'direct_expenses'
        WHEN 'payment' THEN 'supplier_payments'
        WHEN 'customer_credit' THEN 'customer_corrections'
        WHEN 'customer_charge' THEN 'customer_corrections'
        WHEN 'supplier_credit' THEN 'supplier_corrections'
        WHEN 'supplier_charge' THEN 'supplier_corrections'
        WHEN 'customer_refund' THEN 'customer_refunds'
        WHEN 'supplier_refund' THEN 'supplier_refunds'
        WHEN 'receivable_opening' THEN 'party_openings'
        WHEN 'payable_opening' THEN 'party_openings'
        WHEN 'journal' THEN 'journals'
        WHEN 'party' THEN 'organizations'
        WHEN 'contact' THEN 'organization_contacts'
        ELSE p_kind
    END;

    IF v_source IS NOT NULL THEN
        SELECT reference_text INTO v_existing
        FROM reference_allocations
        WHERE source_table = v_table AND source_id = v_source;
        IF v_existing IS NOT NULL THEN
            RETURN v_existing;
        END IF;
    END IF;

    -- Lock one series row. An invoice post then locks its journal series.
    -- Those two locks are always taken in that order.
    SELECT next_number, exhausted INTO v_next, v_exhausted
    FROM reference_series
    WHERE workspace_id = v_workspace
      AND vertical_code = v_code
      AND document_type = kind_row.code
    FOR UPDATE;
    IF v_next IS NULL THEN
        RAISE EXCEPTION 'series_required' USING ERRCODE = '23514';
    END IF;
    IF v_exhausted OR v_next < 1 OR v_next > 9223372036854775807 THEN
        RAISE EXCEPTION 'reference_series_exhausted' USING ERRCODE = '23514';
    END IF;

    v_text := format_business_reference(v_code, kind_row.code, v_year, v_next);

    IF v_next = 9223372036854775807 THEN
        UPDATE reference_series
        SET exhausted = true,
            last_allocated_number = v_next,
            last_allocated_reference = v_text,
            last_allocated_year = v_year,
            last_allocated_at = now(),
            updated_at = now()
        WHERE workspace_id = v_workspace
          AND vertical_code = v_code
          AND document_type = kind_row.code;
    ELSE
        UPDATE reference_series
        SET next_number = v_next + 1,
            last_allocated_number = v_next,
            last_allocated_reference = v_text,
            last_allocated_year = v_year,
            last_allocated_at = now(),
            updated_at = now()
        WHERE workspace_id = v_workspace
          AND vertical_code = v_code
          AND document_type = kind_row.code;
    END IF;

    INSERT INTO reference_allocations (
        workspace_id, company_id, vertical_id, vertical_code, group_context,
        document_type, direction, legacy_kind, series_number, reference_year,
        reference_text, source_table, source_id, document_date
    ) VALUES (
        v_workspace, p_company, CASE WHEN v_group THEN NULL ELSE v_vertical END,
        v_code, v_group, kind_row.code, kind_row.direction, p_kind, v_next, v_year,
        v_text, CASE WHEN v_source IS NULL THEN NULL ELSE v_table END, v_source, v_date
    );

    INSERT INTO reference_series_audit (
        workspace_id, vertical_code, document_type, action, previous_next, new_next,
        series_number, reference_text, reason, company_id
    ) VALUES (
        v_workspace, v_code, kind_row.code, 'allocate', v_next,
        CASE WHEN v_next = 9223372036854775807 THEN v_next ELSE v_next + 1 END,
        v_next, v_text, 'issued', p_company
    );

    RETURN v_text;
END;
$$;

CREATE FUNCTION initialize_reference_series(
    p_company uuid,
    p_actor uuid,
    p_vertical uuid,
    p_group boolean,
    p_type text,
    p_next bigint,
    p_reason text
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_workspace uuid;
    v_code text;
    v_current bigint;
    v_floor bigint;
BEGIN
    IF p_reason IS NULL OR char_length(btrim(p_reason)) < 8 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reference_reason_required' USING ERRCODE = '23514';
    END IF;
    IF p_next IS NULL OR p_next < 1 OR p_next > 9223372036854775807 THEN
        RAISE EXCEPTION 'document_number' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM reference_document_types
        WHERE code = p_type AND implemented
    ) THEN
        RAISE EXCEPTION 'reference_type_not_implemented' USING ERRCODE = '23514';
    END IF;
    IF COALESCE(p_group, false) AND p_vertical IS NOT NULL THEN
        RAISE EXCEPTION 'numbering_context_conflict' USING ERRCODE = '23514';
    END IF;
    IF COALESCE(p_group, false) THEN
        v_code := '';
    ELSIF p_vertical IS NULL THEN
        RAISE EXCEPTION 'numbering_context_required' USING ERRCODE = '23514';
    ELSE
        SELECT official_code INTO v_code
        FROM reference_vertical_bindings
        WHERE company_id = p_company AND vertical_id = p_vertical;
        IF v_code IS NULL THEN
            RAISE EXCEPTION 'vertical_unmapped' USING ERRCODE = '23514';
        END IF;
    END IF;
    v_workspace := reference_workspace(p_company);
    IF v_workspace IS NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;

    SELECT next_number INTO v_current
    FROM reference_series
    WHERE workspace_id = v_workspace AND vertical_code = v_code AND document_type = p_type
    FOR UPDATE;
    SELECT next_number INTO v_floor
    FROM reference_high_water
    WHERE workspace_id = v_workspace AND vertical_code = v_code AND document_type = p_type;

    IF v_current IS NULL THEN
        IF v_floor IS NOT NULL AND p_next < v_floor THEN
            RAISE EXCEPTION 'reference_below_high_water' USING ERRCODE = '23514';
        END IF;
        INSERT INTO reference_series (workspace_id, vertical_code, document_type, next_number)
        VALUES (v_workspace, v_code, p_type, p_next);
        INSERT INTO reference_series_audit (
            workspace_id, vertical_code, document_type, action, previous_next, new_next,
            reason, actor_user_id, company_id
        ) VALUES (
            v_workspace, v_code, p_type, 'initialize', NULL, p_next,
            btrim(p_reason), p_actor, p_company
        );
        RETURN;
    END IF;

    IF p_next < v_current THEN
        RAISE EXCEPTION 'document_number_used' USING ERRCODE = '23514';
    END IF;
    IF p_next = v_current THEN
        RETURN;
    END IF;
    UPDATE reference_series
    SET next_number = p_next, updated_at = now()
    WHERE workspace_id = v_workspace AND vertical_code = v_code AND document_type = p_type;
    INSERT INTO reference_series_audit (
        workspace_id, vertical_code, document_type, action, previous_next, new_next,
        reason, actor_user_id, company_id
    ) VALUES (
        v_workspace, v_code, p_type, 'advance', v_current, p_next,
        btrim(p_reason), p_actor, p_company
    );
END;
$$;

-- Keeps the old company sequence row. When this company has exactly one official
-- binding, that series is initialized or advanced to the same next number.
-- Several bindings are not guessed: the numbering screen must name the vertical.
CREATE FUNCTION sync_legacy_document_sequence(
    p_company uuid,
    p_actor uuid,
    p_kind text,
    p_prefix text,
    p_next bigint
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_current bigint;
    v_vertical uuid;
    v_bindings integer;
    v_type text;
BEGIN
    IF p_next IS NULL OR p_next < 1 THEN
        RAISE EXCEPTION 'document_number' USING ERRCODE = '23514';
    END IF;
    SELECT code INTO v_type FROM reference_document_types WHERE legacy_kind = p_kind AND implemented;
    IF v_type IS NULL THEN
        RAISE EXCEPTION 'document_kind' USING ERRCODE = '23514';
    END IF;
    SELECT next_number INTO v_current
    FROM document_sequences
    WHERE company_id = p_company AND document_kind = p_kind
    FOR UPDATE;
    IF v_current IS NOT NULL AND p_next < v_current THEN
        RAISE EXCEPTION 'document_number_used' USING ERRCODE = '23514';
    END IF;
    INSERT INTO document_sequences (company_id, document_kind, prefix, next_number)
    VALUES (p_company, p_kind, p_prefix, p_next)
    ON CONFLICT (company_id, document_kind) DO UPDATE
    SET prefix = EXCLUDED.prefix, next_number = EXCLUDED.next_number;

    SELECT COUNT(*) INTO v_bindings
    FROM reference_vertical_bindings WHERE company_id = p_company;
    IF v_bindings = 1 THEN
        SELECT vertical_id INTO v_vertical
        FROM reference_vertical_bindings WHERE company_id = p_company;
        PERFORM initialize_reference_series(
            p_company, p_actor, v_vertical, false, v_type, p_next,
            'Continued from the company sequence setting.'
        );
    END IF;
END;
$$;

CREATE FUNCTION allocate_party_reference(
    p_company uuid,
    p_organization uuid,
    p_vertical uuid,
    p_group boolean
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing text;
    assigned text;
    v_year integer;
    v_number bigint;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM organizations WHERE id = p_organization AND company_id = p_company
    ) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF COALESCE(p_group, false) THEN
        SELECT reference_text INTO existing
        FROM party_references
        WHERE organization_id = p_organization AND group_context;
    ELSE
        SELECT reference_text INTO existing
        FROM party_references
        WHERE organization_id = p_organization AND vertical_id = p_vertical;
    END IF;
    IF existing IS NOT NULL THEN
        RETURN existing;
    END IF;
    -- The party row is not the allocation source. One party can hold a
    -- separate reference for each vertical, so the source id stays empty.
    PERFORM reference_context(p_vertical, NULL, COALESCE(p_group, false), NULL);
    assigned := allocate_document_number(p_company, 'party');
    SELECT reference_year, series_number INTO v_year, v_number
    FROM reference_allocations
    WHERE reference_text = assigned AND company_id = p_company
    ORDER BY allocated_at DESC
    LIMIT 1;
    INSERT INTO party_references (
        company_id, organization_id, vertical_id, group_context,
        reference_text, series_number, reference_year
    ) VALUES (
        p_company, p_organization,
        CASE WHEN COALESCE(p_group, false) THEN NULL ELSE p_vertical END,
        COALESCE(p_group, false), assigned, v_number, v_year
    );
    RETURN assigned;
END;
$$;

CREATE FUNCTION allocate_contact_reference(
    p_company uuid,
    p_contact uuid,
    p_vertical uuid,
    p_group boolean
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing text;
    assigned text;
    v_year integer;
    v_number bigint;
BEGIN
    SELECT reference_text INTO existing
    FROM organization_contacts c
    JOIN organizations o ON o.id = c.organization_id
    WHERE c.id = p_contact AND o.company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF existing IS NOT NULL THEN
        RETURN existing;
    END IF;
    PERFORM reference_context(p_vertical, NULL, COALESCE(p_group, false), p_contact);
    assigned := allocate_document_number(p_company, 'contact');
    SELECT reference_year, series_number INTO v_year, v_number
    FROM reference_allocations
    WHERE reference_text = assigned AND company_id = p_company
    ORDER BY allocated_at DESC
    LIMIT 1;
    UPDATE organization_contacts
    SET reference_text = assigned,
        reference_year = v_year,
        series_number = v_number,
        vertical_id = CASE WHEN COALESCE(p_group, false) THEN NULL ELSE p_vertical END,
        group_context = COALESCE(p_group, false)
    WHERE id = p_contact;
    RETURN assigned;
END;
$$;

CREATE FUNCTION bind_reference_vertical_code() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF upper(NEW.code) = 'ZGC' THEN
        INSERT INTO reference_cutover_gaps (company_id, vertical_id, reason, detail)
        VALUES (
            NEW.company_id, NEW.id, 'group_code_on_vertical',
            'Vertical code ZGC is the group prefix. It was not bound. Group numbering is an explicit context, not a company vertical.'
        );
        RETURN NEW;
    END IF;
    IF EXISTS (
        SELECT 1 FROM reference_vertical_codes
        WHERE code = upper(NEW.code) AND NOT is_group
    ) THEN
        INSERT INTO reference_vertical_bindings (company_id, vertical_id, official_code)
        VALUES (NEW.company_id, NEW.id, upper(NEW.code))
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER business_verticals_bind_reference
AFTER INSERT ON business_verticals
FOR EACH ROW
EXECUTE FUNCTION bind_reference_vertical_code();

INSERT INTO reference_vertical_bindings (company_id, vertical_id, official_code)
SELECT verticals.company_id, verticals.id, upper(verticals.code)
FROM business_verticals AS verticals
JOIN reference_vertical_codes codes ON codes.code = upper(verticals.code) AND NOT codes.is_group
ON CONFLICT DO NOTHING;

INSERT INTO reference_cutover_gaps (company_id, vertical_id, reason, detail)
SELECT verticals.company_id, verticals.id,
    CASE WHEN upper(verticals.code) = 'ZGC' THEN 'group_code_on_vertical' ELSE 'vertical_unmapped' END,
    'Vertical code ' || verticals.code || ' was not bound to an official reference code. Existing document numbers are unchanged. New documents in this vertical are not numbered until an administrator binds it.'
FROM business_verticals AS verticals
WHERE NOT EXISTS (
    SELECT 1 FROM reference_vertical_bindings bindings
    WHERE bindings.vertical_id = verticals.id
);

INSERT INTO reference_legacy_counters (company_id, document_kind, prefix, next_number)
SELECT company_id, document_kind, prefix, next_number FROM document_sequences;

INSERT INTO reference_legacy_journal_counters (company_id, last_number)
SELECT company_id, last_number FROM journal_number_counters;

CREATE FUNCTION reference_numbered_context(p_company uuid, p_kind text)
RETURNS TABLE (vertical_id uuid, official_code text)
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
    IF p_kind = 'quotation' THEN
        RETURN QUERY
        SELECT q.vertical_id, b.official_code
        FROM sales_quotations q
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = q.company_id AND b.vertical_id = q.vertical_id
        WHERE q.company_id = p_company AND q.document_number IS NOT NULL;
    ELSIF p_kind = 'invoice' THEN
        RETURN QUERY
        SELECT i.vertical_id, b.official_code
        FROM sales_invoices i
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = i.company_id AND b.vertical_id = i.vertical_id
        WHERE i.company_id = p_company AND i.document_number IS NOT NULL;
    ELSIF p_kind = 'receipt' THEN
        RETURN QUERY
        SELECT r.vertical_id, b.official_code
        FROM customer_receipts r
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = r.company_id AND b.vertical_id = r.vertical_id
        WHERE r.company_id = p_company AND r.document_number IS NOT NULL;
    ELSIF p_kind = 'bill' THEN
        RETURN QUERY
        SELECT d.vertical_id, b.official_code
        FROM supplier_bills d
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = d.company_id AND b.vertical_id = d.vertical_id
        WHERE d.company_id = p_company AND d.document_number IS NOT NULL;
    ELSIF p_kind = 'expense' THEN
        RETURN QUERY
        SELECT d.vertical_id, b.official_code
        FROM direct_expenses d
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = d.company_id AND b.vertical_id = d.vertical_id
        WHERE d.company_id = p_company AND d.document_number IS NOT NULL;
    ELSIF p_kind = 'payment' THEN
        RETURN QUERY
        SELECT d.vertical_id, b.official_code
        FROM supplier_payments d
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = d.company_id AND b.vertical_id = d.vertical_id
        WHERE d.company_id = p_company AND d.document_number IS NOT NULL;
    ELSIF p_kind IN ('customer_credit', 'customer_charge') THEN
        RETURN QUERY
        SELECT d.vertical_id, b.official_code
        FROM customer_corrections d
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = d.company_id AND b.vertical_id = d.vertical_id
        WHERE d.company_id = p_company AND d.document_number IS NOT NULL
          AND d.kind = CASE p_kind WHEN 'customer_credit' THEN 'credit' ELSE 'additional_charge' END;
    ELSIF p_kind IN ('supplier_credit', 'supplier_charge') THEN
        RETURN QUERY
        SELECT d.vertical_id, b.official_code
        FROM supplier_corrections d
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = d.company_id AND b.vertical_id = d.vertical_id
        WHERE d.company_id = p_company AND d.document_number IS NOT NULL
          AND d.kind = CASE p_kind WHEN 'supplier_credit' THEN 'credit' ELSE 'additional_charge' END;
    ELSIF p_kind = 'customer_refund' THEN
        RETURN QUERY
        SELECT d.vertical_id, b.official_code
        FROM customer_refunds d
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = d.company_id AND b.vertical_id = d.vertical_id
        WHERE d.company_id = p_company AND d.document_number IS NOT NULL;
    ELSIF p_kind = 'supplier_refund' THEN
        RETURN QUERY
        SELECT d.vertical_id, b.official_code
        FROM supplier_refunds d
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = d.company_id AND b.vertical_id = d.vertical_id
        WHERE d.company_id = p_company AND d.document_number IS NOT NULL;
    ELSIF p_kind = 'receivable_opening' THEN
        RETURN QUERY
        SELECT d.vertical_id, b.official_code
        FROM party_openings d
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = d.company_id AND b.vertical_id = d.vertical_id
        WHERE d.company_id = p_company AND d.document_number IS NOT NULL AND d.kind = 'receivable';
    ELSIF p_kind = 'payable_opening' THEN
        RETURN QUERY
        SELECT d.vertical_id, b.official_code
        FROM party_openings d
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = d.company_id AND b.vertical_id = d.vertical_id
        WHERE d.company_id = p_company AND d.document_number IS NOT NULL AND d.kind = 'payable';
    ELSIF p_kind = 'journal' THEN
        RETURN QUERY
        SELECT j.vertical_id, b.official_code
        FROM journals j
        LEFT JOIN reference_vertical_bindings b
          ON b.company_id = j.company_id AND b.vertical_id = j.vertical_id
        WHERE j.company_id = p_company AND j.state = 'posted';
    END IF;
END;
$$;

CREATE FUNCTION reference_seed_from_legacy(
    p_company uuid,
    p_kind text,
    p_next bigint,
    p_note text
) RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    total_rows bigint;
    unbound_rows bigint;
    distinct_codes integer;
    chosen text;
    workspace uuid;
    dtype text;
BEGIN
    IF p_next IS NULL OR p_next < 1 THEN
        RETURN;
    END IF;
    SELECT code INTO dtype FROM reference_document_types WHERE legacy_kind = p_kind;
    IF dtype IS NULL THEN
        RETURN;
    END IF;
    SELECT COUNT(*),
           COUNT(*) FILTER (WHERE official_code IS NULL),
           COUNT(DISTINCT official_code) FILTER (WHERE official_code IS NOT NULL)
    INTO total_rows, unbound_rows, distinct_codes
    FROM reference_numbered_context(p_company, p_kind);
    workspace := reference_workspace(p_company);
    IF total_rows = 0 THEN
        INSERT INTO reference_cutover_gaps (company_id, document_kind, reason, detail)
        VALUES (
            p_company, p_kind, 'legacy_counter_unassigned',
            p_note || ' No issued document identifies a vertical, so the counter was not copied onto a series. Next legacy value: ' || p_next::text || '.'
        );
        RETURN;
    END IF;
    IF unbound_rows > 0 OR distinct_codes <> 1 THEN
        INSERT INTO reference_cutover_gaps (company_id, document_kind, reason, detail)
        VALUES (
            p_company, p_kind, 'legacy_ownership_unresolved',
            p_note || ' Issued documents do not share one bound official vertical. The legacy next value ' || p_next::text || ' was not copied. Existing numbers are unchanged.'
        );
        RETURN;
    END IF;
    SELECT official_code INTO chosen
    FROM reference_numbered_context(p_company, p_kind)
    WHERE official_code IS NOT NULL
    LIMIT 1;
    INSERT INTO reference_high_water (workspace_id, vertical_code, document_type, next_number, source_note)
    VALUES (workspace, chosen, dtype, p_next, p_note)
    ON CONFLICT (workspace_id, vertical_code, document_type) DO UPDATE
    SET next_number = GREATEST(reference_high_water.next_number, EXCLUDED.next_number),
        source_note = reference_high_water.source_note || '; ' || EXCLUDED.source_note;
    INSERT INTO reference_series (workspace_id, vertical_code, document_type, next_number)
    VALUES (workspace, chosen, dtype, p_next)
    ON CONFLICT (workspace_id, vertical_code, document_type) DO UPDATE
    SET next_number = GREATEST(reference_series.next_number, EXCLUDED.next_number),
        updated_at = now()
    WHERE reference_series.last_allocated_number IS NULL
      AND NOT reference_series.exhausted;
    INSERT INTO reference_series_audit (
        workspace_id, vertical_code, document_type, action, new_next, reason, company_id
    ) VALUES (
        workspace, chosen, dtype, 'initialize', p_next, 'Cutover from verified legacy counter. ' || p_note, p_company
    );
END;
$$;

DO $$
DECLARE
    row record;
BEGIN
    FOR row IN
        SELECT company_id, document_kind, next_number, prefix
        FROM reference_legacy_counters
    LOOP
        PERFORM reference_seed_from_legacy(
            row.company_id, row.document_kind, row.next_number,
            'Company sequence prefix ' || row.prefix || '.'
        );
    END LOOP;
    FOR row IN SELECT company_id, last_number FROM reference_legacy_journal_counters LOOP
        IF row.last_number < 9223372036854775807 THEN
            PERFORM reference_seed_from_legacy(
                row.company_id, 'journal', row.last_number + 1,
                'Journal counter last issued number ' || row.last_number::text || '.'
            );
        END IF;
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION customer_corrections_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    SELECT vertical_id, group_numbering INTO NEW.vertical_id, NEW.group_numbering
    FROM sales_invoices WHERE id = NEW.source_invoice_id;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION supplier_corrections_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    SELECT vertical_id, group_numbering INTO NEW.vertical_id, NEW.group_numbering
    FROM supplier_bills WHERE id = NEW.source_bill_id;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION customer_refunds_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.vertical_id := posting_vertical();
    NEW.group_numbering := current_setting('zoom.group_numbering', true) = 'explicit';
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION supplier_refunds_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.vertical_id := posting_vertical();
    NEW.group_numbering := current_setting('zoom.group_numbering', true) = 'explicit';
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION customer_receipts_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.vertical_id := posting_vertical();
    NEW.group_numbering := current_setting('zoom.group_numbering', true) = 'explicit';
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION supplier_payments_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.vertical_id := posting_vertical();
    NEW.group_numbering := current_setting('zoom.group_numbering', true) = 'explicit';
    RETURN NEW;
END;
$$;

CREATE FUNCTION remember_issued_reference() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE'
       AND OLD.document_number IS NOT NULL
       AND NEW.document_number IS DISTINCT FROM OLD.document_number THEN
        RAISE EXCEPTION 'reference_immutable' USING ERRCODE = '23514';
    END IF;
    IF NEW.document_number IS NOT NULL AND (TG_OP = 'INSERT' OR OLD.document_number IS NULL) THEN
        UPDATE reference_allocations
        SET source_table = TG_TABLE_NAME, source_id = NEW.id
        WHERE reference_text = NEW.document_number
          AND company_id = NEW.company_id
          AND source_id IS NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_quotations_remember_reference
AFTER INSERT OR UPDATE OF document_number ON sales_quotations
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER sales_invoices_remember_reference
AFTER INSERT OR UPDATE OF document_number ON sales_invoices
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER customer_receipts_remember_reference
AFTER INSERT OR UPDATE OF document_number ON customer_receipts
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER supplier_bills_remember_reference
AFTER INSERT OR UPDATE OF document_number ON supplier_bills
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER direct_expenses_remember_reference
AFTER INSERT OR UPDATE OF document_number ON direct_expenses
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER supplier_payments_remember_reference
AFTER INSERT OR UPDATE OF document_number ON supplier_payments
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER customer_corrections_remember_reference
AFTER INSERT OR UPDATE OF document_number ON customer_corrections
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER supplier_corrections_remember_reference
AFTER INSERT OR UPDATE OF document_number ON supplier_corrections
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER customer_refunds_remember_reference
AFTER INSERT OR UPDATE OF document_number ON customer_refunds
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER supplier_refunds_remember_reference
AFTER INSERT OR UPDATE OF document_number ON supplier_refunds
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();
CREATE TRIGGER party_openings_remember_reference
AFTER INSERT OR UPDATE OF document_number ON party_openings
FOR EACH ROW EXECUTE FUNCTION remember_issued_reference();

CREATE FUNCTION remember_journal_reference() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE'
       AND OLD.business_reference IS NOT NULL
       AND NEW.business_reference IS DISTINCT FROM OLD.business_reference THEN
        RAISE EXCEPTION 'reference_immutable' USING ERRCODE = '23514';
    END IF;
    IF NEW.business_reference IS NOT NULL AND (TG_OP = 'INSERT' OR OLD.business_reference IS NULL) THEN
        UPDATE reference_allocations
        SET source_table = 'journals', source_id = NEW.id
        WHERE reference_text = NEW.business_reference
          AND company_id = NEW.company_id
          AND source_id IS NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER journals_remember_reference
AFTER INSERT OR UPDATE OF business_reference ON journals
FOR EACH ROW EXECUTE FUNCTION remember_journal_reference();


-- Posting functions set the numbering context immediately before allocation.
CREATE OR REPLACE FUNCTION issue_sales_quotation(
    p_company uuid,
    p_quotation uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (quotation_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry sales_quotations%ROWTYPE;
    party organizations%ROWTYPE;
    contact_label text;
    profile accounting_settings%ROWTYPE;
    assigned text;
BEGIN
    fingerprint := p_quotation::text || '|' || p_version::text;
    existing_document := sales_take_idempotency(p_company, 'issue_quotation', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        quotation_id := existing_document;
        SELECT sales_quotations.document_number INTO document_number
        FROM sales_quotations
        WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry
    FROM sales_quotations
    WHERE id = p_quotation AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'draft' THEN
        RAISE EXCEPTION 'quotation_locked' USING ERRCODE = '23514';
    END IF;
    IF entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'stale_version' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM sales_quotation_lines WHERE quotation_id = entry.id) THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO party
    FROM organizations
    WHERE id = entry.organization_id AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND OR NOT party.is_customer OR NOT party.active THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    contact_label := '';
    IF entry.contact_id IS NOT NULL THEN
        SELECT name INTO contact_label
        FROM organization_contacts
        WHERE id = entry.contact_id AND organization_id = party.id;
        IF contact_label IS NULL THEN
            RAISE EXCEPTION 'contact_mismatch' USING ERRCODE = '23514';
        END IF;
    END IF;
    SELECT * INTO profile FROM accounting_settings WHERE company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;

    PERFORM reference_context(entry.vertical_id, entry.quotation_date, entry.group_numbering, entry.id);
    assigned := allocate_document_number(p_company, 'quotation');
    UPDATE sales_quotations
    SET state = 'issued',
        document_number = assigned,
        customer_name = party.name,
        customer_address = party.billing_address,
        customer_tax_identifier = party.tax_identifier,
        contact_name = contact_label,
        company_legal_name = profile.legal_name,
        company_address = profile.address,
        company_tax_identifier = profile.tax_identifier,
        company_phone = profile.phone,
        company_email = profile.email,
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id;

    INSERT INTO sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (
        p_company, 'issue_quotation', p_key, fingerprint, entry.id
    );
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, detail
    ) VALUES (
        'quotation_issued', 'success', p_actor, p_company, 'quotation issued'
    );
    quotation_id := entry.id;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION issue_sales_invoice(
    p_company uuid,
    p_invoice uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (invoice_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry sales_invoices%ROWTYPE;
    party organizations%ROWTYPE;
    contact_label text;
    profile accounting_settings%ROWTYPE;
    line sales_invoice_lines%ROWTYPE;
    amounts record;
    tax tax_codes%ROWTYPE;
    account_company uuid;
    account_type text;
    account_active boolean;
    receivable uuid;
    period_id uuid;
    assigned text;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    header_subtotal numeric;
    header_discount numeric;
    header_tax numeric;
    header_total numeric;
BEGIN
    fingerprint := p_invoice::text || '|' || p_version::text;
    existing_document := sales_take_idempotency(p_company, 'issue_invoice', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        invoice_id := existing_document;
        SELECT sales_invoices.journal_id, sales_invoices.document_number
        INTO journal_id, document_number
        FROM sales_invoices
        WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry
    FROM sales_invoices
    WHERE id = p_invoice AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'draft' THEN
        RAISE EXCEPTION 'invoice_not_draft' USING ERRCODE = '23514';
    END IF;
    IF entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'stale_version' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company
      AND state = 'open'
      AND entry.invoice_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO party
    FROM organizations
    WHERE id = entry.organization_id AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND OR NOT party.is_customer OR NOT party.active THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    contact_label := '';
    IF entry.contact_id IS NOT NULL THEN
        SELECT name INTO contact_label
        FROM organization_contacts
        WHERE id = entry.contact_id AND organization_id = party.id;
        IF contact_label IS NULL THEN
            RAISE EXCEPTION 'contact_mismatch' USING ERRCODE = '23514';
        END IF;
    END IF;

    SELECT account_id INTO receivable
    FROM control_accounts
    WHERE company_id = p_company AND role = 'accounts_receivable'
    FOR UPDATE;
    IF receivable IS NULL THEN
        RAISE EXCEPTION 'receivable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, active INTO account_company, account_active
    FROM accounting_accounts
    WHERE id = receivable
    FOR UPDATE;
    IF account_company IS DISTINCT FROM p_company OR NOT account_active THEN
        RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM sales_invoice_lines WHERE invoice_id = entry.id) THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;

    FOR line IN
        SELECT * FROM sales_invoice_lines
        WHERE invoice_id = entry.id
        ORDER BY line_number
        FOR UPDATE
    LOOP
        IF line.revenue_account_id IS NULL THEN
            RAISE EXCEPTION 'revenue_account' USING ERRCODE = '23514';
        END IF;
        SELECT company_id, account_type, active
        INTO account_company, account_type, account_active
        FROM accounting_accounts
        WHERE id = line.revenue_account_id
        FOR UPDATE;
        IF account_company IS NULL OR account_company <> p_company OR account_type <> 'income' OR NOT account_active THEN
            RAISE EXCEPTION 'revenue_account' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO tax FROM tax_codes WHERE id = line.tax_code_id FOR UPDATE;
        IF NOT FOUND OR tax.company_id <> p_company OR NOT tax.active THEN
            RAISE EXCEPTION 'tax_code_inactive' USING ERRCODE = '23514';
        END IF;
        IF tax.treatment = 'standard' AND tax.output_account_id IS NULL THEN
            RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
        END IF;
        IF tax.output_account_id IS NOT NULL THEN
            SELECT company_id, account_type, active
            INTO account_company, account_type, account_active
            FROM accounting_accounts
            WHERE id = tax.output_account_id
            FOR UPDATE;
            IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'liability' OR NOT account_active THEN
                RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
            END IF;
        END IF;
        SELECT * INTO amounts
        FROM sales_line_amounts(
            line.quantity, line.unit_price, line.discount_kind, line.discount_value, tax.rate
        );
        IF amounts.extended_amount IS DISTINCT FROM line.extended_amount
           OR amounts.discount_amount IS DISTINCT FROM line.discount_amount
           OR amounts.net_amount IS DISTINCT FROM line.net_amount
           OR amounts.tax_amount IS DISTINCT FROM line.tax_amount
           OR amounts.line_total IS DISTINCT FROM line.line_total
           OR amounts.discount_amount > amounts.extended_amount
        THEN
            RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
        END IF;
        UPDATE sales_invoice_lines
        SET tax_code = tax.code,
            tax_name = tax.name,
            tax_treatment = tax.treatment,
            tax_rate = tax.rate,
            output_account_id = tax.output_account_id
        WHERE id = line.id;
    END LOOP;

    SELECT COALESCE(SUM(extended_amount), 0), COALESCE(SUM(discount_amount), 0),
           COALESCE(SUM(tax_amount), 0), COALESCE(SUM(line_total), 0)
    INTO header_subtotal, header_discount, header_tax, header_total
    FROM sales_invoice_lines
    WHERE invoice_id = entry.id;
    IF header_total <= 0
       OR header_subtotal IS DISTINCT FROM entry.subtotal
       OR header_discount IS DISTINCT FROM entry.discount_total
       OR header_tax IS DISTINCT FROM entry.tax_total
       OR header_total IS DISTINCT FROM entry.total
    THEN
        RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO profile FROM accounting_settings WHERE company_id = p_company;
    PERFORM reference_context(entry.vertical_id, entry.invoice_date, entry.group_numbering, entry.id);
    assigned := allocate_document_number(p_company, 'invoice');

    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company,
        entry.invoice_date,
        left('Sales invoice ' || assigned, 200),
        left(assigned, 40),
        'draft',
        p_actor,
        'sales_invoice',
        entry.id
    ) RETURNING id, version INTO new_journal, journal_version;

    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id, line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, receivable AS account_id, 'Customer receivables'::text AS line_description,
               header_total AS debit, 0::numeric AS credit
        UNION ALL
        SELECT 1, revenue_account_id, 'Sales revenue', 0::numeric, SUM(net_amount)
        FROM sales_invoice_lines
        WHERE invoice_id = entry.id AND net_amount > 0
        GROUP BY revenue_account_id
        UNION ALL
        SELECT 2, output_account_id, 'Output VAT', 0::numeric, SUM(tax_amount)
        FROM sales_invoice_lines
        WHERE invoice_id = entry.id AND tax_amount > 0
        GROUP BY output_account_id
    ) AS posted_lines;

    internal_key := 'si' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);

    UPDATE sales_invoices
    SET state = 'issued',
        document_number = assigned,
        journal_id = new_journal,
        customer_name = party.name,
        customer_address = party.billing_address,
        customer_tax_identifier = party.tax_identifier,
        contact_name = contact_label,
        company_legal_name = profile.legal_name,
        company_address = profile.address,
        company_tax_identifier = profile.tax_identifier,
        company_phone = profile.phone,
        company_email = profile.email,
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id;

    INSERT INTO sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (
        p_company, 'issue_invoice', p_key, fingerprint, entry.id
    );
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'sales_invoice_issued', 'success', p_actor, p_company, new_journal, 'sales invoice issued'
    );
    invoice_id := entry.id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_customer_receipt(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_amount numeric,
    p_reference text,
    p_description text,
    p_allocations jsonb
) RETURNS TABLE (receipt_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    party organizations%ROWTYPE;
    profile accounting_settings%ROWTYPE;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    receivable uuid;
    period_id uuid;
    element jsonb;
    invoice_uuid uuid;
    allocation_amount numeric;
    allocated_total numeric := 0;
    seen_ids uuid[] := ARRAY[]::uuid[];
    invoice_customer uuid;
    invoice_state text;
    invoice_company uuid;
    outstanding numeric;
    assigned text;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    new_receipt uuid;
    reference_text text;
    description_text text;
BEGIN
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 OR p_amount > 99999999999999999.999 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    reference_text := COALESCE(p_reference, '');
    description_text := COALESCE(p_description, '');
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'invoice_id', item->>'invoice_id',
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY item->>'invoice_id'), '[]'::jsonb)
    INTO normalized
    FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item;
    fingerprint := p_organization::text || '|' || p_date::text || '|' || p_cash_account::text
        || '|' || sales_money_text(p_amount) || '|' || reference_text || '|' || description_text
        || '|' || normalized::text;
    existing_document := sales_take_idempotency(p_company, 'post_receipt', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        receipt_id := existing_document;
        SELECT customer_receipts.journal_id, customer_receipts.document_number
        INTO journal_id, document_number
        FROM customer_receipts
        WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party
    FROM organizations
    WHERE id = p_organization AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND OR NOT party.is_customer OR NOT party.active THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO receivable
    FROM control_accounts
    WHERE company_id = p_company AND role = 'accounts_receivable'
    FOR UPDATE;
    IF receivable IS NULL THEN
        RAISE EXCEPTION 'receivable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, account_type, active
    INTO cash_company, cash_type, cash_active
    FROM accounting_accounts
    WHERE id = p_cash_account
    FOR UPDATE;
    IF cash_company IS NULL OR cash_company <> p_company OR cash_type <> 'asset'
       OR NOT cash_active OR p_cash_account = receivable THEN
        RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
    END IF;

    FOR element IN
        SELECT item FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item
        ORDER BY (item->>'invoice_id')
    LOOP
        invoice_uuid := (element->>'invoice_id')::uuid;
        allocation_amount := (element->>'amount')::numeric;
        IF allocation_amount IS NULL OR allocation_amount <= 0 OR scale(allocation_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF invoice_uuid = ANY(seen_ids) THEN
            RAISE EXCEPTION 'duplicate_invoice_allocation' USING ERRCODE = '23514';
        END IF;
        seen_ids := array_append(seen_ids, invoice_uuid);
        SELECT company_id, organization_id, state,
               total - COALESCE((
                   SELECT SUM(amount) FROM receipt_allocations
                   WHERE invoice_id = sales_invoices.id AND release_date IS NULL
               ), 0)
        INTO invoice_company, invoice_customer, invoice_state, outstanding
        FROM sales_invoices
        WHERE id = invoice_uuid
        FOR UPDATE;
        IF invoice_company IS NULL OR invoice_company <> p_company THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        IF invoice_state IS DISTINCT FROM 'issued' THEN
            RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
        END IF;
        IF invoice_customer IS DISTINCT FROM p_organization THEN
            RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
        END IF;
        IF allocation_amount > outstanding THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
        allocated_total := allocated_total + allocation_amount;
    END LOOP;
    IF allocated_total > p_amount THEN
        RAISE EXCEPTION 'allocation_exceeds_receipt' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO profile FROM accounting_settings WHERE company_id = p_company;
    PERFORM reference_context(NULLIF(current_setting('zoom.posting_vertical', true), '')::uuid, p_date, current_setting('zoom.group_numbering', true) = 'explicit', NULL);
    assigned := allocate_document_number(p_company, 'receipt');
    new_receipt := gen_random_uuid();
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company,
        p_date,
        left('Customer receipt ' || assigned, 200),
        left(assigned, 40),
        'draft',
        p_actor,
        'customer_receipt',
        new_receipt
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (new_journal, 1, p_cash_account, 'Customer receipt', p_amount, 0),
        (new_journal, 2, receivable, 'Customer receivables', 0, p_amount);
    internal_key := 'cr' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);

    INSERT INTO customer_receipts (
        id, company_id, organization_id, receipt_date, cash_account_id, amount, reference,
        description, document_number, state, journal_id, customer_name, customer_address,
        customer_tax_identifier, company_legal_name, company_address, company_tax_identifier,
        company_phone, company_email, created_by
    ) VALUES (
        new_receipt, p_company, p_organization, p_date, p_cash_account, p_amount, reference_text,
        description_text, assigned, 'posted', new_journal, party.name, party.billing_address,
        party.tax_identifier, profile.legal_name, profile.address, profile.tax_identifier,
        profile.phone, profile.email, p_actor
    );
    INSERT INTO receipt_allocations (
        company_id, receipt_id, invoice_id, amount, allocation_date
    )
    SELECT p_company, new_receipt, (item->>'invoice_id')::uuid, (item->>'amount')::numeric, p_date
    FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item;

    INSERT INTO sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (
        p_company, 'post_receipt', p_key, fingerprint, new_receipt
    );
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'customer_receipt_posted', 'success', p_actor, p_company, new_journal, 'customer receipt posted'
    );
    receipt_id := new_receipt;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_supplier_bill(
    p_company uuid,
    p_bill uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (bill_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry supplier_bills%ROWTYPE;
    party organizations%ROWTYPE;
    contact_label text;
    profile accounting_settings%ROWTYPE;
    line supplier_bill_lines%ROWTYPE;
    amounts record;
    tax tax_codes%ROWTYPE;
    payable uuid;
    period_id uuid;
    assigned text;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    header_subtotal numeric;
    header_discount numeric;
    header_tax numeric;
    header_total numeric;
BEGIN
    fingerprint := p_bill::text || '|' || p_version::text;
    existing_document := purchase_take_idempotency(p_company, 'post_bill', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        bill_id := existing_document;
        SELECT supplier_bills.journal_id, supplier_bills.document_number
        INTO journal_id, document_number
        FROM supplier_bills
        WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry
    FROM supplier_bills
    WHERE id = p_bill AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'draft' THEN
        RAISE EXCEPTION 'bill_not_draft' USING ERRCODE = '23514';
    END IF;
    IF entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'stale_version' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open'
      AND entry.bill_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party
    FROM organizations
    WHERE id = entry.organization_id AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND OR NOT party.is_supplier OR NOT party.active THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    contact_label := '';
    IF entry.contact_id IS NOT NULL THEN
        SELECT name INTO contact_label
        FROM organization_contacts
        WHERE id = entry.contact_id AND organization_id = party.id;
        IF contact_label IS NULL THEN
            RAISE EXCEPTION 'contact_mismatch' USING ERRCODE = '23514';
        END IF;
    END IF;
    SELECT account_id INTO payable
    FROM control_accounts
    WHERE company_id = p_company AND role = 'accounts_payable'
    FOR SHARE;
    IF payable IS NULL THEN
        RAISE EXCEPTION 'payable_required' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM supplier_bill_lines WHERE bill_id = entry.id) THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;

    FOR line IN
        SELECT * FROM supplier_bill_lines WHERE bill_id = entry.id ORDER BY line_number FOR UPDATE
    LOOP
        PERFORM assert_purchase_account(p_company, line.account_id, line.classification);
        SELECT * INTO tax FROM tax_codes WHERE id = line.tax_code_id FOR SHARE;
        IF NOT FOUND OR tax.company_id <> p_company OR NOT tax.active THEN
            RAISE EXCEPTION 'tax_code_inactive' USING ERRCODE = '23514';
        END IF;
        IF line.recoverable AND tax.rate > 0 AND tax.input_account_id IS NULL THEN
            RAISE EXCEPTION 'input_vat_required' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO amounts
        FROM sales_line_amounts(
            line.quantity, line.unit_price, line.discount_kind, line.discount_value, tax.rate
        );
        IF amounts.net_amount IS DISTINCT FROM line.net_amount
           OR amounts.tax_amount IS DISTINCT FROM line.tax_amount
           OR amounts.line_total IS DISTINCT FROM line.line_total
           OR amounts.extended_amount IS DISTINCT FROM line.extended_amount
           OR amounts.discount_amount IS DISTINCT FROM line.discount_amount THEN
            RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
        END IF;
        UPDATE supplier_bill_lines
        SET tax_code = tax.code,
            tax_name = tax.name,
            tax_treatment = tax.treatment,
            tax_rate = tax.rate,
            input_account_id = CASE WHEN line.recoverable THEN tax.input_account_id ELSE NULL END
        WHERE id = line.id;
    END LOOP;

    SELECT COALESCE(SUM(extended_amount), 0), COALESCE(SUM(discount_amount), 0),
           COALESCE(SUM(tax_amount), 0), COALESCE(SUM(line_total), 0)
    INTO header_subtotal, header_discount, header_tax, header_total
    FROM supplier_bill_lines
    WHERE bill_id = entry.id;
    IF header_total <= 0
       OR header_subtotal IS DISTINCT FROM entry.subtotal
       OR header_discount IS DISTINCT FROM entry.discount_total
       OR header_tax IS DISTINCT FROM entry.tax_total
       OR header_total IS DISTINCT FROM entry.total THEN
        RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO profile FROM accounting_settings WHERE company_id = p_company;
    PERFORM reference_context(entry.vertical_id, entry.bill_date, entry.group_numbering, entry.id);
    assigned := allocate_document_number(p_company, 'bill');
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, entry.bill_date, left('Supplier bill ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'supplier_bill', entry.id
    ) RETURNING id, version INTO new_journal, journal_version;

    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id,
           line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, account_id,
               'Purchase cost'::text AS line_description,
               SUM(purchase_line_cost(net_amount, tax_amount, recoverable)) AS debit,
               0::numeric AS credit
        FROM supplier_bill_lines
        WHERE bill_id = entry.id
          AND purchase_line_cost(net_amount, tax_amount, recoverable) > 0
        GROUP BY account_id
        UNION ALL
        SELECT 1, input_account_id, 'Input VAT', SUM(tax_amount), 0::numeric
        FROM supplier_bill_lines
        WHERE bill_id = entry.id AND recoverable AND tax_amount > 0
        GROUP BY input_account_id
        UNION ALL
        SELECT 2, payable, 'Accounts payable', 0::numeric, header_total
    ) AS posted_lines;

    internal_key := 'sb' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);

    UPDATE supplier_bills
    SET state = 'posted',
        document_number = assigned,
        journal_id = new_journal,
        supply_date = COALESCE(supply_date, bill_date),
        supplier_name = party.name,
        supplier_address = party.billing_address,
        supplier_tax_identifier = party.tax_identifier,
        contact_name = contact_label,
        company_legal_name = profile.legal_name,
        company_address = profile.address,
        company_tax_identifier = profile.tax_identifier,
        company_phone = profile.phone,
        company_email = profile.email,
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id;

    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_bill', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'supplier_bill_posted', 'success', p_actor, p_company, new_journal, 'supplier bill posted'
    );
    bill_id := entry.id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_direct_expense(
    p_company uuid,
    p_expense uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (expense_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry direct_expenses%ROWTYPE;
    party organizations%ROWTYPE;
    payee text := '';
    line direct_expense_lines%ROWTYPE;
    amounts record;
    tax tax_codes%ROWTYPE;
    credit_account uuid;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    period_id uuid;
    assigned text;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    header_subtotal numeric;
    header_discount numeric;
    header_tax numeric;
    header_total numeric;
    credit_label text;
BEGIN
    fingerprint := p_expense::text || '|' || p_version::text;
    existing_document := purchase_take_idempotency(p_company, 'post_expense', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        expense_id := existing_document;
        SELECT direct_expenses.journal_id, direct_expenses.document_number
        INTO journal_id, document_number
        FROM direct_expenses WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO entry FROM direct_expenses WHERE id = p_expense AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'draft' OR entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'expense_not_draft' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND entry.expense_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    IF entry.settlement = 'employee' THEN
        IF entry.organization_id IS NULL THEN
            RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO party FROM organizations
        WHERE id = entry.organization_id AND company_id = p_company FOR SHARE;
        IF NOT FOUND OR NOT party.is_supplier OR NOT party.active THEN
            RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
        END IF;
        payee := party.name;
        SELECT account_id INTO credit_account FROM control_accounts
        WHERE company_id = p_company AND role = 'employee_reimbursements';
        IF credit_account IS NULL THEN
            RAISE EXCEPTION 'employee_payable_required' USING ERRCODE = '23514';
        END IF;
        credit_label := 'Employee reimbursement';
    ELSE
        IF entry.cash_account_id IS NULL THEN
            RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
        END IF;
        SELECT company_id, account_type, active
        INTO cash_company, cash_type, cash_active
        FROM accounting_accounts WHERE id = entry.cash_account_id FOR SHARE;
        IF cash_company IS DISTINCT FROM p_company OR cash_type IS DISTINCT FROM 'asset' OR NOT cash_active THEN
            RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
        END IF;
        credit_account := entry.cash_account_id;
        credit_label := 'Cash paid';
        IF entry.organization_id IS NOT NULL THEN
            SELECT * INTO party FROM organizations
            WHERE id = entry.organization_id AND company_id = p_company;
            IF NOT FOUND OR NOT party.is_supplier THEN
                RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
            END IF;
            payee := party.name;
        END IF;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM direct_expense_lines WHERE expense_id = entry.id) THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    FOR line IN
        SELECT * FROM direct_expense_lines WHERE expense_id = entry.id ORDER BY line_number FOR UPDATE
    LOOP
        PERFORM assert_purchase_account(p_company, line.account_id, line.classification);
        IF line.account_id = credit_account THEN
            RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO tax FROM tax_codes WHERE id = line.tax_code_id;
        IF NOT FOUND OR tax.company_id <> p_company OR NOT tax.active THEN
            RAISE EXCEPTION 'tax_code_inactive' USING ERRCODE = '23514';
        END IF;
        IF line.recoverable AND tax.rate > 0 AND tax.input_account_id IS NULL THEN
            RAISE EXCEPTION 'input_vat_required' USING ERRCODE = '23514';
        END IF;
        IF line.recoverable AND tax.input_account_id = credit_account THEN
            RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO amounts FROM sales_line_amounts(
            line.quantity, line.unit_price, line.discount_kind, line.discount_value, tax.rate
        );
        IF amounts.net_amount IS DISTINCT FROM line.net_amount
           OR amounts.tax_amount IS DISTINCT FROM line.tax_amount
           OR amounts.line_total IS DISTINCT FROM line.line_total THEN
            RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
        END IF;
        UPDATE direct_expense_lines
        SET input_account_id = CASE WHEN line.recoverable THEN tax.input_account_id ELSE NULL END
        WHERE id = line.id;
    END LOOP;
    SELECT COALESCE(SUM(extended_amount), 0), COALESCE(SUM(discount_amount), 0),
           COALESCE(SUM(tax_amount), 0), COALESCE(SUM(line_total), 0)
    INTO header_subtotal, header_discount, header_tax, header_total
    FROM direct_expense_lines WHERE expense_id = entry.id;
    IF header_total <= 0
       OR header_total IS DISTINCT FROM entry.total
       OR header_tax IS DISTINCT FROM entry.tax_total
       OR header_subtotal IS DISTINCT FROM entry.subtotal
       OR header_discount IS DISTINCT FROM entry.discount_total THEN
        RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
    END IF;
    PERFORM reference_context(entry.vertical_id, entry.expense_date, entry.group_numbering, entry.id);
    assigned := allocate_document_number(p_company, 'expense');
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, entry.expense_date, left('Expense ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'direct_expense', entry.id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id,
           line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, account_id, 'Expense'::text AS line_description,
               SUM(purchase_line_cost(net_amount, tax_amount, recoverable)) AS debit,
               0::numeric AS credit
        FROM direct_expense_lines
        WHERE expense_id = entry.id
          AND purchase_line_cost(net_amount, tax_amount, recoverable) > 0
        GROUP BY account_id
        UNION ALL
        SELECT 1, input_account_id, 'Input VAT', SUM(tax_amount), 0::numeric
        FROM direct_expense_lines
        WHERE expense_id = entry.id AND recoverable AND tax_amount > 0
        GROUP BY input_account_id
        UNION ALL
        SELECT 2, credit_account, credit_label, 0::numeric, header_total
    ) AS posted_lines;
    internal_key := 'ex' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);
    UPDATE direct_expenses
    SET state = 'posted',
        document_number = assigned,
        journal_id = new_journal,
        payee_name = payee,
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id;
    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_expense', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'direct_expense_posted', 'success', p_actor, p_company, new_journal, 'direct expense posted'
    );
    expense_id := entry.id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_supplier_payment(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_amount numeric,
    p_reference text,
    p_description text,
    p_role text,
    p_allocations jsonb
) RETURNS TABLE (payment_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    party organizations%ROWTYPE;
    payable uuid;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    period_id uuid;
    element jsonb;
    target_id uuid;
    allocation_amount numeric;
    allocated_total numeric := 0;
    seen_ids uuid[] := ARRAY[]::uuid[];
    target_company uuid;
    target_party uuid;
    target_state text;
    target_settlement text;
    outstanding numeric;
    assigned text;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    new_payment uuid;
    reference_text text;
    description_text text;
BEGIN
    IF p_role NOT IN ('accounts_payable', 'employee_reimbursements') THEN
        RAISE EXCEPTION 'payment_role' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 OR p_amount > 99999999999999999.999 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    reference_text := COALESCE(p_reference, '');
    description_text := COALESCE(p_description, '');
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'target_id', item->>'target_id',
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY item->>'target_id'), '[]'::jsonb)
    INTO normalized
    FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item;
    fingerprint := p_organization::text || '|' || p_date::text || '|' || p_cash_account::text
        || '|' || sales_money_text(p_amount) || '|' || p_role || '|' || reference_text
        || '|' || description_text || '|' || normalized::text;
    existing_document := purchase_take_idempotency(p_company, 'post_payment', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        payment_id := existing_document;
        SELECT supplier_payments.journal_id, supplier_payments.document_number
        INTO journal_id, document_number
        FROM supplier_payments WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party FROM organizations
    WHERE id = p_organization AND company_id = p_company FOR SHARE;
    IF NOT FOUND OR NOT party.is_supplier OR NOT party.active THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO payable FROM control_accounts
    WHERE company_id = p_company AND role = p_role FOR SHARE;
    IF payable IS NULL THEN
        RAISE EXCEPTION 'payable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, account_type, active INTO cash_company, cash_type, cash_active
    FROM accounting_accounts WHERE id = p_cash_account FOR SHARE;
    IF cash_company IS NULL OR cash_company <> p_company OR cash_type <> 'asset'
       OR NOT cash_active OR p_cash_account = payable THEN
        RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
    END IF;
    FOR element IN
        SELECT item FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item
        ORDER BY (item->>'target_id')
    LOOP
        target_id := (element->>'target_id')::uuid;
        allocation_amount := (element->>'amount')::numeric;
        IF allocation_amount IS NULL OR allocation_amount <= 0 OR scale(allocation_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF target_id = ANY(seen_ids) THEN
            RAISE EXCEPTION 'duplicate_invoice_allocation' USING ERRCODE = '23514';
        END IF;
        seen_ids := array_append(seen_ids, target_id);
        IF p_role = 'accounts_payable' THEN
            SELECT company_id, organization_id, state, total - COALESCE((
                SELECT SUM(amount) FROM supplier_payment_allocations
                WHERE bill_id = supplier_bills.id AND release_date IS NULL
            ), 0)
            INTO target_company, target_party, target_state, outstanding
            FROM supplier_bills WHERE id = target_id FOR UPDATE;
            IF target_company IS NULL THEN
                SELECT company_id, organization_id, 'posted', amount - COALESCE((
                    SELECT SUM(amount) FROM supplier_payment_allocations
                    WHERE opening_id = party_openings.id AND release_date IS NULL
                ), 0)
                INTO target_company, target_party, target_state, outstanding
                FROM party_openings
                WHERE id = target_id AND kind = 'payable'
                  AND (reversal_date IS NULL)
                FOR UPDATE;
            END IF;
            IF target_company IS NULL OR target_company <> p_company THEN
                RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
            END IF;
            IF target_state IS DISTINCT FROM 'posted' OR target_party IS DISTINCT FROM p_organization THEN
                RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
            END IF;
        ELSE
            SELECT company_id, organization_id, state, settlement, total - COALESCE((
                SELECT SUM(amount) FROM supplier_payment_allocations
                WHERE expense_id = direct_expenses.id AND release_date IS NULL
            ), 0)
            INTO target_company, target_party, target_state, target_settlement, outstanding
            FROM direct_expenses WHERE id = target_id FOR UPDATE;
            IF target_company IS NULL OR target_company <> p_company THEN
                RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
            END IF;
            IF target_state IS DISTINCT FROM 'posted' OR target_settlement IS DISTINCT FROM 'employee'
               OR target_party IS DISTINCT FROM p_organization THEN
                RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
            END IF;
        END IF;
        IF allocation_amount > outstanding THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
        allocated_total := allocated_total + allocation_amount;
    END LOOP;
    IF allocated_total > p_amount THEN
        RAISE EXCEPTION 'allocation_exceeds_receipt' USING ERRCODE = '23514';
    END IF;
    PERFORM reference_context(NULLIF(current_setting('zoom.posting_vertical', true), '')::uuid, p_date, current_setting('zoom.group_numbering', true) = 'explicit', NULL);
    assigned := allocate_document_number(p_company, 'payment');
    new_payment := gen_random_uuid();
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left('Supplier payment ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'supplier_payment', new_payment
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (new_journal, 1, payable, 'Supplier payable', p_amount, 0),
        (new_journal, 2, p_cash_account, 'Cash or bank', 0, p_amount);
    internal_key := 'sp' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);
    INSERT INTO supplier_payments (
        id, company_id, organization_id, liability_role, payment_date, cash_account_id, amount,
        reference, description, document_number, state, journal_id, supplier_name, created_by
    ) VALUES (
        new_payment, p_company, p_organization, p_role, p_date, p_cash_account, p_amount,
        reference_text, description_text, assigned, 'posted', new_journal, party.name, p_actor
    );
    INSERT INTO supplier_payment_allocations (
        company_id, payment_id, bill_id, expense_id, opening_id, amount, allocation_date
    )
    SELECT p_company, new_payment,
           CASE WHEN p_role = 'accounts_payable' AND EXISTS (
               SELECT 1 FROM supplier_bills WHERE id = (item->>'target_id')::uuid
           ) THEN (item->>'target_id')::uuid END,
           CASE WHEN p_role = 'employee_reimbursements' THEN (item->>'target_id')::uuid END,
           CASE WHEN p_role = 'accounts_payable' AND EXISTS (
               SELECT 1 FROM party_openings WHERE id = (item->>'target_id')::uuid
           ) THEN (item->>'target_id')::uuid END,
           (item->>'amount')::numeric, p_date
    FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item;
    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_payment', p_key, fingerprint, new_payment);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'supplier_payment_posted', 'success', p_actor, p_company, new_journal, 'supplier payment posted'
    );
    payment_id := new_payment;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_party_opening(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_kind text,
    p_date date,
    p_due date,
    p_amount numeric,
    p_reference text,
    p_description text
) RETURNS TABLE (opening_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    party organizations%ROWTYPE;
    control_role text;
    control_account uuid;
    equity uuid;
    period_id uuid;
    assigned_kind text;
    assigned text;
    new_opening uuid;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    reference_text text;
    description_text text;
BEGIN
    IF p_kind NOT IN ('receivable', 'payable') THEN
        RAISE EXCEPTION 'opening_kind' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL OR p_due IS NULL OR p_due < p_date THEN
        RAISE EXCEPTION 'due_before_invoice' USING ERRCODE = '23514';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    reference_text := COALESCE(p_reference, '');
    description_text := COALESCE(p_description, '');
    fingerprint := p_organization::text || '|' || p_kind || '|' || p_date::text || '|' || p_due::text
        || '|' || sales_money_text(p_amount) || '|' || reference_text || '|' || description_text;
    existing_document := purchase_take_idempotency(p_company, 'post_party_opening', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        opening_id := existing_document;
        SELECT party_openings.journal_id, party_openings.document_number
        INTO journal_id, document_number
        FROM party_openings WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party FROM organizations
    WHERE id = p_organization AND company_id = p_company FOR SHARE;
    IF NOT FOUND OR NOT party.active THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF p_kind = 'receivable' AND NOT party.is_customer THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    IF p_kind = 'payable' AND NOT party.is_supplier THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    control_role := CASE p_kind WHEN 'receivable' THEN 'accounts_receivable' ELSE 'accounts_payable' END;
    assigned_kind := CASE p_kind WHEN 'receivable' THEN 'receivable_opening' ELSE 'payable_opening' END;
    SELECT account_id INTO control_account FROM control_accounts
    WHERE company_id = p_company AND role = control_role;
    SELECT account_id INTO equity FROM control_accounts
    WHERE company_id = p_company AND role = 'opening_balance_equity';
    IF control_account IS NULL OR equity IS NULL THEN
        RAISE EXCEPTION 'opening_equity_required' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM journals
        WHERE company_id = p_company AND source_kind = 'opening' AND state = 'posted'
          AND source_id = control_account
    ) THEN
        RAISE EXCEPTION 'opening_double_count' USING ERRCODE = '23514';
    END IF;
    PERFORM reference_context(NULLIF(current_setting('zoom.posting_vertical', true), '')::uuid, p_date, current_setting('zoom.group_numbering', true) = 'explicit', NULL);
    assigned := allocate_document_number(p_company, assigned_kind);
    new_opening := gen_random_uuid();
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left('Party opening ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'party_opening', new_opening
    ) RETURNING id, version INTO new_journal, journal_version;
    IF p_kind = 'receivable' THEN
        INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
        VALUES
            (new_journal, 1, control_account, 'Opening receivable', p_amount, 0),
            (new_journal, 2, equity, 'Opening balance equity', 0, p_amount);
    ELSE
        INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
        VALUES
            (new_journal, 1, equity, 'Opening balance equity', p_amount, 0),
            (new_journal, 2, control_account, 'Opening payable', 0, p_amount);
    END IF;
    internal_key := 'po' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);
    INSERT INTO party_openings (
        id, company_id, organization_id, kind, document_date, due_date, amount, reference,
        description, document_number, journal_id, created_by
    ) VALUES (
        new_opening, p_company, p_organization, p_kind, p_date, p_due, p_amount, reference_text,
        description_text, assigned, new_journal, p_actor
    );
    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_party_opening', p_key, fingerprint, new_opening);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'party_opening_posted', 'success', p_actor, p_company, new_journal, 'party opening posted'
    );
    opening_id := new_opening;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_customer_correction(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_invoice uuid,
    p_kind text,
    p_date date,
    p_reference text,
    p_description text,
    p_lines jsonb
) RETURNS TABLE (correction_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    reference_text text;
    description_text text;
    entry sales_invoices%ROWTYPE;
    source sales_invoice_lines%ROWTYPE;
    element jsonb;
    computed jsonb := '[]'::jsonb;
    seen integer[] := ARRAY[]::integer[];
    line_no integer;
    basis_text text;
    qty numeric;
    requested_net numeric;
    slice record;
    db_qty numeric;
    db_net numeric;
    db_tax numeric;
    extra_qty numeric;
    extra_net numeric;
    extra_tax numeric;
    account_company uuid;
    account_type text;
    account_active boolean;
    receivable uuid;
    period_id uuid;
    header_net numeric;
    header_tax numeric;
    header_total numeric;
    assigned text;
    number_kind text;
    journal_kind text;
    meaning_text text;
    new_id uuid;
    new_journal uuid;
    journal_version bigint;
    open_amount numeric;
    apply_amount numeric;
BEGIN
    reference_text := COALESCE(p_reference, '');
    description_text := COALESCE(p_description, '');
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'correction_text' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_kind NOT IN ('credit', 'additional_charge') THEN
        RAISE EXCEPTION 'correction_kind' USING ERRCODE = '23514';
    END IF;
    IF jsonb_typeof(p_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(p_lines) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'line_number', (item->>'line_number'),
        'basis', item->>'basis',
        'quantity', COALESCE(item->>'quantity', ''),
        'net_amount', COALESCE(item->>'net_amount', '')
    ) ORDER BY (item->>'line_number')), '[]'::jsonb)
    INTO normalized
    FROM jsonb_array_elements(p_lines) AS item;
    fingerprint := p_invoice::text || '|' || p_kind || '|' || p_date::text || '|'
        || reference_text || '|' || description_text || '|' || normalized::text;
    existing_document := correction_take_idempotency(
        p_company, 'post_customer_correction', p_key, fingerprint
    );
    IF existing_document IS NOT NULL THEN
        correction_id := existing_document;
        SELECT c.journal_id, c.document_number INTO journal_id, document_number
        FROM customer_corrections c WHERE c.id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry FROM sales_invoices
    WHERE id = p_invoice AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'issued' THEN
        RAISE EXCEPTION 'source_not_posted' USING ERRCODE = '23514';
    END IF;
    IF p_date < entry.invoice_date THEN
        RAISE EXCEPTION 'correction_before_source' USING ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('invoice-correction:' || entry.id::text, 42));
    PERFORM 1 FROM customer_corrections WHERE source_invoice_id = entry.id FOR UPDATE;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM organizations
        WHERE id = entry.organization_id AND company_id = p_company AND is_customer AND active
    ) THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO receivable
    FROM journal_lines
    WHERE journal_id = entry.journal_id AND debit = entry.total
    LIMIT 1;
    IF receivable IS NULL THEN
        RAISE EXCEPTION 'receivable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, account_type, active INTO account_company, account_type, account_active
    FROM accounting_accounts WHERE id = receivable FOR UPDATE;
    IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'asset' OR NOT account_active THEN
        RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
    END IF;

    FOR element IN SELECT item FROM jsonb_array_elements(p_lines) AS item ORDER BY (item->>'line_number')
    LOOP
        IF COALESCE(element->>'line_number', '') !~ '^[0-9]+$' THEN
            RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
        END IF;
        line_no := (element->>'line_number')::integer;
        IF line_no = ANY(seen) THEN
            RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
        END IF;
        seen := array_append(seen, line_no);
        basis_text := element->>'basis';
        SELECT * INTO source FROM sales_invoice_lines
        WHERE invoice_id = entry.id AND line_number = line_no
        FOR UPDATE;
        IF NOT FOUND OR source.tax_rate IS NULL OR source.tax_treatment IS NULL OR source.revenue_account_id IS NULL THEN
            RAISE EXCEPTION 'source_not_posted' USING ERRCODE = '23514';
        END IF;
        BEGIN
            qty := NULLIF(element->>'quantity', '')::numeric;
            requested_net := NULLIF(element->>'net_amount', '')::numeric;
        EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END;
        SELECT COALESCE(SUM(l.quantity) FILTER (WHERE l.basis = 'quantity'), 0),
               COALESCE(SUM(l.net_amount), 0),
               COALESCE(SUM(l.tax_amount), 0)
        INTO db_qty, db_net, db_tax
        FROM customer_correction_lines l
        JOIN customer_corrections c ON c.id = l.correction_id
        WHERE l.source_line_id = source.id AND c.kind = p_kind
          AND c.state = 'posted' AND c.reversal_date IS NULL;
        SELECT COALESCE(SUM((item->>'quantity')::numeric) FILTER (WHERE item->>'basis' = 'quantity'), 0),
               COALESCE(SUM((item->>'net_amount')::numeric), 0),
               COALESCE(SUM((item->>'tax_amount')::numeric), 0)
        INTO extra_qty, extra_net, extra_tax
        FROM jsonb_array_elements(computed) AS item
        WHERE item->>'source_line_id' = source.id::text;
        SELECT * INTO slice FROM correction_slice(
            basis_text, qty, requested_net, source.quantity, source.net_amount, source.tax_amount,
            db_qty + extra_qty, db_net + extra_net, db_tax + extra_tax
        );
        IF slice.tax_amount > 0 AND source.output_account_id IS NULL THEN
            RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
        END IF;
        SELECT company_id, account_type, active INTO account_company, account_type, account_active
        FROM accounting_accounts WHERE id = source.revenue_account_id FOR UPDATE;
        IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'income' OR NOT account_active THEN
            RAISE EXCEPTION 'revenue_account' USING ERRCODE = '23514';
        END IF;
        IF source.output_account_id IS NOT NULL THEN
            SELECT company_id, account_type, active INTO account_company, account_type, account_active
            FROM accounting_accounts WHERE id = source.output_account_id FOR UPDATE;
            IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'liability' OR NOT account_active THEN
                RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
            END IF;
        END IF;
        computed := computed || jsonb_build_array(jsonb_build_object(
            'source_line_id', source.id,
            'line_number', line_no,
            'basis', basis_text,
            'description', source.description,
            'quantity', slice.quantity,
            'net_amount', slice.net_amount,
            'tax_amount', slice.tax_amount,
            'tax_code', COALESCE(source.tax_code, ''),
            'tax_treatment', source.tax_treatment,
            'tax_rate', source.tax_rate,
            'revenue_account_id', source.revenue_account_id,
            'output_account_id', source.output_account_id
        ));
    END LOOP;

    SELECT COALESCE(SUM((item->>'net_amount')::numeric), 0),
           COALESCE(SUM((item->>'tax_amount')::numeric), 0)
    INTO header_net, header_tax
    FROM jsonb_array_elements(computed) AS item;
    header_total := header_net + header_tax;
    IF header_total <= 0 THEN
        RAISE EXCEPTION 'credit_exceeds_remaining' USING ERRCODE = '23514';
    END IF;
    IF p_kind = 'credit' THEN
        number_kind := 'customer_credit';
        journal_kind := 'customer_credit';
        meaning_text := 'Customer credit note issued by us. It reduces sales revenue, output VAT, and the customer receivable. It does not move cash.';
    ELSE
        number_kind := 'customer_charge';
        journal_kind := 'customer_charge';
        meaning_text := 'Customer additional charge issued by us. It increases sales revenue, output VAT, and the customer receivable. It is not a supplier document.';
    END IF;
    PERFORM reference_context(entry.vertical_id, p_date, entry.group_numbering, NULL);
    assigned := allocate_document_number(p_company, number_kind);
    new_id := gen_random_uuid();
    PERFORM set_config('zoom.posting_vertical', COALESCE(entry.vertical_id::text, ''), true);
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left(meaning_text || ' ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, journal_kind, new_id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO customer_corrections (
        id, company_id, organization_id, source_invoice_id, kind, correction_date, reference,
        description, document_number, state, net_total, tax_total, total, journal_id,
        customer_name, meaning, created_by
    ) VALUES (
        new_id, p_company, entry.organization_id, entry.id, p_kind, p_date, reference_text,
        description_text, assigned, 'posted', header_net, header_tax, header_total, new_journal,
        entry.customer_name, meaning_text, p_actor
    );
    INSERT INTO customer_correction_lines (
        correction_id, source_line_id, line_number, basis, description, quantity, net_amount,
        tax_amount, line_total, tax_code, tax_treatment, tax_rate, revenue_account_id, output_account_id
    )
    SELECT new_id, (item->>'source_line_id')::uuid, (item->>'line_number')::integer, item->>'basis',
           item->>'description', (item->>'quantity')::numeric, (item->>'net_amount')::numeric,
           (item->>'tax_amount')::numeric,
           (item->>'net_amount')::numeric + (item->>'tax_amount')::numeric,
           item->>'tax_code', item->>'tax_treatment', (item->>'tax_rate')::numeric,
           (item->>'revenue_account_id')::uuid, NULLIF(item->>'output_account_id', '')::uuid
    FROM jsonb_array_elements(computed) AS item;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id,
           line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, revenue_account_id AS account_id,
               CASE WHEN p_kind = 'credit' THEN 'Sales credit' ELSE 'Additional sales charge' END AS line_description,
               CASE WHEN p_kind = 'credit' THEN SUM(net_amount) ELSE 0::numeric END AS debit,
               CASE WHEN p_kind = 'credit' THEN 0::numeric ELSE SUM(net_amount) END AS credit
        FROM customer_correction_lines
        WHERE correction_id = new_id AND net_amount > 0
        GROUP BY revenue_account_id
        UNION ALL
        SELECT 1, output_account_id,
               CASE WHEN p_kind = 'credit' THEN 'Output VAT credit' ELSE 'Output VAT charge' END,
               CASE WHEN p_kind = 'credit' THEN SUM(tax_amount) ELSE 0::numeric END,
               CASE WHEN p_kind = 'credit' THEN 0::numeric ELSE SUM(tax_amount) END
        FROM customer_correction_lines
        WHERE correction_id = new_id AND tax_amount > 0
        GROUP BY output_account_id
        UNION ALL
        SELECT 2, receivable,
               CASE WHEN p_kind = 'credit' THEN 'Customer receivable credit' ELSE 'Customer receivable charge' END,
               CASE WHEN p_kind = 'credit' THEN 0::numeric ELSE header_total END,
               CASE WHEN p_kind = 'credit' THEN header_total ELSE 0::numeric END
    ) AS posted_lines
    WHERE debit > 0 OR credit > 0;
    PERFORM post_journal(p_company, new_journal, p_actor, 'cc' || replace(new_journal::text, '-', ''), journal_version);
    IF p_kind = 'credit' THEN
        open_amount := invoice_amount_open(entry.id);
        apply_amount := LEAST(GREATEST(COALESCE(open_amount, 0), 0), header_total);
        IF apply_amount > 0 THEN
            INSERT INTO customer_credit_allocations (
                company_id, correction_id, invoice_id, amount, allocation_date
            ) VALUES (p_company, new_id, entry.id, apply_amount, p_date);
        END IF;
    END IF;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_customer_correction', p_key, fingerprint, new_id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('customer_correction_posted', 'success', p_actor, p_company, new_journal, meaning_text);
    PERFORM set_config('zoom.posting_vertical', '', true);
    correction_id := new_id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_supplier_correction(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_bill uuid,
    p_kind text,
    p_date date,
    p_reference text,
    p_description text,
    p_lines jsonb
) RETURNS TABLE (correction_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    reference_text text;
    description_text text;
    entry supplier_bills%ROWTYPE;
    source supplier_bill_lines%ROWTYPE;
    element jsonb;
    computed jsonb := '[]'::jsonb;
    seen integer[] := ARRAY[]::integer[];
    line_no integer;
    basis_text text;
    qty numeric;
    requested_net numeric;
    slice record;
    db_qty numeric;
    db_net numeric;
    db_tax numeric;
    extra_qty numeric;
    extra_net numeric;
    extra_tax numeric;
    cost_amount numeric;
    payable uuid;
    period_id uuid;
    header_net numeric;
    header_tax numeric;
    header_total numeric;
    assigned text;
    number_kind text;
    journal_kind text;
    meaning_text text;
    new_id uuid;
    new_journal uuid;
    journal_version bigint;
    open_amount numeric;
    apply_amount numeric;
    account_company uuid;
    account_type text;
    account_active boolean;
BEGIN
    reference_text := COALESCE(p_reference, '');
    description_text := COALESCE(p_description, '');
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'correction_text' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_kind NOT IN ('credit', 'additional_charge') THEN
        RAISE EXCEPTION 'correction_kind' USING ERRCODE = '23514';
    END IF;
    IF jsonb_typeof(p_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(p_lines) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'line_number', item->>'line_number',
        'basis', item->>'basis',
        'quantity', COALESCE(item->>'quantity', ''),
        'net_amount', COALESCE(item->>'net_amount', '')
    ) ORDER BY item->>'line_number'), '[]'::jsonb)
    INTO normalized FROM jsonb_array_elements(p_lines) AS item;
    fingerprint := p_bill::text || '|' || p_kind || '|' || p_date::text || '|'
        || reference_text || '|' || description_text || '|' || normalized::text;
    existing_document := correction_take_idempotency(
        p_company, 'post_supplier_correction', p_key, fingerprint
    );
    IF existing_document IS NOT NULL THEN
        correction_id := existing_document;
        SELECT c.journal_id, c.document_number INTO journal_id, document_number
        FROM supplier_corrections c WHERE c.id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO entry FROM supplier_bills
    WHERE id = p_bill AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'source_not_posted' USING ERRCODE = '23514';
    END IF;
    IF p_date < entry.bill_date THEN
        RAISE EXCEPTION 'correction_before_source' USING ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('bill-correction:' || entry.id::text, 42));
    PERFORM 1 FROM supplier_corrections WHERE source_bill_id = entry.id FOR UPDATE;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM organizations
        WHERE id = entry.organization_id AND company_id = p_company AND is_supplier AND active
    ) THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO payable FROM journal_lines
    WHERE journal_id = entry.journal_id AND credit = entry.total LIMIT 1;
    IF payable IS NULL THEN
        RAISE EXCEPTION 'payable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, account_type, active INTO account_company, account_type, account_active
    FROM accounting_accounts WHERE id = payable FOR UPDATE;
    IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'liability' OR NOT account_active THEN
        RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
    END IF;
    FOR element IN SELECT item FROM jsonb_array_elements(p_lines) AS item ORDER BY (item->>'line_number')
    LOOP
        IF COALESCE(element->>'line_number', '') !~ '^[0-9]+$' THEN
            RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
        END IF;
        line_no := (element->>'line_number')::integer;
        IF line_no = ANY(seen) THEN
            RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
        END IF;
        seen := array_append(seen, line_no);
        basis_text := element->>'basis';
        SELECT * INTO source FROM supplier_bill_lines
        WHERE bill_id = entry.id AND line_number = line_no FOR UPDATE;
        IF NOT FOUND OR source.tax_rate IS NULL THEN
            RAISE EXCEPTION 'source_not_posted' USING ERRCODE = '23514';
        END IF;
        BEGIN
            qty := NULLIF(element->>'quantity', '')::numeric;
            requested_net := NULLIF(element->>'net_amount', '')::numeric;
        EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END;
        SELECT COALESCE(SUM(l.quantity) FILTER (WHERE l.basis = 'quantity'), 0),
               COALESCE(SUM(l.net_amount), 0), COALESCE(SUM(l.tax_amount), 0)
        INTO db_qty, db_net, db_tax
        FROM supplier_correction_lines l
        JOIN supplier_corrections c ON c.id = l.correction_id
        WHERE l.source_line_id = source.id AND c.kind = p_kind
          AND c.state = 'posted' AND c.reversal_date IS NULL;
        SELECT COALESCE(SUM((item->>'quantity')::numeric) FILTER (WHERE item->>'basis' = 'quantity'), 0),
               COALESCE(SUM((item->>'net_amount')::numeric), 0),
               COALESCE(SUM((item->>'tax_amount')::numeric), 0)
        INTO extra_qty, extra_net, extra_tax
        FROM jsonb_array_elements(computed) AS item
        WHERE item->>'source_line_id' = source.id::text;
        SELECT * INTO slice FROM correction_slice(
            basis_text, qty, requested_net, source.quantity, source.net_amount, source.tax_amount,
            db_qty + extra_qty, db_net + extra_net, db_tax + extra_tax
        );
        IF source.recoverable AND slice.tax_amount > 0 AND source.input_account_id IS NULL THEN
            RAISE EXCEPTION 'input_vat_required' USING ERRCODE = '23514';
        END IF;
        PERFORM assert_purchase_account(p_company, source.account_id, source.classification);
        IF source.input_account_id IS NOT NULL THEN
            SELECT company_id, account_type, active INTO account_company, account_type, account_active
            FROM accounting_accounts WHERE id = source.input_account_id FOR UPDATE;
            IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'asset' OR NOT account_active THEN
                RAISE EXCEPTION 'input_vat_account' USING ERRCODE = '23514';
            END IF;
        END IF;
        cost_amount := CASE WHEN source.recoverable THEN slice.net_amount ELSE slice.net_amount + slice.tax_amount END;
        computed := computed || jsonb_build_array(jsonb_build_object(
            'source_line_id', source.id, 'line_number', line_no, 'basis', basis_text,
            'description', source.description, 'quantity', slice.quantity,
            'net_amount', slice.net_amount, 'tax_amount', slice.tax_amount,
            'cost_amount', cost_amount, 'tax_code', COALESCE(source.tax_code, ''),
            'tax_treatment', COALESCE(source.tax_treatment, ''), 'tax_rate', source.tax_rate,
            'recoverable', source.recoverable, 'account_id', source.account_id,
            'classification', source.classification, 'input_account_id', source.input_account_id
        ));
    END LOOP;
    SELECT COALESCE(SUM((item->>'net_amount')::numeric), 0),
           COALESCE(SUM((item->>'tax_amount')::numeric), 0)
    INTO header_net, header_tax FROM jsonb_array_elements(computed) AS item;
    header_total := header_net + header_tax;
    IF header_total <= 0 THEN
        RAISE EXCEPTION 'credit_exceeds_remaining' USING ERRCODE = '23514';
    END IF;
    IF p_kind = 'credit' THEN
        number_kind := 'supplier_credit';
        journal_kind := 'supplier_credit';
        meaning_text := 'Supplier credit recorded from the supplier. It reduces purchase cost or the asset, input VAT only where the original line was recoverable, and accounts payable. It does not move cash.';
    ELSE
        number_kind := 'supplier_charge';
        journal_kind := 'supplier_charge';
        meaning_text := 'Supplier additional charge recorded from the supplier. It increases purchase cost or the asset, input VAT only where the original line was recoverable, and accounts payable.';
    END IF;
    PERFORM reference_context(entry.vertical_id, p_date, entry.group_numbering, NULL);
    assigned := allocate_document_number(p_company, number_kind);
    new_id := gen_random_uuid();
    PERFORM set_config('zoom.posting_vertical', COALESCE(entry.vertical_id::text, ''), true);
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left(meaning_text || ' ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, journal_kind, new_id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO supplier_corrections (
        id, company_id, organization_id, source_bill_id, kind, correction_date, reference,
        description, document_number, state, net_total, tax_total, total, journal_id,
        supplier_name, meaning, created_by
    ) VALUES (
        new_id, p_company, entry.organization_id, entry.id, p_kind, p_date, reference_text,
        description_text, assigned, 'posted', header_net, header_tax, header_total, new_journal,
        entry.supplier_name, meaning_text, p_actor
    );
    INSERT INTO supplier_correction_lines (
        correction_id, source_line_id, line_number, basis, description, quantity, net_amount,
        tax_amount, cost_amount, line_total, tax_code, tax_treatment, tax_rate, recoverable,
        account_id, classification, input_account_id
    )
    SELECT new_id, (item->>'source_line_id')::uuid, (item->>'line_number')::integer, item->>'basis',
           item->>'description', (item->>'quantity')::numeric, (item->>'net_amount')::numeric,
           (item->>'tax_amount')::numeric, (item->>'cost_amount')::numeric,
           (item->>'net_amount')::numeric + (item->>'tax_amount')::numeric,
           item->>'tax_code', item->>'tax_treatment', (item->>'tax_rate')::numeric,
           (item->>'recoverable')::boolean, (item->>'account_id')::uuid, item->>'classification',
           NULLIF(item->>'input_account_id', '')::uuid
    FROM jsonb_array_elements(computed) AS item;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id,
           line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, account_id,
               CASE WHEN p_kind = 'credit' THEN 'Purchase credit' ELSE 'Additional purchase charge' END AS line_description,
               CASE WHEN p_kind = 'additional_charge' THEN SUM(cost_amount) ELSE 0::numeric END AS debit,
               CASE WHEN p_kind = 'credit' THEN SUM(cost_amount) ELSE 0::numeric END AS credit
        FROM supplier_correction_lines
        WHERE correction_id = new_id AND cost_amount > 0
        GROUP BY account_id
        UNION ALL
        SELECT 1, input_account_id,
               CASE WHEN p_kind = 'credit' THEN 'Input VAT credit' ELSE 'Input VAT charge' END,
               CASE WHEN p_kind = 'additional_charge' THEN SUM(tax_amount) ELSE 0::numeric END,
               CASE WHEN p_kind = 'credit' THEN SUM(tax_amount) ELSE 0::numeric END
        FROM supplier_correction_lines
        WHERE correction_id = new_id AND recoverable AND tax_amount > 0
        GROUP BY input_account_id
        UNION ALL
        SELECT 2, payable,
               CASE WHEN p_kind = 'credit' THEN 'Accounts payable credit' ELSE 'Accounts payable charge' END,
               CASE WHEN p_kind = 'credit' THEN header_total ELSE 0::numeric END,
               CASE WHEN p_kind = 'additional_charge' THEN header_total ELSE 0::numeric END
    ) AS posted_lines
    WHERE debit > 0 OR credit > 0;
    PERFORM post_journal(p_company, new_journal, p_actor, 'sc' || replace(new_journal::text, '-', ''), journal_version);
    IF p_kind = 'credit' THEN
        open_amount := bill_amount_open(entry.id);
        apply_amount := LEAST(GREATEST(COALESCE(open_amount, 0), 0), header_total);
        IF apply_amount > 0 THEN
            INSERT INTO supplier_credit_allocations (
                company_id, correction_id, bill_id, amount, allocation_date
            ) VALUES (p_company, new_id, entry.id, apply_amount, p_date);
        END IF;
    END IF;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_supplier_correction', p_key, fingerprint, new_id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('supplier_correction_posted', 'success', p_actor, p_company, new_journal, meaning_text);
    PERFORM set_config('zoom.posting_vertical', '', true);
    correction_id := new_id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_customer_refund(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_reference text,
    p_description text,
    p_applications jsonb
) RETURNS TABLE (refund_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    reference_text text := COALESCE(p_reference, '');
    description_text text := COALESCE(p_description, '');
    element jsonb;
    party organizations%ROWTYPE;
    period_id uuid;
    target uuid;
    application_amount numeric;
    seen uuid[] := ARRAY[]::uuid[];
    total_amount numeric := 0;
    vertical_id uuid;
    vertical_seen boolean := false;
    control_account uuid;
    found_account uuid;
    found_vertical uuid;
    found_party uuid;
    found_date date;
    found_state text;
    available numeric;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    assigned text;
    new_id uuid;
    new_journal uuid;
    journal_version bigint;
    meaning_text text := 'Customer refund. Cash paid to settle an unapplied credit note or unused receipt. It does not change revenue.';
BEGIN
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'correction_text' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF jsonb_typeof(p_applications) IS DISTINCT FROM 'array' OR jsonb_array_length(p_applications) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'correction_id', COALESCE(item->>'correction_id', ''),
        'receipt_id', COALESCE(item->>'receipt_id', ''),
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY COALESCE(item->>'correction_id', ''), COALESCE(item->>'receipt_id', '')), '[]'::jsonb)
    INTO normalized FROM jsonb_array_elements(p_applications) AS item;
    fingerprint := p_organization::text || '|' || p_date::text || '|' || p_cash_account::text
        || '|' || reference_text || '|' || description_text || '|' || normalized::text;
    existing_document := correction_take_idempotency(p_company, 'post_customer_refund', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        refund_id := existing_document;
        SELECT r.journal_id, r.document_number INTO journal_id, document_number
        FROM customer_refunds r WHERE r.id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party FROM organizations
    WHERE id = p_organization AND company_id = p_company FOR UPDATE;
    IF NOT FOUND OR NOT party.is_customer OR NOT party.active THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    FOR element IN SELECT item FROM jsonb_array_elements(p_applications) AS item
    LOOP
        application_amount := (element->>'amount')::numeric;
        IF application_amount IS NULL OR application_amount <= 0 OR scale(application_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF COALESCE(element->>'correction_id', '') <> '' AND COALESCE(element->>'receipt_id', '') <> '' THEN
            RAISE EXCEPTION 'refund_target' USING ERRCODE = '23514';
        END IF;
        IF COALESCE(element->>'correction_id', '') <> '' THEN
            target := (element->>'correction_id')::uuid;
            IF target = ANY(seen) THEN
                RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
            END IF;
            seen := array_append(seen, target);
            SELECT c.organization_id, c.vertical_id, c.correction_date, c.state, jl.account_id, customer_credit_unapplied(c.id)
            INTO found_party, found_vertical, found_date, found_state, found_account, available
            FROM customer_corrections c
            JOIN journal_lines jl ON jl.journal_id = c.journal_id AND jl.credit = c.total
            WHERE c.id = target AND c.company_id = p_company AND c.kind = 'credit'
            FOR UPDATE OF c;
            IF found_party IS NULL THEN
                RAISE EXCEPTION 'not_credit' USING ERRCODE = '23514';
            END IF;
        ELSIF COALESCE(element->>'receipt_id', '') <> '' THEN
            target := (element->>'receipt_id')::uuid;
            IF target = ANY(seen) THEN
                RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
            END IF;
            seen := array_append(seen, target);
            SELECT r.organization_id, r.vertical_id, r.receipt_date, r.state, jl.account_id, customer_receipt_unapplied(r.id)
            INTO found_party, found_vertical, found_date, found_state, found_account, available
            FROM customer_receipts r
            JOIN journal_lines jl ON jl.journal_id = r.journal_id AND jl.credit = r.amount
            WHERE r.id = target AND r.company_id = p_company
            FOR UPDATE OF r;
            IF found_party IS NULL THEN
                RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
            END IF;
        ELSE
            RAISE EXCEPTION 'refund_target' USING ERRCODE = '23514';
        END IF;
        IF found_state IS DISTINCT FROM 'posted' OR found_party IS DISTINCT FROM p_organization THEN
            RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
        END IF;
        IF p_date < found_date THEN
            RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
        END IF;
        IF application_amount > COALESCE(available, 0) THEN
            RAISE EXCEPTION 'refund_exceeds_credit' USING ERRCODE = '23514';
        END IF;
        IF NOT vertical_seen THEN
            vertical_id := found_vertical;
            control_account := found_account;
            vertical_seen := true;
        ELSIF vertical_id IS DISTINCT FROM found_vertical THEN
            RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
        ELSIF control_account IS DISTINCT FROM found_account THEN
            RAISE EXCEPTION 'refund_account' USING ERRCODE = '23514';
        END IF;
        total_amount := total_amount + application_amount;
    END LOOP;
    SELECT company_id, account_type, active INTO cash_company, cash_type, cash_active
    FROM accounting_accounts WHERE id = p_cash_account FOR UPDATE;
    IF cash_company IS DISTINCT FROM p_company OR cash_type IS DISTINCT FROM 'asset'
       OR NOT cash_active OR p_cash_account = control_account THEN
        RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
    END IF;
    PERFORM reference_context(
        vertical_id, p_date,
        vertical_id IS NULL AND (
            EXISTS (SELECT 1 FROM customer_corrections c WHERE c.id = ANY(seen) AND c.group_numbering)
            OR EXISTS (SELECT 1 FROM customer_receipts r WHERE r.id = ANY(seen) AND r.group_numbering)
        ), NULL);
    assigned := allocate_document_number(p_company, 'customer_refund');
    new_id := gen_random_uuid();
    PERFORM set_config('zoom.posting_vertical', COALESCE(vertical_id::text, ''), true);
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left('Customer refund ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'customer_refund', new_id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (new_journal, 1, control_account, 'Customer receivable refund', total_amount, 0),
        (new_journal, 2, p_cash_account, 'Customer refund', 0, total_amount);
    PERFORM post_journal(p_company, new_journal, p_actor, 'rf' || replace(new_journal::text, '-', ''), journal_version);
    INSERT INTO customer_refunds (
        id, company_id, organization_id, refund_date, cash_account_id, amount, reference,
        description, document_number, state, journal_id, customer_name, meaning, created_by
    ) VALUES (
        new_id, p_company, p_organization, p_date, p_cash_account, total_amount, reference_text,
        description_text, assigned, 'posted', new_journal, party.name, meaning_text, p_actor
    );
    INSERT INTO customer_refund_applications (company_id, refund_id, correction_id, receipt_id, amount)
    SELECT p_company, new_id,
           NULLIF(item->>'correction_id', '')::uuid,
           NULLIF(item->>'receipt_id', '')::uuid,
           (item->>'amount')::numeric
    FROM jsonb_array_elements(p_applications) AS item;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_customer_refund', p_key, fingerprint, new_id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('customer_refund_posted', 'success', p_actor, p_company, new_journal, meaning_text);
    PERFORM set_config('zoom.posting_vertical', '', true);
    refund_id := new_id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_supplier_refund(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_reference text,
    p_description text,
    p_applications jsonb
) RETURNS TABLE (refund_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    reference_text text := COALESCE(p_reference, '');
    description_text text := COALESCE(p_description, '');
    element jsonb;
    party organizations%ROWTYPE;
    period_id uuid;
    target uuid;
    application_amount numeric;
    seen uuid[] := ARRAY[]::uuid[];
    total_amount numeric := 0;
    vertical_id uuid;
    vertical_seen boolean := false;
    control_account uuid;
    found_account uuid;
    found_vertical uuid;
    found_party uuid;
    found_date date;
    found_state text;
    found_role text;
    available numeric;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    assigned text;
    new_id uuid;
    new_journal uuid;
    journal_version bigint;
    meaning_text text := 'Supplier refund. Cash received to settle an unapplied supplier credit or unused payment. It does not change cost.';
BEGIN
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'correction_text' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF jsonb_typeof(p_applications) IS DISTINCT FROM 'array' OR jsonb_array_length(p_applications) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'correction_id', COALESCE(item->>'correction_id', ''),
        'payment_id', COALESCE(item->>'payment_id', ''),
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY COALESCE(item->>'correction_id', ''), COALESCE(item->>'payment_id', '')), '[]'::jsonb)
    INTO normalized FROM jsonb_array_elements(p_applications) AS item;
    fingerprint := p_organization::text || '|' || p_date::text || '|' || p_cash_account::text
        || '|' || reference_text || '|' || description_text || '|' || normalized::text;
    existing_document := correction_take_idempotency(p_company, 'post_supplier_refund', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        refund_id := existing_document;
        SELECT r.journal_id, r.document_number INTO journal_id, document_number
        FROM supplier_refunds r WHERE r.id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party FROM organizations
    WHERE id = p_organization AND company_id = p_company FOR UPDATE;
    IF NOT FOUND OR NOT party.is_supplier OR NOT party.active THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    FOR element IN SELECT item FROM jsonb_array_elements(p_applications) AS item
    LOOP
        application_amount := (element->>'amount')::numeric;
        IF application_amount IS NULL OR application_amount <= 0 OR scale(application_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF COALESCE(element->>'correction_id', '') <> '' THEN
            target := (element->>'correction_id')::uuid;
            IF target = ANY(seen) THEN
                RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
            END IF;
            seen := array_append(seen, target);
            SELECT c.organization_id, c.vertical_id, c.correction_date, c.state, jl.account_id,
                   supplier_credit_unapplied(c.id), NULL::text
            INTO found_party, found_vertical, found_date, found_state, found_account, available, found_role
            FROM supplier_corrections c
            JOIN journal_lines jl ON jl.journal_id = c.journal_id AND jl.debit = c.total
            WHERE c.id = target AND c.company_id = p_company AND c.kind = 'credit'
            FOR UPDATE OF c;
            IF found_party IS NULL THEN
                RAISE EXCEPTION 'not_credit' USING ERRCODE = '23514';
            END IF;
        ELSIF COALESCE(element->>'payment_id', '') <> '' THEN
            target := (element->>'payment_id')::uuid;
            IF target = ANY(seen) THEN
                RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
            END IF;
            seen := array_append(seen, target);
            SELECT p.organization_id, p.vertical_id, p.payment_date, p.state, jl.account_id,
                   supplier_payment_unapplied(p.id), p.liability_role
            INTO found_party, found_vertical, found_date, found_state, found_account, available, found_role
            FROM supplier_payments p
            JOIN journal_lines jl ON jl.journal_id = p.journal_id AND jl.debit = p.amount
            WHERE p.id = target AND p.company_id = p_company
            FOR UPDATE OF p;
            IF found_party IS NULL THEN
                RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
            END IF;
            IF found_role IS DISTINCT FROM 'accounts_payable' THEN
                RAISE EXCEPTION 'reimbursement_unchanged' USING ERRCODE = '23514';
            END IF;
        ELSE
            RAISE EXCEPTION 'refund_target' USING ERRCODE = '23514';
        END IF;
        IF found_state IS DISTINCT FROM 'posted' OR found_party IS DISTINCT FROM p_organization THEN
            RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
        END IF;
        IF p_date < found_date THEN
            RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
        END IF;
        IF application_amount > COALESCE(available, 0) THEN
            RAISE EXCEPTION 'refund_exceeds_credit' USING ERRCODE = '23514';
        END IF;
        IF NOT vertical_seen THEN
            vertical_id := found_vertical;
            control_account := found_account;
            vertical_seen := true;
        ELSIF vertical_id IS DISTINCT FROM found_vertical THEN
            RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
        ELSIF control_account IS DISTINCT FROM found_account THEN
            RAISE EXCEPTION 'refund_account' USING ERRCODE = '23514';
        END IF;
        total_amount := total_amount + application_amount;
    END LOOP;
    SELECT company_id, account_type, active INTO cash_company, cash_type, cash_active
    FROM accounting_accounts WHERE id = p_cash_account FOR UPDATE;
    IF cash_company IS DISTINCT FROM p_company OR cash_type IS DISTINCT FROM 'asset'
       OR NOT cash_active OR p_cash_account = control_account THEN
        RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
    END IF;
    PERFORM reference_context(
        vertical_id, p_date,
        vertical_id IS NULL AND (
            EXISTS (SELECT 1 FROM supplier_corrections c WHERE c.id = ANY(seen) AND c.group_numbering)
            OR EXISTS (SELECT 1 FROM supplier_payments r WHERE r.id = ANY(seen) AND r.group_numbering)
        ), NULL);
    assigned := allocate_document_number(p_company, 'supplier_refund');
    new_id := gen_random_uuid();
    PERFORM set_config('zoom.posting_vertical', COALESCE(vertical_id::text, ''), true);
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left('Supplier refund ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'supplier_refund', new_id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (new_journal, 1, p_cash_account, 'Supplier refund', total_amount, 0),
        (new_journal, 2, control_account, 'Accounts payable refund', 0, total_amount);
    PERFORM post_journal(p_company, new_journal, p_actor, 'sr' || replace(new_journal::text, '-', ''), journal_version);
    INSERT INTO supplier_refunds (
        id, company_id, organization_id, refund_date, cash_account_id, amount, reference,
        description, document_number, state, journal_id, supplier_name, meaning, created_by
    ) VALUES (
        new_id, p_company, p_organization, p_date, p_cash_account, total_amount, reference_text,
        description_text, assigned, 'posted', new_journal, party.name, meaning_text, p_actor
    );
    INSERT INTO supplier_refund_applications (company_id, refund_id, correction_id, payment_id, amount)
    SELECT p_company, new_id,
           NULLIF(item->>'correction_id', '')::uuid,
           NULLIF(item->>'payment_id', '')::uuid,
           (item->>'amount')::numeric
    FROM jsonb_array_elements(p_applications) AS item;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_supplier_refund', p_key, fingerprint, new_id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('supplier_refund_posted', 'success', p_actor, p_company, new_journal, meaning_text);
    PERFORM set_config('zoom.posting_vertical', '', true);
    refund_id := new_id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION post_journal(
    p_company uuid,
    p_journal uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (journal_id uuid, posted_number bigint, journal_state text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_id uuid;
    existing_fp text;
    fingerprint text;
    entry journals%ROWTYPE;
    period_id uuid;
    new_number bigint;
    v_ref text;
    line_count integer;
    debit_total numeric;
    credit_total numeric;
    bad_lines integer;
BEGIN
    IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,80}$' THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_journal::text || '|' || p_version::text;

    SELECT * INTO entry
    FROM journals
    WHERE id = p_journal AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;

    SELECT keys.journal_id, keys.request_fingerprint
    INTO existing_id, existing_fp
    FROM ledger_idempotency_keys keys
    WHERE keys.company_id = p_company
      AND keys.action = 'post_journal'
      AND keys.idempotency_key = p_key;
    IF FOUND THEN
        IF existing_fp IS DISTINCT FROM fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        journal_id := existing_id;
        SELECT journals.posted_number, journals.state
        INTO posted_number, journal_state
        FROM journals
        WHERE id = existing_id;
        RETURN NEXT;
        RETURN;
    END IF;

    IF entry.state IS DISTINCT FROM 'draft' THEN
        RAISE EXCEPTION 'already_posted' USING ERRCODE = '23514';
    END IF;
    IF entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'stale_version' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    IF entry.accounting_date IS NULL OR char_length(btrim(entry.description)) = 0 THEN
        RAISE EXCEPTION 'journal_incomplete' USING ERRCODE = '23514';
    END IF;

    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company
      AND state = 'open'
      AND entry.accounting_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;

    PERFORM accounting_accounts.id
    FROM accounting_accounts
    JOIN journal_lines ON journal_lines.account_id = accounting_accounts.id
    WHERE journal_lines.journal_id = entry.id
    FOR UPDATE OF accounting_accounts;

    SELECT COUNT(*),
           COALESCE(SUM(debit), 0),
           COALESCE(SUM(credit), 0),
           COUNT(*) FILTER (
               WHERE NOT ((debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0))
           )
    INTO line_count, debit_total, credit_total, bad_lines
    FROM journal_lines
    WHERE journal_lines.journal_id = entry.id;
    IF line_count < 2 OR bad_lines > 0 OR debit_total <> credit_total OR debit_total <= 0 THEN
        RAISE EXCEPTION 'unbalanced_journal' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM journal_lines
        JOIN accounting_accounts ON accounting_accounts.id = journal_lines.account_id
        WHERE journal_lines.journal_id = entry.id
          AND (NOT accounting_accounts.active OR accounting_accounts.company_id <> p_company)
    ) THEN
        RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
    END IF;

    INSERT INTO journal_number_counters AS counters (company_id, last_number)
    VALUES (p_company, 1)
    ON CONFLICT (company_id) DO UPDATE
    SET last_number = counters.last_number + 1
    RETURNING last_number INTO new_number;

    v_ref := NULL;
    IF entry.accounting_date IS NOT NULL THEN
        BEGIN
            PERFORM reference_context(entry.vertical_id, entry.accounting_date, entry.group_numbering, entry.id);
            v_ref := allocate_document_number(p_company, 'journal');
        EXCEPTION
            WHEN SQLSTATE '23514' THEN
                IF SQLERRM NOT IN ('numbering_context_required', 'vertical_unmapped', 'series_required', 'document_date_required') THEN
                    RAISE;
                END IF;
        END;
    END IF;

    UPDATE journals
    SET state = 'posted',
        posted_number = new_number,
        business_reference = v_ref,
        posted_by = p_actor,
        posted_at = now(),
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id AND state = 'draft';

    UPDATE accounting_accounts
    SET classification_locked = true,
        updated_at = now()
    WHERE id IN (SELECT account_id FROM journal_lines WHERE journal_lines.journal_id = entry.id);

    INSERT INTO ledger_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, journal_id
    ) VALUES (p_company, 'post_journal', p_key, fingerprint, entry.id);

    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'journal_posted', 'success', p_actor, p_company, entry.id, 'journal posted'
    );

    journal_id := entry.id;
    posted_number := new_number;
    journal_state := 'posted';
    RETURN NEXT;
END;
$$;
CREATE OR REPLACE FUNCTION reverse_journal(
    p_company uuid,
    p_journal uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_reason text
) RETURNS TABLE (journal_id uuid, posted_number bigint, journal_state text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_id uuid;
    existing_fp text;
    fingerprint text;
    original journals%ROWTYPE;
    period_id uuid;
    new_id uuid;
    new_number bigint;
    v_ref text;
BEGIN
    IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,80}$' THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) = 0 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_journal::text || '|' || p_date::text || '|' || btrim(p_reason);

    SELECT * INTO original
    FROM journals
    WHERE id = p_journal AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;

    SELECT keys.journal_id, keys.request_fingerprint
    INTO existing_id, existing_fp
    FROM ledger_idempotency_keys keys
    WHERE keys.company_id = p_company
      AND keys.action = 'reverse_journal'
      AND keys.idempotency_key = p_key;
    IF FOUND THEN
        IF existing_fp IS DISTINCT FROM fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        journal_id := existing_id;
        SELECT journals.posted_number, journals.state
        INTO posted_number, journal_state
        FROM journals
        WHERE id = existing_id;
        RETURN NEXT;
        RETURN;
    END IF;

    IF original.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'journal_not_posted' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM journals
        WHERE reversal_of_journal_id = original.id
          AND state = 'posted'
    ) THEN
        RAISE EXCEPTION 'already_reversed' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;

    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company
      AND state = 'open'
      AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;

    INSERT INTO journal_number_counters AS counters (company_id, last_number)
    VALUES (p_company, 1)
    ON CONFLICT (company_id) DO UPDATE
    SET last_number = counters.last_number + 1
    RETURNING last_number INTO new_number;

    v_ref := NULL;
    BEGIN
        PERFORM reference_context(original.vertical_id, p_date, original.group_numbering, NULL);
        v_ref := allocate_document_number(p_company, 'journal');
    EXCEPTION
        WHEN SQLSTATE '23514' THEN
            IF SQLERRM NOT IN ('numbering_context_required', 'vertical_unmapped', 'series_required', 'document_date_required') THEN
                RAISE;
            END IF;
    END;

    INSERT INTO journals (
        company_id,
        accounting_date,
        description,
        reference,
        state,
        created_by,
        posted_number,
        business_reference,
        posted_by,
        posted_at,
        reversal_of_journal_id,
        reversal_reason
    ) VALUES (
        p_company,
        p_date,
        btrim(p_reason),
        'Reversal of ' || original.posted_number::text,
        'posted',
        p_actor,
        new_number,
        v_ref,
        p_actor,
        now(),
        original.id,
        btrim(p_reason)
    ) RETURNING id INTO new_id;

    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_id, line_number, account_id, description, credit, debit
    FROM journal_lines
    WHERE journal_lines.journal_id = original.id
    ORDER BY line_number;

    INSERT INTO ledger_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, journal_id
    ) VALUES (p_company, 'reverse_journal', p_key, fingerprint, new_id);

    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'journal_reversed', 'success', p_actor, p_company, new_id, 'journal reversed'
    );

    journal_id := new_id;
    posted_number := new_number;
    journal_state := 'posted';
    RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION reference_context(uuid, date, boolean, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION allocate_document_number(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION initialize_reference_series(uuid, uuid, uuid, boolean, text, bigint, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION sync_legacy_document_sequence(uuid, uuid, text, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION allocate_party_reference(uuid, uuid, uuid, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION allocate_contact_reference(uuid, uuid, uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION allocate_document_number(uuid, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION initialize_reference_series(uuid, uuid, uuid, boolean, text, bigint, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION sync_legacy_document_sequence(uuid, uuid, text, text, bigint) TO zoom_app;
GRANT EXECUTE ON FUNCTION allocate_party_reference(uuid, uuid, uuid, boolean) TO zoom_app;
GRANT EXECUTE ON FUNCTION allocate_contact_reference(uuid, uuid, uuid, boolean) TO zoom_app;
REVOKE ALL ON TABLE reference_vertical_codes, reference_document_types, reference_vertical_bindings, reference_series, reference_allocations, reference_series_audit, reference_legacy_counters, reference_legacy_journal_counters, reference_high_water, reference_cutover_gaps, reference_settings, party_references FROM PUBLIC;
GRANT SELECT ON TABLE reference_vertical_codes, reference_document_types, reference_vertical_bindings, reference_series, reference_allocations, reference_series_audit, reference_legacy_counters, reference_legacy_journal_counters, reference_high_water, reference_cutover_gaps, reference_settings, party_references TO zoom_app;
