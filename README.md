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
$ ./zig-out/bin/azito query test/fixtures/reserved-0.db "SELECT name, count(*), max(age) FROM people GROUP BY name"
Alice	1	\N
bob	2	30
carol	1	25
```

## Roadmap

- [x] Read SQLite files
- [ ] SQL queries
  - [x] `SELECT` on one table, with `DISTINCT`, `WHERE`, `GROUP BY`, `HAVING`, `ORDER BY`, `LIMIT`, and expressions
  - [x] `count`, `sum`, `total`, `avg`, `min`, `max`, and `group_concat`
  - [x] Several tables with `,`, `JOIN`, `CROSS JOIN`, `LEFT JOIN`, `RIGHT JOIN`, `FULL JOIN`, and `NATURAL JOIN`, with `ON` and `USING`
  - [ ] Joins in parentheses
  - [x] `UNION ALL`, `UNION`, `INTERSECT`, and `EXCEPT`
  - [x] A `SELECT` in a `FROM`
  - [ ] Subqueries anywhere else, and `WITH`
  - [ ] Window, date, JSON, and most math functions
  - [ ] Other functions, such as `printf`, `iif`, and `random`
  - [ ] Views
  - [ ] Tables with generated columns
  - [ ] Files whose text is UTF-16
  - [x] Finding rows with an index, or the primary key of a `WITHOUT ROWID` table, for `=`, `IS`, `IN`, and ranges
  - [x] Reading only the index if it has every column that is needed
  - [x] Reading an index in its order for `ORDER BY`, `min`, and `max`, on one table
  - [x] Finding rows with an index for joins, except beside a `RIGHT JOIN` or `FULL JOIN`
  - [x] Reading a joined table only once for `=` and `IS` if no index helps, except beside a `RIGHT JOIN` or `FULL JOIN`
  - [x] Choosing the order in which joined tables are read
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

`query` runs a `SELECT` statement. Rows are sorted, compared, and grouped in memory. With an `ORDER BY` and a `LIMIT`, only the rows that are needed are read if an index has that order. If the `WHERE` limits the rowid, as in `rowid = 5`, only those rows are read.

With several tables, each row of the first one is joined with the rows of the second one, and so on. How a later table is read depends on the conditions:

- If its rowid, or a column with an index, has to be equal to a value of an earlier table, as in `ON orders.customer = customers.id`, only the rows with that value are read.
- If a column without an index has to be equal to such a value, the table is read only once. Its rows are kept in memory, as long as `Database.Options.max_held` has room for them.
- Otherwise, it is read again for every row of the tables before it. This is always so beside a `RIGHT JOIN` or `FULL JOIN`.

With `,` and `JOIN`, the order of the tables is chosen so that as few of them as possible are read from their first row to their last. If that is not the written order, all rows of the answer are held in memory before the first one is given. The written order is used if no other one is better, or if there is a `CROSS JOIN`, an outer join, or a function, `LIKE`, or `GLOB` in a condition. In these cases, write the table first of which the conditions keep the fewest rows.

```zig
var rows = try db.query("SELECT upper(name), age + 1 FROM people WHERE age > 18");
defer rows.deinit();
while (try rows.next()) |row| {
    try out.print("{s}: {d}\n", .{ row[0].text.bytes, row[1].integer });
}
```

`UNION ALL`, `UNION`, `INTERSECT`, and `EXCEPT` combine the rows of up to 500 `SELECT`s, from left to right. With only `UNION ALL` and no `ORDER BY`, each row is given as soon as it is found. Otherwise, the rows are compared and sorted in memory before the first one is given.

A `SELECT` in parentheses can stand in the `FROM` like a table, as in `SELECT max(n) FROM (SELECT count(*) AS n FROM people GROUP BY age)`. A column that nobody uses is not computed. Its rows are kept in memory only if they are needed more than once in a join.

A value can be `NULL`, or of another type than its column, so check it where that can happen.

```zig
var rows = try db.query("SELECT name, max(age) FROM people GROUP BY name");
defer rows.deinit();
while (try rows.next()) |row| switch (row[1]) {
    .integer => |age| try out.print("{s}: {d}\n", .{ row[0].text.bytes, age }),
    .null => try out.print("{s}: unknown\n", .{row[0].text.bytes}),
    else => return error.UnexpectedType,
};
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

See [`examples/query`](examples/query) for the whole program.

## License

[MIT](LICENSE)
