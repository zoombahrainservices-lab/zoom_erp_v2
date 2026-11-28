-- A repeating expense, such as rent or a yearly insurance premium, can be
-- a reminder. Marking it done does not create or post the expense.

ALTER TABLE company_obligations
    DROP CONSTRAINT company_obligations_kind_check;

ALTER TABLE company_obligations
    ADD CONSTRAINT company_obligations_kind_check CHECK (
        kind IN (
            'ewa', 'cpr', 'passport', 'rp', 'visa', 'insurance',
            'lmra', 'gosi', 'echannel', 'staff_contract', 'expense', 'other'
        )
    );
