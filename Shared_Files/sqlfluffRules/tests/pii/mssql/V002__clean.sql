-- Nothing here should be reported. Expected: 0 violations.
-- Each statement is a case a naive text-matching rule gets wrong.

-- Writes a non-PII column, reads a PII column in the predicate only.
UPDATE dbo.Customer SET Company = 'Acme Inc' WHERE Email = 'test@example.com';

-- Inserts only non-PII columns on a table that holds PII.
INSERT INTO dbo.Customer (Company) VALUES ('Acme Inc');

-- A PII table read in a subquery. The write target is not PII.
UPDATE dbo.Invoice SET Total = 1 WHERE InvoiceId IN (SELECT EmployeeId FROM dbo.Employee);

-- A PII table joined for reading only. The write target is not PII.
UPDATE i SET i.Total = 1 FROM dbo.Invoice i JOIN dbo.Employee e ON i.SupportRepId = e.EmployeeId;

-- T-SQL two-FROM delete where the PII table is only joined, not deleted from.
DELETE FROM dbo.Invoice FROM dbo.Invoice i JOIN dbo.TrackReview tr ON i.InvoiceId = tr.TrackId;

-- MERGE where the PII table is the USING source, not the target.
MERGE dbo.Invoice AS t USING dbo.Customer AS s ON t.CustomerId = s.CustomerId
  WHEN MATCHED THEN UPDATE SET t.Total = 1;

-- Reading PII without writing or copying it.
SELECT Email FROM dbo.Customer;

-- Non-PII table throughout.
UPDATE dbo.Invoice SET Total = 1 WHERE InvoiceId = 1;
ALTER TABLE dbo.Invoice ADD Notes varchar(100);
EXEC sp_rename 'dbo.Invoice.Notes', 'Comments', 'COLUMN';

-- ALTER on a non-PII table that only references a PII table in a foreign key.
ALTER TABLE dbo.Invoice ADD CONSTRAINT FK_Invoice_Cust FOREIGN KEY (CustomerId)
  REFERENCES dbo.Customer (CustomerId);

-- The words "then delete" appear in a string, but no row is deleted and the
-- column written is not PII.
MERGE dbo.Customer AS t USING dbo.CustomerImport AS s ON t.CustomerId = s.CustomerId
  WHEN MATCHED THEN UPDATE SET t.Company = 'then delete';

-- Copy between two tagged tables. The data stays inside the classification.
INSERT INTO dbo.Customer (Company) SELECT ReviewerName FROM dbo.TrackReview;
