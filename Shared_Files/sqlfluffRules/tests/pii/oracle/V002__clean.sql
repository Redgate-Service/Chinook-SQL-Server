-- Oracle proof pair. Nothing here should be reported. Run with -check.rulesDialect=oracle.
--
-- The DELETE cases are the ones that matter: Oracle nests a DELETE's target inside its FROM clause,
-- so target_table() falls back to walking that clause. These prove the fallback still refuses to
-- treat a tagged table read in a subquery or predicate as the thing being deleted from.

-- Writes a non-PII column; reads a PII column in the predicate only.
UPDATE Customer SET Company = 'Acme Inc' WHERE Email = 'test@example.com';

-- Inserts only non-PII columns on a table that holds PII.
INSERT INTO Customer (Company) VALUES ('Acme Inc');

-- The delete target is untagged; the PII table is only read in a subquery.
DELETE FROM Invoice WHERE CustomerId IN (SELECT EmployeeId FROM Employee);

-- Same, via EXISTS and an alias.
DELETE FROM Invoice i WHERE EXISTS (SELECT 1 FROM Customer c WHERE c.CustomerId = i.CustomerId);

-- Write target untagged; PII table read in a subquery.
UPDATE Invoice SET Total = 1 WHERE CustomerId IN (SELECT CustomerId FROM Customer);

-- Copy between two tagged tables stays inside the classification.
INSERT INTO Customer (Company) SELECT ReviewerName FROM TrackReview;

-- Non-PII table throughout.
UPDATE Invoice SET Total = 1 WHERE InvoiceId = 1;
DELETE FROM Invoice WHERE InvoiceId = 1;
TRUNCATE TABLE Invoice;
ALTER TABLE Invoice ADD (Notes varchar2(100));

-- A plain CREATE TABLE reads nothing, and a copy out of an untagged table is not a PII copy.
CREATE TABLE PlainThing (id number NOT NULL, notes varchar2(50));
CREATE TABLE InvoiceArchive AS SELECT * FROM Invoice;
