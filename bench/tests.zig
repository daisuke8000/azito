//! Tests of the parts that do not need libsqlite3. They do not measure speed.

test {
    _ = @import("machine.zig");
    _ = @import("measurement.zig");
    _ = @import("queries.zig");
    _ = @import("report.zig");
}
