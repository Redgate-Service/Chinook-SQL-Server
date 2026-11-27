-- Every statement here should be reported. Expected: 22 violations (PI01 15, PI02 7).
-- Run: flyway check -code   (or: sqlfluff lint for a standalone check)
-- Tables are Chinook's dbo.Customer, dbo.Employee and dbo.TrackReview - see manifests/pii.json.
UPDATE dbo.Customer SET Email = 'noreply@example.com' WHERE CustomerId = 1;
UPDATE [dbo].[Customer] SET [Phone] = '555-0100' WHERE CustomerId = 2;
UPDATE c SET c.Email = 'a@b.com' FROM dbo.Customer AS c;
UPDATE c SET c.Email = 'a@b.com' FROM dbo.Customer c;
INSERT INTO dbo.Customer (Email, FirstName) VALUES ('a@b.com','Jane');
INSERT INTO dbo.Customer VALUES ('1','a');
DELETE FROM dbo.Customer WHERE CustomerId = 2;
MERGE dbo.Customer AS t USING dbo.CustomerImport AS s ON t.CustomerId = s.CustomerId
  WHEN MATCHED THEN UPDATE SET t.Email = s.Email;
MERGE dbo.Customer AS t USING dbo.CustomerImport AS s ON t.CustomerId = s.CustomerId
  WHEN NOT MATCHED THEN INSERT (Email, Phone) VALUES (s.Email, s.Phone);
MERGE dbo.Customer AS t USING dbo.CustomerImport AS s ON t.CustomerId = s.CustomerId
  WHEN MATCHED THEN DELETE;
SELECT * INTO dbo.CustomerArchive FROM dbo.Customer;
DELETE FROM dbo.Employee WHERE EmployeeId = 9;
TRUNCATE TABLE dbo.Customer;
DROP TABLE dbo.TrackReview;
ALTER TABLE dbo.Customer ALTER COLUMN Email nvarchar(60);
EXEC sp_rename 'dbo.Customer.Email', 'EmailAddress', 'COLUMN';
EXEC sp_rename 'Customer.Email', 'EmailAddress', 'COLUMN';
EXEC sp_rename 'ChinookDb.dbo.Customer', 'Client';
-- Copies PII into a table the classification does not cover.
INSERT INTO dbo.CustomerExport (Email, Phone) SELECT Email, Phone FROM dbo.Customer;
-- sp_rename called with named arguments rather than positionally.
EXEC sp_rename @newname = 'Client', @objname = 'dbo.Customer';
-- Reads a PII column to populate an untagged one on the same table. Writes nothing tagged, so this
-- is not a PII write - it is a copy out of the classification, and is reported as one.
UPDATE dbo.Customer SET Company = Phone WHERE CustomerId = 3;
-- Reads a PII column in a CASE condition only, so the tagged value never reaches the written column.
-- Reported anyway, and deliberately: proving it does not reach there needs dataflow analysis. This is
-- the rules' known over-report - it belongs here rather than in V002 because it IS reported.
UPDATE dbo.Customer SET Notes = CASE WHEN Phone IS NULL THEN 'unknown' ELSE 'known' END;
