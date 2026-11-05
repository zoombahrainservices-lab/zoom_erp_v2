-- Company removal takes its reference history with it, matching the other
-- company-owned records. Issued numbers are not reused because the company
-- and its series workspace are gone with the records.

ALTER TABLE reference_allocations
    DROP CONSTRAINT reference_allocations_company_id_fkey;

ALTER TABLE reference_allocations
    ADD CONSTRAINT reference_allocations_company_id_fkey
    FOREIGN KEY (company_id) REFERENCES companies (id) ON DELETE CASCADE;
