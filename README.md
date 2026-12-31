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

`SELECT` on one table works too, with `DISTINCT`, `WHERE`, `ORDER BY`, `LIMIT`, and expressions. `count`, `sum`, `total`, `avg`, `min`, `max`, and `group_concat` make one row from all rows, or with `GROUP BY` one from each group, and `HAVING` chooses among the groups. Rows are sorted, compared, and grouped in memory. If the `WHERE` limits the rowid, as in `rowid = 5`, only those rows are read. Joins are not supported yet.

```zig
var rows = try db.query("SELECT upper(name), age + 1 FROM people WHERE age > 18");
defer rows.deinit();
while (try rows.next()) |row| {
    try out.print("{s}: {d}\n", .{ row[0].text.bytes, row[1].integer });
}
```

A statement that runs many times is read only once with `prepare`. The values go in the places of `?`, `?1`, or `:name`.

```zig
const statement = try db.prepare("SELECT name FROM people WHERE age >= :age");
defer statement.deinit();
for ([_]i64{ 20, 30 }) |age| {
    try statement.bindName(":age", .{ .integer = age });
    var rows = try statement.query();
    defer rows.deinit();
    while (try rows.next()) |row| try out.print("{s}\n", .{row[0].text.bytes});
}
```

## License

[MIT](LICENSE)
