const Error =
    Io.File.Writer.Error ||
    Io.ConcurrentError ||
    benchmark.Runner.Error ||
    error{CannotBeCalculated};

pub fn main(init: std.process.Init) !void {
    var arg_iter = try init.minimal.args.iterateAllocator(init.gpa);
    defer arg_iter.deinit();

    var required: Arg = .unassigned;
    var optional: Arg = .defaultValue("not_overriden");
    var flag: Flag = .off;
    var other: Flag = .off;

    const all_flags: [2]Flag.Named = .{
        flag.alias('f'),
        other.alias('o'),
    };
    var buf: [FlagSet.bytesForCapacity(all_flags.len)]u8 = undefined;
    const set: FlagSet = .initBounded(all_flags.len, &all_flags, &buf);

    _ = arg_iter.next(); // skip first arg (that's the .exe)
    while (arg_iter.next()) |n| {
        if (try required.parseFor(&.{ "--required", "-r" }, n, &arg_iter)) continue;
        if (try optional.parseFor(&.{"--optional"}, n, &arg_iter)) continue;
        if (try flag.toggleOn(&.{"--flag"}, n)) continue;
        if (try other.toggleOn(&.{"--other"}, n)) continue;
        if (try set.toggleAny(n)) continue;

        print("ERR: Unrecognized argument '{s}'\n", .{n});
        return error.UnrecognizedArgument;
    }

    if (required.to(MyEnum)) |r| {
        print(
            \\Arguments:
            \\  Required: {t}
            \\  Optional: {s}
            \\  Flag: {any}
            \\  Other: {any}
            \\
        , .{ r, optional.value.?, flag.value, other.value });
        if (r == .benchmark) {
            try runBenchmark(init.io, init.gpa);
        }
    } else |err| {
        switch (err) {
            error.ConvertFailure => print("ERR: Cannot convert argument 'required' (value='{s}') to {s}\n", .{ required.value.?, @typeName(MyEnum) }),
            error.Unassigned => print("ERR: Argument 'required' was unassigned\n", .{}),
        }
        return err;
    }
}

fn runBenchmark(io: Io, gpa: Allocator) Error!void {
    var mother_ship: region_allocator.MotherShip(.@"8") = undefined;
    try mother_ship.init(gpa, .{ .region_size = 1024, .region_count = 10 });
    defer mother_ship.deinit(gpa);

    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try arena.allocator().allocBytesAligned(
        .@"8",
        mother_ship.opts.region_size * mother_ship.opts.region_count,
        @returnAddress(),
    );
    _ = arena.reset(.retain_capacity);

    var runner: benchmark.Runner = .init(gpa, .metered_allocator);

    var region_allocator_results: benchmark.Results = try benchmarkRegionAllocator(io, &runner, &mother_ship);
    defer region_allocator_results.deinit(&runner);

    var arena_results: benchmark.Results = try benchmarkArenaAllocator(io, &runner, &arena);
    defer arena_results.deinit(&runner);

    var buf: [1024]u8 = undefined;
    var out: Io.File.Writer = .init(.stdout(), io, &buf);
    benchmark.Results.dump(
        &out.interface,
        &.{ region_allocator_results, arena_results },
        &.{ "region_allocator", "arena" },
    ) catch |err| return switch (err) {
        error.WriteFailed => out.err.?,
        else => |e| e,
    };
}

fn benchmarkRegionAllocator(
    io: Io,
    runner: *benchmark.Runner,
    mother_ship: *region_allocator.MotherShip(.@"8"),
) benchmark.Runner.Error!benchmark.Results {
    return try runner.run(io, .{ .runs_per_batch = 10, .run_batches = 100_000 }, struct {
        fn run(r: *benchmark.Runner, m: *region_allocator.MotherShip(.@"8")) Allocator.Error!void {
            const region: *region_allocator.Region(.@"8") = m.claimRegion(.{
                .packing_strategy = .{ .first_open = 8 },
            }) orelse return error.OutOfMemory;
            defer region.freeChain();

            const allocator: Allocator = region.allocator();
            r.tracked_allocator.metered_allocator.backing = allocator;

            for (0..10) |_| {
                _ = try allocator.alloc(u8, 256);
            }
        }
    }.run, .{ runner, mother_ship });
}

fn benchmarkArenaAllocator(
    io: Io,
    runner: *benchmark.Runner,
    arena: *ArenaAllocator,
) benchmark.Runner.Error!benchmark.Results {
    return try runner.run(io, .{ .runs_per_batch = 10, .run_batches = 100_000 }, struct {
        fn run(r: *benchmark.Runner, a: *ArenaAllocator) Allocator.Error!void {
            defer _ = a.reset(.retain_capacity);

            const allocator: Allocator = a.allocator();
            r.tracked_allocator.metered_allocator.backing = allocator;

            for (0..10) |_| {
                _ = try allocator.alloc(u8, 256);
            }
        }
    }.run, .{ runner, arena });
}

const MyEnum = enum { cake, watermelon, pickles, benchmark };

const std = @import("std");
const zutil = @import("zutil");
const region_allocator = zutil.region_allocator;
const benchmark = zutil.benchmark;
const Io = std.Io;
const Arg = zutil.cli.Arg;
const Flag = zutil.cli.Flag;
const FlagSet = zutil.cli.FlagSet;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const DebugAllocator = std.heap.DebugAllocator;
const print = std.debug.print;
