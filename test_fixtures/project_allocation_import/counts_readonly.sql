-- Read-only snapshot queries for project-allocation import.
-- Refuse every statement unless the session database is zoom_accounting_test.
-- This file does not insert, update, or delete.

\set ON_ERROR_STOP on

SELECT CASE
    WHEN current_database() = 'zoom_accounting_test' THEN 'zoom_accounting_test'
    ELSE (1 / 0)::text
END AS proved_database;

-- Company: Zoom Project Summary Test
-- company_id 263d069f-ae65-4186-83b4-c64db9be9239
-- MIT-001 job_id db8b441a-09b8-4e39-ae0d-2e047a9bcdcc

SELECT 'company' AS scope,
       (SELECT count(*) FROM sales_invoices WHERE company_id = '263d069f-ae65-4186-83b4-c64db9be9239') AS invoices,
       (SELECT count(*) FROM supplier_bills WHERE company_id = '263d069f-ae65-4186-83b4-c64db9be9239') AS bills,
       (SELECT count(*) FROM direct_expenses WHERE company_id = '263d069f-ae65-4186-83b4-c64db9be9239') AS expenses,
       (SELECT count(*) FROM organizations WHERE company_id = '263d069f-ae65-4186-83b4-c64db9be9239') AS parties,
       (SELECT count(*) FROM journals WHERE company_id = '263d069f-ae65-4186-83b4-c64db9be9239') AS journals,
       (SELECT count(*) FROM job_allocations WHERE company_id = '263d069f-ae65-4186-83b4-c64db9be9239' AND released_at IS NULL) AS active_allocations;

SELECT j.code,
       count(*) FILTER (WHERE a.released_at IS NULL) AS active_allocations
FROM jobs j
LEFT JOIN job_allocations a ON a.job_id = j.id
WHERE j.company_id = '263d069f-ae65-4186-83b4-c64db9be9239'
GROUP BY j.code
ORDER BY j.code;
