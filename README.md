# azito

Rewriting SQLite 3 from scratch in Zig. Reads database files today.

> [!WARNING]
> Alpha. Do not use it in production.

Needs Zig 0.17.1, on Linux or macOS.

```console
$ zig build
$ ./zig-out/bin/azito tables test/fixtures/reserved-0.db
values
people
empty
$ ./zig-out/bin/azito dump test/fixtures/reserved-0.db people
bob	30
Alice	\N
carol	25
BOB	\N
$ ./zig-out/bin/azito query test/fixtures/reserved-0.db "SELECT upper(name), age + 1 FROM people WHERE age > 18"
BOB	31
CAROL	26
```

## Roadmap

- [x] Read SQLite files
- [ ] SQL queries
- [ ] Writes
- [ ] Crash safety
- [ ] Faster than SQLite

## Use it from Zig

```console
$ zig fetch --save git+https://github.com/daisuke8000/azito
```

```zig
const db: *azito.Database = try .open(gpa, file, .{});
defer db.close();

const people = try db.table("people");
var cursor = try people.cursor();
defer cursor.deinit();

var found = try cursor.first();
while (found) : (found = try cursor.next()) {
    const row = try cursor.readRow();
    try printPerson(gpa, out, row);
}
```

See [`examples/people`](examples/people) for the whole program.

`SELECT` on one table works too, with `DISTINCT`, `WHERE`, `ORDER BY`, `LIMIT`, and expressions. Rows are sorted and compared in memory. If the `WHERE` limits the rowid, as in `rowid = 5`, only those rows are read. Joins, aggregate functions, and `GROUP BY` are not supported yet.

```zig
var rows = try db.query("SELECT upper(name), age + 1 FROM people WHERE age > 18");
defer rows.deinit();
while (try rows.next()) |row| {
    try out.print("{s}: {d}\n", .{ row[0].text.bytes, row[1].integer });
}
```

## License

[MIT](LICENSE)
