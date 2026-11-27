-- MySQL proof pair. Every statement here should be reported. Run with -check.rulesDialect=mysql.
-- Unqualified names match the manifest's dbo.Customer / dbo.Employee / dbo.TrackReview entries
-- through lookup()'s bare-name fallback.
UPDATE Customer SET Email = 'x@y.com' WHERE CustomerId = 1;
DELETE FROM Customer WHERE CustomerId = 1;
DELETE FROM Employee WHERE EmployeeId = 2;
TRUNCATE TABLE Customer;
DROP TABLE TrackReview;
ALTER TABLE Customer MODIFY Email varchar(60);
ALTER TABLE Customer RENAME COLUMN Email TO EmailAddress;
ALTER TABLE Customer CHANGE Email EmailAddress varchar(60);
RENAME TABLE Customer TO Client;
INSERT INTO CustomerExport (Email) SELECT Email FROM Customer;
INSERT INTO Customer (CustomerId, Email) VALUES (1, 'x@y.com') ON DUPLICATE KEY UPDATE Email = 'y@z.com';
CREATE TABLE CustomerArchive AS SELECT * FROM Customer;
-- REPLACE deletes any conflicting row outright, so it affects every column.
REPLACE INTO Customer (Email, Phone) VALUES ('a@b.com', '555-0100');
-- Multi-table UPDATE. The tagged table is the one written, not the one joined.
UPDATE Customer c JOIN CustomerImport s ON c.CustomerId = s.CustomerId SET c.Email = s.Email;
