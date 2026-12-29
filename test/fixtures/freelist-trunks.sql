-- There are at least two trunk pages in the freelist. With 512-byte pages, one trunk page lists at most 120 free pages.
PRAGMA page_size = 512;
PRAGMA encoding = 'UTF-8';
PRAGMA auto_vacuum = NONE;
PRAGMA secure_delete = OFF;
CREATE TABLE kept(x);
CREATE TABLE dropped(x);
INSERT INTO kept VALUES ('before');
INSERT INTO dropped VALUES (zeroblob(150000));
DROP TABLE dropped;
INSERT INTO kept VALUES ('after');
