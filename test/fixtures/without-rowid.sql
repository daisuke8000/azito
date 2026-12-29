-- WITHOUT ROWID tables. Has a primary key that is not the first column, DESC, a collation that differs from the column, a tree with interior pages, and values that do not fit on a page.
PRAGMA page_size = 1024;
PRAGMA encoding = 'UTF-8';
PRAGMA auto_vacuum = NONE;
CREATE TABLE words(n INT, word TEXT PRIMARY KEY) WITHOUT ROWID;
CREATE TABLE mixed(v, name TEXT COLLATE NOCASE, score, PRIMARY KEY(score DESC, name COLLATE BINARY)) WITHOUT ROWID;
CREATE TABLE numbers(i INTEGER PRIMARY KEY, body BLOB) WITHOUT ROWID;
CREATE TABLE empty(k PRIMARY KEY) WITHOUT ROWID;
CREATE INDEX words_n ON words(n);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 400)
  INSERT INTO words SELECT i, printf('word-%03d-abcdefghijklmnop', i * 37 % 400) FROM n;
INSERT INTO mixed VALUES (1, 'a', 1), (2, 'B', 1), (3, 'A', 1), (4, 'b', 2.5), (5, 'c', 'text'), (6, 'c', x'00');
INSERT INTO numbers VALUES (10, zeroblob(3000)), (-1, x'01'), (9, NULL);
