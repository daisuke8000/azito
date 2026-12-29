-- A garbage journal. Its first byte is not 0, but it does not start with the magic number of a journal. The database is sound.
PRAGMA page_size = 1024;
PRAGMA synchronous = FULL;
PRAGMA journal_mode = DELETE;
CREATE TABLE t(id INTEGER PRIMARY KEY, word TEXT);
CREATE INDEX t_word ON t(word);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 20)
  INSERT INTO t SELECT i, printf('before-%04d(abcdefghijklmnopqrstuvwxyz)', i * 37 % 1000) FROM n;
WITH RECURSIVE n(i, x) AS (VALUES (1, 12345) UNION ALL SELECT i + 1, (x * 1103515245 + 12345) % 2147483648 FROM n WHERE i < 1500)
  SELECT writefile('garbage-journal.db-journal', CAST(replace(group_concat(char(33 + x / 65536 % 94), ''), '@', '#') AS BLOB)) FROM n;
