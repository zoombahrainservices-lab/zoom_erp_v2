-- A file kept without extraction, or a document that is not a spreadsheet,
-- PDF, image, or Word file, is still an import file. It is not a business record.

ALTER TABLE import_files DROP CONSTRAINT import_files_format_check;
ALTER TABLE import_files ADD CONSTRAINT import_files_format_check CHECK (
    format IN ('csv', 'xlsx', 'pdf', 'jpeg', 'png', 'docx', 'file')
);
