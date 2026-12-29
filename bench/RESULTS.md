# Read benchmark

Written by `zig build bench -- read`. Run it again instead of editing this file.

These numbers are a starting point, not a contest. azito has no SQL yet: it walks the table through its own cursor, while SQLite also runs a prepared statement. The two do not do the same amount of work, so the table does not say which one is faster at the same job.

## Results

### Read the whole table

100 passes over 1,000,000 rows in rowid order. p50 and p99 are the time of one whole pass. Each pass takes the shared lock and gives it back.

| | Rows per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 11,673,703 | 82.21 ms | 130.87 ms | 4.5 MiB | 2.1 MiB |
| SQLite | 5,941,940 | 164.42 ms | 229.93 ms | 5.1 MiB | 2.7 MiB |

### Look up one row by a random rowid

100,000 lookups, with the same rowids in the same order for both. p50 and p99 are the time of one lookup. One shared lock is held over all of them: one cursor in azito, one transaction in SQLite. Each time includes reading the clock once.

| | Lookups per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 940,071 | 1.04 µs | 1.54 µs | 6.0 MiB | 2.1 MiB |
| SQLite | 873,480 | 1.13 µs | 1.58 µs | 6.6 MiB | 2.7 MiB |

### Open the file and read the first row

10,000 opens, each with a new connection. p50 and p99 are the time from opening to having used the first row. For SQLite this includes preparing the statement. Closing is not measured.

| | Opens per second | p50 | p99 | Peak memory | Peak memory above start |
|---|---:|---:|---:|---:|---:|
| azito | 62,336 | 15.04 µs | 22.88 µs | 2.6 MiB | 160 KiB |
| SQLite | 41,451 | 23.71 µs | 31.13 µs | 3.8 MiB | 1.4 MiB |

## Conditions

| | |
|---|---|
| Machine | aarch64, 2 CPUs (implementer 0x61, part 0x000), 4.6 GiB of memory |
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
