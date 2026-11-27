-- PostgreSQL proof pair. Nothing here should be reported. Run with
-- -check.rulesDialect=postgres.

-- Writes a non-PII column; reads a PII column in the predicate only.
UPDATE Customer SET Company = 'Acme Inc' WHERE Email = 'test@example.com';

-- Inserts only non-PII columns on a table that holds PII.
INSERT INTO Customer (Company) VALUES ('Acme Inc');

-- The delete target is untagged; the PII table is only read in a subquery.
DELETE FROM Invoice WHERE CustomerId IN (SELECT EmployeeId FROM Employee);

-- Same, via EXISTS and an alias.
DELETE FROM Invoice i WHERE EXISTS (SELECT 1 FROM Customer c WHERE c.CustomerId = i.CustomerId);

-- PostgreSQL's UPDATE ... FROM. The write target is untagged, the PII table is joined for reading.
UPDATE Invoice SET Total = 1 FROM Customer c WHERE Invoice.CustomerId = c.CustomerId;

-- MERGE where the PII table is the USING source, not the target.
MERGE INTO Invoice t USING Customer s ON (t.CustomerId = s.CustomerId)
  WHEN MATCHED THEN UPDATE SET Total = 1;

-- Copy between two tagged tables stays inside the classification.
INSERT INTO Customer (Company) SELECT ReviewerName FROM TrackReview;

-- A plain CREATE TABLE reads nothing. This guards the CREATE TABLE AS SELECT support, which crawls
-- the same segment name on some dialects.
CREATE TABLE PlainThing (id int NOT NULL, notes varchar(50));

-- CREATE TABLE AS SELECT out of an untagged table.
CREATE TABLE InvoiceArchive AS SELECT * FROM Invoice;

-- Non-PII table throughout.
UPDATE Invoice SET Total = 1 WHERE InvoiceId = 1;
TRUNCATE TABLE Invoice;
ALTER TABLE Invoice ADD COLUMN Notes varchar(100);
