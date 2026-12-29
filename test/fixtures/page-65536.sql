-- The largest page size, 65536. The header stores it as 1.
-- In the empty table, the start of the content, 65536, is stored as 0.
PRAGMA page_size = 65536;
PRAGMA encoding = 'UTF-8';
PRAGMA auto_vacuum = NONE;
CREATE TABLE empty(x);
CREATE TABLE t(a, b);
INSERT INTO t VALUES (1, 'one'), (2, zeroblob(1000)), (3, zeroblob(66000));
