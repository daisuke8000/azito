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
| azito | 8,847,090 | 112.67 ms | 118.12 ms | 4.6 MiB | 2.3 MiB |
| SQLite | 6,052,406 | 165.14 ms | 171.85 ms | 5.2 MiB | 2.9 MiB |

### Read the rows that a condition keeps

```sql
SELECT * FROM t WHERE r < 0.1
```

100 runs over 1,000,000 rows. p50 and p99 are the time of one whole run.

| | Table rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 13,171,164 | 75.89 ms | 80.74 ms | 4.7 MiB | 2.3 MiB |
| SQLite | 21,292,345 | 47.03 ms | 49.45 ms | 5.3 MiB | 3.0 MiB |

### Make one row from all rows

```sql
SELECT count(*), sum(n), min(r), max(r) FROM t
```

100 runs over 1,000,000 rows. p50 and p99 are the time of one whole run.

| | Table rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 10,930,873 | 91.16 ms | 97.40 ms | 4.6 MiB | 2.3 MiB |
| SQLite | 12,922,348 | 76.77 ms | 81.52 ms | 5.3 MiB | 2.9 MiB |

### Make one row from each group

```sql
SELECT n % 100, count(*), sum(n) FROM t GROUP BY n % 100 ORDER BY n % 100
```

100 runs over 1,000,000 rows. p50 and p99 are the time of one whole run.

| | Table rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 8,341,024 | 119.88 ms | 125.57 ms | 4.8 MiB | 2.5 MiB |
| SQLite | 4,127,192 | 244.34 ms | 249.23 ms | 7.2 MiB | 4.9 MiB |

### Look up one row by its rowid

```sql
SELECT * FROM t WHERE id = ?1
```

100,000 runs, with the same rowids in the same order for both. p50 and p99 are the time of one run, which includes setting the value of `?1` and reading the clock once.

| | Lookups per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 185,935 | 5.25 µs | 7.79 µs | 6.2 MiB | 2.3 MiB |
| SQLite | 294,816 | 3.33 µs | 4.33 µs | 6.7 MiB | 2.9 MiB |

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
* Both read every value of every row of the answer and mix them into a checksum with the same code. Before anything is measured, both answer every statement once, and the benchmark fails if the checksums or the row counts differ. It also fails if the checksums differ after measuring.
* The SQLite settings above and the page size are read back from the connection before measuring, and the benchmark fails if one of them is different. They are the defaults of SQLite.
* Each statement is a scene of its own. It is prepared once, before measuring, and run again for every repeat. Each run takes the shared lock and gives it back, in both. There is no transaction around the lookups.
* For the `GROUP BY`, SQLite sorts the rows, and puts what does not fit in its cache in a temporary file, which Peak memory does not show. azito keeps only the groups, in memory.
* Each engine runs each scene in a process of its own, so their memory does not mix. Peak memory is the largest resident size of that process (`VmHWM`), including the program itself and the pages of shared libraries it touched. The start is the resident size just before the engine opens the file.
* Peak memory above start is not only what the engine allocates. It also includes the pages of library code that are touched for the first time after the file is opened.
* In the lookup scene, Peak memory includes about 1.6 MB of arrays that belong to the benchmark itself: the rowids to look up and the measured times. They are filled before the start, so they are not in Peak memory above start.
* Each engine runs each scene only once, azito first and then SQLite. The numbers do not show how much they change from run to run, or whether the order matters.
* The file is in the page cache of the system before each process starts, so the numbers do not include reading from the disk.
* The rate is the number of rows divided by the sum of the measured times.
