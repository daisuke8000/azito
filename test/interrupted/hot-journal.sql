-- A journal that needs a rollback. Unfinished pages spilled into the database before the commit.
-- cache_size alone does not cause a spill, so cache_spill is small too.
PRAGMA page_size = 1024;
PRAGMA synchronous = FULL;
PRAGMA journal_mode = DELETE;
CREATE TABLE t(id INTEGER PRIMARY KEY, word TEXT);
CREATE INDEX t_word ON t(word);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 200)
  INSERT INTO t SELECT i, printf('before-%04d(abcdefghijklmnopqrstuvwxyz)', i * 37 % 1000) FROM n;
PRAGMA cache_size = 5;
PRAGMA cache_spill = 5;
BEGIN;
UPDATE t SET word = replace(word, 'before', 'after');
INSERT INTO t SELECT id + 1000, word || '(new)' FROM t;
.system kill -9 $PPID
