-- The text encoding is UTF-16le. Has ASCII, characters inside and outside the BMP, and names of a table and columns that are not ASCII.
PRAGMA page_size = 1024;
PRAGMA encoding = 'UTF-16le';
PRAGMA auto_vacuum = NONE;
CREATE TABLE "表"("名" TEXT, "数" INTEGER);
CREATE TABLE codes(code TEXT PRIMARY KEY, v) WITHOUT ROWID;
CREATE INDEX "索引" ON "表"("名");
INSERT INTO "表" VALUES ('abc', 1), ('é', 2), ('漢字', 3), ('😀', 4), ('～', 5), ('', 6), (NULL, 7);
INSERT INTO "表" VALUES (replace(hex(zeroblob(600)), '00', '長い'), 8);
INSERT INTO codes VALUES ('～', 1), ('😀', 2), ('z', 3), ('あ', 4), ('Z', 5);
