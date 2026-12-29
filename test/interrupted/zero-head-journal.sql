-- A journal whose header starts with zeros. It stopped before the sync, so the 12 bytes of the magic number and the record count are still 0, and the database has not changed.
PRAGMA page_size = 1024;
PRAGMA synchronous = FULL;
PRAGMA journal_mode = DELETE;
CREATE TABLE t(id INTEGER PRIMARY KEY, word TEXT);
CREATE INDEX t_word ON t(word);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 20)
  INSERT INTO t SELECT i, printf('before-%04d(abcdefghijklmnopqrstuvwxyz)', i * 37 % 1000) FROM n;
BEGIN;
UPDATE t SET word = replace(word, 'before', 'after');
.system kill -9 $PPID
