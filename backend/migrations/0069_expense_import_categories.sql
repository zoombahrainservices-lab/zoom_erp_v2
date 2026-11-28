-- Saved expense-category choices for import.
-- A label such as Battelco can point at Batelco, or be explicitly blank.
-- The alias is the company's expense import profile. A later upload uses it.
-- An alias does not post a journal and does not create a category by itself.

CREATE TABLE expense_import_category_aliases (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    label_key text NOT NULL,
    source_label text NOT NULL,
    category_id uuid,
    explicit_blank boolean NOT NULL DEFAULT false,
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, label_key),
    CONSTRAINT expense_import_category_aliases_label_check CHECK (
        char_length(label_key) BETWEEN 1 AND 80
        AND char_length(source_label) BETWEEN 1 AND 80
        AND label_key = lower(source_label)
    ),
    CONSTRAINT expense_import_category_aliases_choice_check CHECK (
        (explicit_blank AND category_id IS NULL)
        OR (NOT explicit_blank AND category_id IS NOT NULL)
    ),
    CONSTRAINT expense_import_category_aliases_category_fkey
        FOREIGN KEY (company_id, category_id)
        REFERENCES expense_categories (company_id, id)
        ON DELETE CASCADE
);

REVOKE ALL ON TABLE expense_import_category_aliases FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE, DELETE ON expense_import_category_aliases TO zoom_app;
REVOKE TRUNCATE ON expense_import_category_aliases FROM zoom_app;
