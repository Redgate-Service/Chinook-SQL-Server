-- PostgreSQL proof pair. Every statement here should be reported. Run with
-- -check.rulesDialect=postgres. Unqualified names match the manifest's dbo.Customer /
-- dbo.Employee / dbo.TrackReview entries through lookup()'s bare-name fallback.
UPDATE Customer SET Email = 'x@y.com' WHERE CustomerId = 1;
DELETE FROM Customer WHERE CustomerId = 1;
DELETE FROM Employee WHERE EmployeeId = 2;
TRUNCATE TABLE Customer;
DROP TABLE TrackReview;
ALTER TABLE Customer ALTER COLUMN Email TYPE varchar(60);
ALTER TABLE Customer RENAME COLUMN Email TO EmailAddress;
INSERT INTO CustomerExport (Email) SELECT Email FROM Customer;
MERGE INTO Customer t USING CustomerImport s ON (t.CustomerId = s.CustomerId)
  WHEN MATCHED THEN UPDATE SET Email = s.Email;
CREATE TABLE CustomerArchive AS SELECT * FROM Customer;
