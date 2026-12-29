-- Marked as WAL, and the -wal has a length of 0. Everything in it has been moved to the database.
PRAGMA page_size = 1024;
PRAGMA synchronous = FULL;
PRAGMA journal_mode = WAL;
CREATE TABLE t(id INTEGER PRIMARY KEY, word TEXT);
CREATE INDEX t_word ON t(word);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 20)
  INSERT INTO t SELECT i, printf('before-%04d(abcdefghijklmnopqrstuvwxyz)', i * 37 % 1000) FROM n;
PRAGMA wal_checkpoint(TRUNCATE);
.system kill -9 $PPID
