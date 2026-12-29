-- auto_vacuum is FULL. There are at least two pointer map (ptrmap) pages, which record the parent of each page.
-- The pages freed by the deletes are removed from the file at the commit.
PRAGMA page_size = 512;
PRAGMA encoding = 'UTF-8';
PRAGMA auto_vacuum = FULL;
CREATE TABLE t(id INTEGER PRIMARY KEY, body);
CREATE TABLE later(x);
CREATE INDEX t_body ON t(body);
WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 200)
  INSERT INTO t SELECT i, printf('%0200d', i) FROM n;
INSERT INTO t VALUES (1000, zeroblob(2000));
INSERT INTO later VALUES ('after');
DELETE FROM t WHERE id BETWEEN 50 AND 80;
