SELECT a.code, a.name, a.account_type, a.active
FROM accounting_accounts a
WHERE a.id = '71592e57-bfea-4826-8727-37cc22d0ef66';
SELECT l.account_id::text, l.tax_code_id::text, l.classification, l.recoverable, l.net_amount::text, l.tax_amount::text, l.line_total::text
FROM direct_expense_lines l
WHERE l.expense_id = '6df5c8b6-e562-44a3-98fa-124b930ea34d';
