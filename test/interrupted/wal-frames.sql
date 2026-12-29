-- Marked as WAL, and the -wal is not empty. It has a committed write that is not in the database yet, followed by a write that was never committed.
PRAGMA page_size = 1024;
PRAGMA synchronous = FULL;
PRAGMA journal_mode = WAL;
CREATE TABLE t(id INTEGER PRIMARY KEY, word TEXT);
CREATE INDEX t_word ON t(word);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 200)
  INSERT INTO t SELECT i, printf('before-%04d(abcdefghijklmnopqrstuvwxyz)', i * 37 % 1000) FROM n;
PRAGMA wal_checkpoint(TRUNCATE);
UPDATE t SET word = replace(word, 'before', 'middle') WHERE id <= 20;
PRAGMA cache_size = 5;
PRAGMA cache_spill = 5;
BEGIN;
UPDATE t SET word = replace(word, 'before', 'after');
.system kill -9 $PPID
