-- A recurring account is set up once. Monthly check and payment reminders
-- point at that account. They do not post a journal or send a payment.

CREATE TABLE recurring_accounts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    kind text NOT NULL,
    title text NOT NULL,
    organization_id uuid REFERENCES organizations (id) ON DELETE SET NULL,
    vertical_id uuid,
    account_reference text NOT NULL DEFAULT '',
    responsible_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    check_day integer,
    check_month_end boolean NOT NULL DEFAULT false,
    payment_rule text NOT NULL DEFAULT 'from_bill',
    payment_day integer,
    payment_offsets integer[] NOT NULL DEFAULT ARRAY[7, 1, 0, -1],
    reminders_enabled boolean NOT NULL DEFAULT true,
    version bigint NOT NULL DEFAULT 1,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT recurring_accounts_vertical_fkey
        FOREIGN KEY (company_id, vertical_id)
        REFERENCES business_verticals (company_id, id),
    CONSTRAINT recurring_accounts_kind_check CHECK (
        kind IN ('ewa', 'lmra', 'gosi', 'other')
    ),
    CONSTRAINT recurring_accounts_title_check CHECK (
        title = btrim(title) AND char_length(title) BETWEEN 1 AND 160
    ),
    CONSTRAINT recurring_accounts_reference_check CHECK (
        char_length(account_reference) <= 80
    ),
    CONSTRAINT recurring_accounts_check_check CHECK (
        (check_month_end AND check_day IS NULL)
        OR (NOT check_month_end AND check_day BETWEEN 1 AND 31)
    ),
    CONSTRAINT recurring_accounts_payment_check CHECK (
        payment_rule IN ('from_bill', 'month_end', 'day')
        AND (payment_rule <> 'day' OR payment_day BETWEEN 1 AND 31)
    ),
    CONSTRAINT recurring_accounts_offsets_check CHECK (
        cardinality(payment_offsets) BETWEEN 1 AND 8
    ),
    CONSTRAINT recurring_accounts_version_check CHECK (version > 0)
);

CREATE UNIQUE INDEX recurring_accounts_title_key
    ON recurring_accounts (company_id, lower(title));

CREATE TABLE recurring_account_mappings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    account_reference text NOT NULL,
    recurring_account_id uuid NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT recurring_account_mappings_account_fkey
        FOREIGN KEY (company_id, recurring_account_id)
        REFERENCES recurring_accounts (company_id, id) ON DELETE CASCADE,
    CONSTRAINT recurring_account_mappings_reference_check CHECK (
        account_reference = btrim(account_reference)
        AND char_length(account_reference) BETWEEN 1 AND 80
    )
);

CREATE UNIQUE INDEX recurring_account_mappings_key
    ON recurring_account_mappings (company_id, organization_id, lower(account_reference));

CREATE TABLE recurring_match_questions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    document_kind text NOT NULL,
    document_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    billing_period date NOT NULL,
    status text NOT NULL DEFAULT 'open',
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, document_kind, document_id),
    CONSTRAINT recurring_match_questions_kind_check CHECK (
        document_kind IN ('supplier_bill', 'direct_expense')
    ),
    CONSTRAINT recurring_match_questions_status_check CHECK (
        status IN ('open', 'confirmed')
    )
);

ALTER TABLE company_obligations
    ADD COLUMN recurring_account_id uuid,
    ADD COLUMN billing_period date,
    ADD COLUMN reminder_role text NOT NULL DEFAULT 'reminder',
    ADD COLUMN check_date date,
    ADD COLUMN payment_due date,
    ADD COLUMN payment_due_state text NOT NULL DEFAULT 'none',
    ADD COLUMN linked_expense_id uuid,
    ADD COLUMN outstanding_amount numeric,
    ADD COLUMN source_key text;

ALTER TABLE company_obligations
    ADD CONSTRAINT company_obligations_account_fkey
        FOREIGN KEY (company_id, recurring_account_id)
        REFERENCES recurring_accounts (company_id, id) ON DELETE CASCADE,
    ADD CONSTRAINT company_obligations_expense_fkey
        FOREIGN KEY (linked_expense_id) REFERENCES direct_expenses (id) ON DELETE SET NULL,
    ADD CONSTRAINT company_obligations_role_check CHECK (
        reminder_role IN ('reminder', 'check', 'payment')
    ),
    ADD CONSTRAINT company_obligations_due_state_check CHECK (
        payment_due_state IN ('none', 'known', 'needs_review')
    ),
    ADD CONSTRAINT company_obligations_outstanding_check CHECK (
        outstanding_amount IS NULL
        OR (scale(outstanding_amount) <= 3 AND outstanding_amount >= 0)
    );

CREATE UNIQUE INDEX company_obligations_source_key
    ON company_obligations (company_id, source_key)
    WHERE source_key IS NOT NULL;

REVOKE ALL ON TABLE recurring_accounts, recurring_account_mappings, recurring_match_questions
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON
    recurring_accounts, recurring_account_mappings, recurring_match_questions
TO zoom_app;

REVOKE DELETE, TRUNCATE ON
    recurring_accounts, recurring_account_mappings, recurring_match_questions
FROM zoom_app;
