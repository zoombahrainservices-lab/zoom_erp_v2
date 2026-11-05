-- Removing a business vertical removes its reference binding. The binding
-- does not keep a deleted vertical, and it does not change issued numbers.

ALTER TABLE reference_vertical_bindings
    DROP CONSTRAINT reference_vertical_bindings_company_id_vertical_id_fkey;

ALTER TABLE reference_vertical_bindings
    ADD CONSTRAINT reference_vertical_bindings_company_id_vertical_id_fkey
    FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id)
    ON DELETE CASCADE;
