# Read benchmark

Written by `zig build bench -- read`. Run it again instead of editing this part.

These numbers are a starting point, not a contest. azito does not use its SQL here: it walks the table through its own cursor, while SQLite also runs a prepared statement. The two do not do the same amount of work, so the table does not say which one is faster at the same job.

## Results

### Read the whole table

100 passes over 1,000,000 rows in rowid order. p50 and p99 are the time of one whole pass. Each pass takes the shared lock and gives it back.

| | Rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 11,251,990 | 88.00 ms | 96.26 ms | 4.5 MiB | 2.2 MiB |
| SQLite | 6,046,125 | 165.95 ms | 172.88 ms | 5.2 MiB | 2.9 MiB |

### Look up one row by a random rowid

100,000 lookups, with the same rowids in the same order for both. p50 and p99 are the time of one lookup. One shared lock is held over all of them: one cursor in azito, one transaction in SQLite. Each time includes reading the clock once.

| | Lookups per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 836,623 | 1.17 µs | 1.67 µs | 6.1 MiB | 2.2 MiB |
| SQLite | 819,398 | 1.21 µs | 1.71 µs | 6.7 MiB | 2.9 MiB |

### Open the file and read the first row

10,000 opens, each with a new connection. p50 and p99 are the time from opening to having used the first row. For SQLite this includes preparing the statement. Closing is not measured.

| | Opens per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 59,445 | 15.96 µs | 23.04 µs | 2.7 MiB | 224 KiB |
| SQLite | 38,788 | 25.21 µs | 32.17 µs | 3.8 MiB | 1.4 MiB |

## Conditions

| | |
|---|---|
| Machine | aarch64, 2 CPUs (implementer 0x61, part 0x000), 2.5 GiB of memory |
| System | Linux 7.0.14, memory pages of 16 KiB |
| Filesystem | overlay |
| File size | 61.8 MiB (64,790,528 bytes), 1,000,000 rows |
| Page size | 4096 bytes |
| Page cache | azito: 500 pages (2000 KiB). SQLite: `cache_size` = -2000 (2000 KiB, which also covers what it keeps next to each page) |
| azito | 0.0.0, built with `fast`, `std.heap.smp_allocator` |
| SQLite | 3.46.1, the shared library found in the system folders |
| SQLite settings | `journal_mode` = delete, `locking_mode` = normal (file locks on), `mmap_size` = 0, opened read-only without the mutex for threads |

## How it is measured

* Both read the same file, made by SQLite before the first measurement. The table is `t(id INTEGER PRIMARY KEY, n INTEGER, r REAL, s TEXT, b BLOB)`, with 8 to 40 bytes in `s` and 16 bytes in `b`.
* Both read every column of every row and mix the values into a checksum with the same code. The benchmark fails if the checksums or the row counts differ.
* The SQLite settings above and the page size are read back from the connection before measuring, and the benchmark fails if one of them is different. They are the defaults of SQLite, so no time goes into setting them.
* Statements are prepared once and reused, except when opening the file is what is measured.
* Each engine runs each scene in a process of its own, so their memory does not mix. Peak memory is the largest resident size of that process (`VmHWM`), including the program itself and the pages of shared libraries it touched. The start is the resident size just before the engine opens the file.
* Peak memory above start is not only what the engine allocates. It also includes the pages of library code that are touched for the first time after the file is opened.
* In the lookup scene, Peak memory includes about 1.6 MB of arrays that belong to the benchmark itself: the rowids to look up and the measured times. They are filled before the start, so they are not in Peak memory above start.
* Each engine runs each scene only once, azito first and then SQLite. The numbers do not show how much they change from run to run, or whether the order matters.
* The file is in the page cache of the system before each process starts, so the numbers do not include reading from the disk.
* The rate is the number of rows divided by the sum of the measured times.

# SQL benchmark

Written by `zig build bench -- sql`. Run it again instead of editing this part.

Both engines run the same statements on the same file, so these numbers show where azito is slower or faster at the same job. They are for choosing what to make faster next.

## Results

### Read every row

```sql
SELECT * FROM t
```

100 runs over 1,000,000 rows. p50 and p99 are the time of one whole run.

| | Table rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 8,121,645 | 122.63 ms | 131.79 ms | 4.8 MiB | 2.4 MiB |
| SQLite | 6,125,183 | 162.01 ms | 176.45 ms | 5.3 MiB | 2.9 MiB |

### Read the rows that a condition keeps

```sql
SELECT * FROM t WHERE r < 0.1
```

100 runs over 1,000,000 rows. p50 and p99 are the time of one whole run.

| | Table rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 10,258,025 | 94.37 ms | 115.66 ms | 4.8 MiB | 2.4 MiB |
| SQLite | 20,984,362 | 47.53 ms | 53.20 ms | 5.3 MiB | 2.9 MiB |

### Make one row from all rows

```sql
SELECT count(*), sum(n), min(r), max(r) FROM t
```

100 runs over 1,000,000 rows. p50 and p99 are the time of one whole run.

| | Table rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 8,664,352 | 106.35 ms | 265.34 ms | 4.8 MiB | 2.4 MiB |
| SQLite | 12,125,881 | 80.60 ms | 97.72 ms | 5.3 MiB | 2.9 MiB |

### Make one row from each group

```sql
SELECT n % 100, count(*), sum(n) FROM t GROUP BY n % 100 ORDER BY n % 100
```

100 runs over 1,000,000 rows. p50 and p99 are the time of one whole run.

| | Table rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 7,043,437 | 140.34 ms | 161.00 ms | 5.0 MiB | 2.6 MiB |
| SQLite | 4,206,977 | 233.93 ms | 273.75 ms | 7.3 MiB | 4.9 MiB |

### Look up one row by its rowid

```sql
SELECT * FROM t WHERE id = ?1
```

100,000 runs, with the same rowids in the same order for both. p50 and p99 are the time of one run, which includes setting the value of `?1` and reading the clock once.

| | Lookups per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 148,702 | 6.38 µs | 10.04 µs | 6.3 MiB | 2.5 MiB |
| SQLite | 288,976 | 3.38 µs | 4.58 µs | 6.8 MiB | 2.9 MiB |

### Look up one row with an index

```sql
SELECT * FROM u WHERE a = ?1
```

100,000 runs over 100,000 rows, with the same values in the same order for both. p50 and p99 are the time of one run, which includes setting the value of `?1` and reading the clock once.

| | Lookups per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 124,257 | 7.63 µs | 11.75 µs | 6.4 MiB | 2.5 MiB |
| SQLite | 274,802 | 3.50 µs | 5.42 µs | 6.8 MiB | 2.9 MiB |

### Read half of the rows with an index

```sql
SELECT count(*), sum(b) FROM u WHERE a <= 50000
```

100 runs that find 50,000 of 100,000 rows. p50 and p99 are the time of one whole run.

| | Found rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 3,603,932 | 13.57 ms | 16.63 ms | 5.1 MiB | 2.7 MiB |
| SQLite | 1,963,227 | 24.93 ms | 48.60 ms | 5.3 MiB | 2.9 MiB |

### Join on a column with an index

```sql
SELECT count(*), sum(x.id * y.c) FROM u x JOIN u y ON y.a = x.b
```

100 runs that join each of 100,000 rows with one row. p50 and p99 are the time of one whole run.

| | Joined rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 391,599 | 253.05 ms | 288.79 ms | 7.0 MiB | 4.6 MiB |
| SQLite | 1,067,479 | 93.45 ms | 108.64 ms | 5.3 MiB | 2.9 MiB |

### Join on a column without an index

```sql
SELECT count(*), sum(x.id * y.id) FROM u x JOIN u y ON y.c = x.b
```

100 runs that join each of 100,000 rows with one row. p50 and p99 are the time of one whole run.

| | Joined rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 1,762,807 | 56.76 ms | 63.43 ms | 19.8 MiB | 17.4 MiB |
| SQLite | 1,459,947 | 67.80 ms | 80.33 ms | 6.8 MiB | 4.4 MiB |

## Conditions

| | |
|---|---|
| Machine | aarch64, 2 CPUs (implementer 0x61, part 0x000), 2.8 GiB of memory |
| System | Linux 7.0.14, memory pages of 16 KiB |
| Filesystem | overlay |
| File size | 67.1 MiB (70,377,472 bytes), 1,000,000 rows in `t` and 100,000 rows in `u` |
| Page size | 4096 bytes |
| Page cache | azito: 500 pages (2000 KiB). SQLite: `cache_size` = -2000 (2000 KiB, which also covers what it keeps next to each page) |
| azito | 0.0.0, built with `fast`, `std.heap.smp_allocator` |
| SQLite | 3.46.1, the shared library found in the system folders |
| SQLite settings | `journal_mode` = delete, `locking_mode` = normal (file locks on), `mmap_size` = 0, opened read-only without the mutex for threads |

## How it is measured

* Both read the same file, made by SQLite before the first measurement. The first table is `t(id INTEGER PRIMARY KEY, n INTEGER, r REAL, s TEXT, b BLOB)`, with 8 to 40 bytes in `s` and 16 bytes in `b`.
* The second table is `u(id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, c INTEGER, s TEXT)`, with 8 to 40 bytes in `s`. `a`, `b`, and `c` each have every number from 1 to the number of rows once, in a random order of their own. The only index is on `u(a)`.
* Both read every value of every row of the answer and mix them into a checksum with the same code. Before anything is measured, both answer every statement once, and the benchmark fails if the checksums or the row counts differ. It also fails if the checksums differ after measuring.
* The SQLite settings above and the page size are read back from the connection before measuring, and the benchmark fails if one of them is different. They are the defaults of SQLite.
* Each statement is a scene of its own. It is prepared once, before measuring, and run again for every repeat. Each run takes the shared lock and gives it back, in both. There is no transaction around the lookups.
* For the `GROUP BY`, SQLite sorts the rows, and puts what does not fit in its cache in a temporary file, which Peak memory does not show. azito keeps only the groups, in memory.
* In the join without an index, both read each table once. SQLite makes an index for the time of the statement. azito keeps the values that it needs of one table in memory and finds them by a hash.
* Each engine runs each scene in a process of its own, so their memory does not mix. Peak memory is the largest resident size of that process (`VmHWM`), including the program itself and the pages of shared libraries it touched. The start is the resident size just before the engine opens the file.
* Peak memory above start is not only what the engine allocates. It also includes the pages of library code that are touched for the first time after the file is opened.
* In the two lookup scenes, Peak memory includes about 1.6 MB of arrays that belong to the benchmark itself: the values to look up and the measured times. They are filled before the start, so they are not in Peak memory above start.
* Each engine runs each scene only once, azito first and then SQLite. The numbers do not show how much they change from run to run, or whether the order matters.
* The file is in the page cache of the system before each process starts, so the numbers do not include reading from the disk.
* The rate is the number of rows divided by the sum of the measured times.
