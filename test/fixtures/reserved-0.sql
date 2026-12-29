-- Nothing is reserved. Has values of every type, values that do not fit on a page, and an index.
.filectrl reserve_bytes 0
PRAGMA page_size = 4096;
PRAGMA encoding = 'UTF-8';
PRAGMA auto_vacuum = NONE;
CREATE TABLE "values"(id INTEGER PRIMARY KEY, v);
CREATE TABLE people(name TEXT COLLATE NOCASE, age INT);
CREATE TABLE empty(x);
CREATE INDEX people_name ON people(name);
CREATE UNIQUE INDEX people_age ON people(age DESC) WHERE age IS NOT NULL;
INSERT INTO "values" VALUES
  (-9223372036854775808, NULL), (-1, 0), (1, 1), (2, -1), (3, 127), (4, -128), (5, 32767), (6, -32768),
  (7, 8388607), (8, -8388608), (9, 2147483647), (10, -2147483648), (11, 140737488355327), (12, -140737488355328),
  (13, 9223372036854775807), (14, -9223372036854775808), (15, 1.5), (16, -0.25), (17, 9e999), (18, -9e999),
  (19, ''), (20, x''), (21, 'aé漢😀'), (22, x'00ff'), (23, CAST(x'610062' AS TEXT)),
  (24, replace(hex(zeroblob(5000)), '00', 'ab')), (25, zeroblob(9000)),
  (9223372036854775807, 'last');
INSERT INTO people VALUES ('bob', 30), ('Alice', NULL), ('carol', 25), ('BOB', NULL);
