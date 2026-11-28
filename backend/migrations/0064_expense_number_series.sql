-- An expense post needs an EXP series for the company that owns it.
-- Invoice and receipt series were started for these companies. Expense was not,
-- so Save stored a draft and the printed voucher stayed "DRAFT EXPENSE".

INSERT INTO reference_series (workspace_id, vertical_code, document_type, next_number)
SELECT existing.workspace_id, existing.vertical_code, 'EXP', 1
FROM (
    SELECT DISTINCT workspace_id, vertical_code
    FROM reference_series
) AS existing
WHERE NOT EXISTS (
    SELECT 1
    FROM reference_series AS series
    WHERE series.workspace_id = existing.workspace_id
      AND series.vertical_code = existing.vertical_code
      AND series.document_type = 'EXP'
);

INSERT INTO reference_series_audit (
    workspace_id, vertical_code, document_type, action, new_next, reason
)
SELECT series.workspace_id, series.vertical_code, series.document_type,
       'initialize', series.next_number,
       'Expense numbers start at 1 for this company.'
FROM reference_series AS series
WHERE series.document_type = 'EXP'
  AND series.last_allocated_number IS NULL
  AND NOT EXISTS (
      SELECT 1
      FROM reference_series_audit AS audit
      WHERE audit.workspace_id = series.workspace_id
        AND audit.vertical_code = series.vertical_code
        AND audit.document_type = series.document_type
        AND audit.action = 'initialize'
  );
