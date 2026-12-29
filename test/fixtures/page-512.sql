-- The smallest page size, 512. The trees of the table and the index are three pages deep.
PRAGMA page_size = 512;
PRAGMA encoding = 'UTF-8';
PRAGMA auto_vacuum = NONE;
CREATE TABLE t(id INTEGER PRIMARY KEY, word TEXT, n INT);
CREATE TABLE large(x);
CREATE INDEX t_word ON t(word);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 1000)
  INSERT INTO t SELECT i * 1000, printf('word-%04d-abcdefghijklmnop', i * 37 % 1000), -i FROM n;
INSERT INTO large VALUES (zeroblob(400)), (zeroblob(500)), (zeroblob(3000));
