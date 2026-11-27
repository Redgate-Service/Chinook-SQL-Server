-- MySQL proof pair. Nothing here should be reported. Run with -check.rulesDialect=mysql.
--
-- The multi-table UPDATE cases are the ones that matter. MySQL puts every table of an UPDATE inside
-- a JOIN, so the write target is resolved from the aliases on the left of each SET assignment. These
-- prove a table joined only for reading is still not treated as written.

-- Writes a non-PII column; reads a PII column in the predicate only.
UPDATE Customer SET Company = 'Acme Inc' WHERE Email = 'test@example.com';

-- Inserts only non-PII columns on a table that holds PII.
INSERT INTO Customer (Company) VALUES ('Acme Inc');

-- Multi-table UPDATE. The tagged table is joined for reading, the untagged one is written.
UPDATE Invoice i JOIN Customer c ON i.CustomerId = c.CustomerId SET i.Total = 1;

-- Same shape, three tables, still only the untagged one written.
UPDATE Invoice i JOIN Customer c ON i.CustomerId = c.CustomerId JOIN Employee e ON c.SupportRepId = e.EmployeeId
  SET i.Total = 1;

-- The delete target is untagged; the PII table is only read in a subquery.
DELETE FROM Invoice WHERE CustomerId IN (SELECT EmployeeId FROM Employee);

-- Copy between two tagged tables stays inside the classification.
INSERT INTO Customer (Company) SELECT ReviewerName FROM TrackReview;

-- A plain CREATE TABLE reads nothing.
CREATE TABLE PlainThing (id int NOT NULL, notes varchar(50));

-- CREATE TABLE AS SELECT out of an untagged table.
CREATE TABLE InvoiceArchive AS SELECT * FROM Invoice;

-- Renaming an untagged table.
RENAME TABLE Invoice TO InvoiceRenamed;

-- REPLACE on an untagged table.
REPLACE INTO Invoice (InvoiceId, Total) VALUES (1, 5);

-- Non-PII table throughout.
UPDATE Invoice SET Total = 1 WHERE InvoiceId = 1;
TRUNCATE TABLE Invoice;
ALTER TABLE Invoice ADD COLUMN Notes varchar(100);
