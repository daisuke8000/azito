-- The journal that journal_mode = TRUNCATE leaves after a commit. Its length is 0.
PRAGMA page_size = 1024;
PRAGMA synchronous = FULL;
PRAGMA journal_mode = TRUNCATE;
CREATE TABLE t(id INTEGER PRIMARY KEY, word TEXT);
CREATE INDEX t_word ON t(word);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 20)
  INSERT INTO t SELECT i, printf('before-%04d(abcdefghijklmnopqrstuvwxyz)', i * 37 % 1000) FROM n;
UPDATE t SET word = replace(word, 'before', 'after');
