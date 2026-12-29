-- 12 bytes are reserved. The usable size is 4084, which changes both how the trees branch and which values do not fit on a page.
.filectrl reserve_bytes 12
PRAGMA page_size = 4096;
PRAGMA encoding = 'UTF-8';
PRAGMA auto_vacuum = NONE;
CREATE TABLE t(id INTEGER PRIMARY KEY, body TEXT);
CREATE TABLE large(x);
CREATE INDEX t_body ON t(body);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 300)
  INSERT INTO t SELECT i, printf('row %03d of the table with reserved bytes', i * 7 % 300) FROM n;
-- The longest payload that fits on one page is 4084 - 35 = 4049 bytes.
INSERT INTO large VALUES (zeroblob(4045)), (zeroblob(4046)), (zeroblob(4047)), (zeroblob(12000));
