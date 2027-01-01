const std = @import("std");
const manifest = @import("build.zig.zon");

/// Stand-ins for 32-bit and big-endian machines. They catch code that depends on the word size or byte order of the host.
const cross_targets = [_]struct { query: std.Target.Query, qemu: []const u8 }{
    .{ .query = .{ .cpu_arch = .arm, .os_tag = .linux }, .qemu = "qemu-arm" },
    .{ .query = .{ .cpu_arch = .s390x, .os_tag = .linux }, .qemu = "qemu-s390x" },
};

/// The programs in `examples`, and what each prints for the sample database.
const examples = [_]struct { name: []const u8, output: []const u8 }{
    .{ .name = "people", .output =
    \\bob is 30
    \\Alice has no age
    \\carol is 25
    \\BOB has no age
    \\
    },
    .{ .name = "query", .output =
    \\BOB: 31
    \\CAROL: 26
    \\Alice: unknown
    \\bob: 30
    \\carol: 25
    \\bob
    \\carol
    \\bob
    \\
    },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only the tests whose name contains this text (not for check, which runs every test)",
    ) orelse &.{};

    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);

    const azito = b.addModule("azito", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    azito.addOptions("build_options", options);

    const exe = b.addExecutable(.{
        .name = "azito",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "azito", .module = azito }},
        }),
    });
    b.installArtifact(exe);

    const test_step = b.step("test", "Run the unit tests");
    const oracle_step = b.step("test-oracle", "Compare results with the real sqlite3");
    const crash_step = b.step("test-crash", "Run the crash and fault tests");
    const lock_step = b.step("test-lock", "Run the file locking tests");
    const bench_step = b.step("bench", "Run a benchmark against libsqlite3 (zig build bench -- read, or sql)");
    const check_step = b.step("check", "Run everything except bench, and build for other CPUs");

    const lib_tests = b.addTest(.{ .name = "azito", .root_module = azito, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);

    const package_module = b.createModule(.{
        .root_source_file = b.path("test/package.zig"),
        .target = target,
        .optimize = optimize,
    });
    package_module.addAnonymousImport("build.zig.zon", .{
        .root_source_file = b.path("build.zig.zon"),
    });
    const package_tests = b.addTest(.{ .name = "package", .root_module = package_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(package_tests).step);

    // The usage examples. They import `azito` from outside, as another program would.
    const example_tests = b.addTest(.{
        .name = "example",
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/example.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "azito", .module = azito }},
        }),
    });
    const run_example_tests = b.addRunArtifact(example_tests);
    // zig cannot tell that the tests read the fixture files.
    run_example_tests.has_side_effects = true;
    test_step.dependOn(&run_example_tests.step);

    const doc_tests = b.addTest(.{
        .name = "doc-comments",
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/doc_comments.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_doc_tests = b.addRunArtifact(doc_tests);
    // zig cannot tell when `src` changes, so do not reuse an earlier result.
    run_doc_tests.has_side_effects = true;
    test_step.dependOn(&run_doc_tests.step);

    const run_version = b.addRunArtifact(exe);
    run_version.addArg("--version");
    run_version.expectStdOutEqual("azito " ++ manifest.version ++ "\n");
    test_step.dependOn(&run_version.step);

    const cli_unit_tests = b.addTest(.{
        .name = "cli",
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "azito", .module = azito }},
        }),
    });
    const run_cli_unit_tests = b.addRunArtifact(cli_unit_tests);
    // zig cannot tell that the tests read the fixture files.
    run_cli_unit_tests.has_side_effects = true;
    test_step.dependOn(&run_cli_unit_tests.step);

    // Runs the built command on the fixtures and on damaged files.
    const cli_options = b.addOptions();
    cli_options.addOptionPath("azito", exe.getEmittedBin());
    const cli_module = b.createModule(.{
        .root_source_file = b.path("test/cli_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_module.addOptions("options", cli_options);
    // The oracle step runs the tests of the parts borrowed from `test/oracle`.
    if (filtersWithin(b, "test/cli_tests.zig", "cli:", test_filters)) |filters| {
        const cli_tests = b.addTest(.{ .name = "cli-commands", .root_module = cli_module, .filters = filters });
        const run_cli_tests = b.addRunArtifact(cli_tests);
        run_cli_tests.has_side_effects = true;
        test_step.dependOn(&run_cli_tests.step);
    }

    addBench(b, target, optimize, options, test_filters, bench_step, test_step);

    // Before the oracle tests, check that each sqlite3 has the features they need, and print a table.
    const oracle_preflight = b.addExecutable(.{
        .name = "oracle-preflight",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/oracle/preflight.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_preflight = b.addRunArtifact(oracle_preflight);
    run_preflight.stdio = .inherit;
    // zig cannot tell when sqlite3 is replaced, so do not reuse an earlier result.
    run_preflight.has_side_effects = true;

    const oracle_options = b.addOptions();
    oracle_options.addOption(u32, "iters", b.option(
        u32,
        "iters",
        "How many more seeds the oracle tests compare, after the fixed ones (default 0)",
    ) orelse 0);
    const oracle_module = b.createModule(.{
        .root_source_file = b.path("test/oracle/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "azito", .module = azito }},
    });
    oracle_module.addOptions("options", oracle_options);
    const oracle_tests = b.addTest(.{ .name = "oracle", .root_module = oracle_module, .filters = test_filters });
    const run_oracle_tests = b.addRunArtifact(oracle_tests);
    run_oracle_tests.has_side_effects = true;
    run_oracle_tests.step.dependOn(&run_preflight.step);
    oracle_step.dependOn(&run_oracle_tests.step);

    // A lock is visible only from a process other than its owner, so the tools that look at locks are executables.
    const lockprobe = b.addExecutable(.{
        .name = "lockprobe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/lockprobe.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const lockhold = b.addExecutable(.{
        .name = "lockhold",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/lockhold.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const lock_options = b.addOptions();
    lock_options.addOptionPath("lockprobe", lockprobe.getEmittedBin());
    lock_options.addOptionPath("lockhold", lockhold.getEmittedBin());
    lock_options.addOptionPath("azito", exe.getEmittedBin());

    const lock_module = b.createModule(.{
        .root_source_file = b.path("test/lock_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "azito", .module = azito }},
    });
    lock_module.addOptions("options", lock_options);
    const lock_tests = b.addTest(.{ .name = "lock", .root_module = lock_module, .filters = test_filters });
    const run_lock_tests = b.addRunArtifact(lock_tests);
    run_lock_tests.has_side_effects = true;
    lock_step.dependOn(&run_lock_tests.step);

    const damage_options = b.addOptions();
    damage_options.addOption(usize, "damage_rounds", b.option(
        usize,
        "damage-rounds",
        "How many broken copies of each fixture the crash tests try (default 20)",
    ) orelse 20);
    const has_crash_traces = b.option(
        bool,
        "crash-traces",
        "Show where a crash test failed. Needs much more time and memory, so use it with -Dtest-filter (default false)",
    ) orelse false;
    const damage_module = b.createModule(.{
        .root_source_file = b.path("test/damage_tests.zig"),
        .target = target,
        .optimize = optimize,
        // With debug information, the allocator of the tests records where each allocation came from, and zig 0.17.1 never frees some of what
        // it needs for that. These tests make so many allocations that this can take more than 1 GB. Every check still runs without it.
        .strip = if (has_crash_traces) null else true,
        .imports = &.{
            .{ .name = "azito", .module = azito },
            .{ .name = "cli", .module = b.createModule(.{
                .root_source_file = b.path("src/cli.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "azito", .module = azito }},
            }) },
        },
    });
    damage_module.addOptions("options", damage_options);
    // The oracle step runs the tests of the parts borrowed from `test/oracle`.
    if (filtersWithin(b, "test/damage_tests.zig", "damage:", test_filters)) |filters| {
        const damage_tests = b.addTest(.{ .name = "damage", .root_module = damage_module, .filters = filters });
        const run_damage_tests = b.addRunArtifact(damage_tests);
        // zig cannot tell that the tests read the fixture files.
        run_damage_tests.has_side_effects = true;
        crash_step.dependOn(&run_damage_tests.step);
    }

    // `check` is the gate for a change, so it must not pass after running only some of the tests.
    if (test_filters.len != 0) {
        return check_step.dependOn(&b.addFail("check runs every test; run it without -Dtest-filter").step);
    }

    for ([_]*std.Build.Step{ test_step, oracle_step, crash_step, lock_step }) |step| {
        check_step.dependOn(step);
    }

    // Build each example with its own build file, as another program would, so that both files are checked. Then run it.
    for (examples) |example| {
        const build_example = b.addRunFile(.zig_exe);
        build_example.setName(b.fmt("build examples/{s}", .{example.name}));
        build_example.setCwd(b.path(b.fmt("examples/{s}", .{example.name})));
        build_example.addArgs(&.{ "build", "--cache-dir" });
        build_example.addDirectoryArg(.cache_root);
        build_example.addArg("--prefix");
        const prefix = build_example.addOutputDirectoryArg(example.name);
        // zig cannot tell when the example or `src` changes, so do not reuse an earlier result.
        build_example.has_side_effects = true;
        build_example.expectExitCode(0);

        const run_example = b.addRunFile(prefix.path(b, b.fmt("bin/{s}", .{example.name})));
        run_example.setName(b.fmt("run examples/{s}", .{example.name}));
        run_example.addFileArg(b.path("test/fixtures/reserved-0.db"));
        run_example.expectStdOutEqual(example.output);
        check_step.dependOn(&run_example.step);
    }

    for (cross_targets) |cross| {
        const cross_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = b.resolveTargetQuery(cross.query),
            .optimize = optimize,
        });
        cross_module.addOptions("build_options", options);

        // A static library passes without checking declarations that are not exported, so build the unit tests too.
        const cross_tests = b.addTest(.{
            .name = b.fmt("azito-{t}", .{cross.query.cpu_arch.?}),
            .root_module = cross_module,
        });
        // Unless the output is asked for, zig stops after type checking and generates no machine code.
        _ = cross_tests.getEmittedBin();
        check_step.dependOn(&cross_tests.step);

        // addRunArtifact does not use qemu without -fqemu, so call qemu directly.
        if (b.findProgram(.{ .names = &.{cross.qemu} })) |qemu| {
            const run = b.addSystemCommand(&.{qemu});
            run.setName(b.fmt("run test {s} with {s}", .{ cross_tests.name, cross.qemu }));
            run.addArtifactArg(cross_tests);
            run.enableTestRunnerMode();
            check_step.dependOn(&run.step);
        }
    }
}

/// Narrows `within`, the filter that a test program always has, by the filters given with -Dtest-filter.
/// Returns null if no test matches both, because an empty list would mean no filter at all.
///
/// zig runs a test that matches any one of its filters, so adding the given ones to `within` would run more tests, not fewer.
/// Instead, this reads the names from `root_file` and returns the full name of each match.
/// Every test that matches `within` must be in `root_file` itself, not in a file it imports.
fn filtersWithin(
    b: *std.Build,
    root_file: []const u8,
    within: []const u8,
    given: []const []const u8,
) ?[]const []const u8 {
    const arena = b.graph.arena;
    if (given.len == 0) return b.dupeStrings(&.{within});

    b.dependOnFileContents(b.path(root_file));
    const source = b.root.root_dir.handle.readFileAllocOptions(
        b.graph.io,
        b.pathJoin(&.{ b.root.sub_path, root_file }),
        arena,
        .unlimited,
        .of(u8),
        0,
    ) catch |err| std.debug.panic("cannot read {s}: {t}", .{ root_file, err });

    var matches: std.ArrayList([]const u8) = .empty;
    var tokens: std.zig.Tokenizer = .init(source);
    var after_test = false;
    while (true) {
        const token = tokens.next();
        if (token.tag == .eof) break;
        defer after_test = token.tag == .keyword_test;
        if (!after_test or token.tag != .string_literal) continue;

        const name = std.zig.string_literal.parseAlloc(arena, source[token.loc.start..token.loc.end]) catch |err|
            std.debug.panic("cannot read a test name in {s}: {t}", .{ root_file, err });
        // zig compares its filters with the name in this form, which starts with the name of the file.
        const full_name = b.fmt("{s}.test.{s}", .{ std.fs.path.stem(root_file), name });
        if (std.mem.find(u8, full_name, within) == null) continue;
        for (given) |filter| {
            if (std.mem.find(u8, full_name, filter) == null) continue;
            matches.append(arena, full_name) catch @panic("OOM");
            break;
        }
    }
    return if (matches.items.len == 0) null else matches.items;
}

/// Adds the benchmark step, and adds to `test_step` the checks that need no measuring.
fn addBench(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    options: *std.Build.Step.Options,
    test_filters: []const []const u8,
    bench_step: *std.Build.Step,
    test_step: *std.Build.Step,
) void {
    const given = b.option([]const u8, "libsqlite3", "The libsqlite3 shared library that bench links (default: look in the system folders)");

    // `.paths` in `build.zig.zon` does not list `bench`, so the published package does not have it. `test` must pass there too.
    // The choice depends on what is in the folder, so do not reuse an earlier configuration.
    b.graph.poisonCache();
    b.root.access(b.graph.io, "bench", .{}) catch |err| switch (err) {
        error.FileNotFound => return bench_step.dependOn(&b.addFail("bench runs only in the azito repository; the package does not have its files").step),
        else => |e| std.debug.panic("cannot look for the bench folder: {t}", .{e}),
    };

    // Tests only the calculations and the text of the benchmark, without measuring. Does not link libsqlite3.
    const unit_tests = b.addTest(.{
        .name = "bench-parts",
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    // The output is not asked for, so this stops after type checking and passes without libsqlite3.
    for (bench_programs) |program| test_step.dependOn(&addBenchProgram(b, target, options, null, program).step);

    if (target.result.os.tag != .linux) {
        return bench_step.dependOn(&b.addFail("bench runs only on Linux, because it reads the memory of a process from /proc").step);
    }
    const library = if (given) |path|
        absoluteLibrary(b, path) orelse return bench_step.dependOn(&b.addFail(b.fmt("cannot find the file given with -Dlibsqlite3: {s}", .{path})).step)
    else
        findLibsqlite3(b, target.result.cpu.arch) orelse return bench_step.dependOn(&b.addFail("bench needs the libsqlite3 shared library; give its path with -Dlibsqlite3=PATH").step);

    const run = b.addRunArtifact(addBenchProgram(b, target, options, library, bench_programs[0]));
    // The program itself checks that the library loaded at run time is the one linked here.
    run.addArgs(&.{ if (given == null) "system" else "given", library });
    run.addArtifactArg(addBenchProgram(b, target, options, library, bench_programs[1]));
    run.addPassthruArgs();
    run.setCwd(b.path("."));
    run.stdio = .inherit;
    // The results differ on every run, so do not reuse an earlier one.
    run.has_side_effects = true;
    bench_step.dependOn(&run.step);
}

/// The program that the user starts, and the one that it runs to measure SQL.
const bench_programs = [_]BenchProgram{
    .{ .name = "azito-bench", .root = "bench/main.zig" },
    .{ .name = "azito-bench-sql", .root = "bench/sql_child.zig" },
};

const BenchProgram = struct { name: []const u8, root: []const u8 };

/// One of the benchmark programs. `library` is an absolute path. Only when it is given is libsqlite3 linked, which makes the program runnable.
/// The build mode changes the numbers a lot, so azito is always built for speed too, whatever `-Doptimize` says.
fn addBenchProgram(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    options: *std.Build.Step.Options,
    library: ?[]const u8,
    program: BenchProgram,
) *std.Build.Step.Compile {
    const azito = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .fast,
    });
    azito.addOptions("build_options", options);
    const module = b.createModule(.{
        .root_source_file = b.path(program.root),
        .target = target,
        .optimize = .fast,
        .link_libc = true, // Needed by libsqlite3.
        .imports = &.{.{ .name = "azito", .module = azito }},
    });
    if (library) |path| {
        module.addObjectFile(b.graph.cwdRelativePath(path));
        // Without this, a system library of the same name would be loaded at run time instead of the given one.
        module.addRPath(b.graph.cwdRelativePath(std.fs.path.dirname(path).?));
    }
    return b.addExecutable(.{ .name = program.name, .root_module = module });
}

/// Makes `path` absolute. Returns null if there is no such file.
/// Does not resolve a link in the last part, so that a neighboring name that differs only in its version number still works.
fn absoluteLibrary(b: *std.Build, path: []const u8) ?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    cwd.access(b.graph.io, path, .{}) catch return null;
    const folder = cwd.realPathFileAlloc(b.graph.io, std.fs.path.dirname(path) orelse ".", b.graph.arena) catch return null;
    return b.pathJoin(&.{ folder, std.fs.path.basename(path) });
}

/// `libsqlite3.so` without a number exists only where the development package is installed. Look for the numbered file that is used at run time.
fn findLibsqlite3(b: *std.Build, arch: std.Target.Cpu.Arch) ?[]const u8 {
    for ([_][]const u8{ b.fmt("/usr/lib/{t}-linux-gnu", .{arch}), "/usr/lib64", "/usr/lib" }) |folder| {
        const path = b.pathJoin(&.{ folder, "libsqlite3.so.0" });
        if (std.Io.Dir.cwd().access(b.graph.io, path, .{})) |_| return path else |_| {}
    }
    return null;
}
