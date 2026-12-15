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
    const set: FlagSet = .initBounded(all_flags.len, all_flags, &buf);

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
        return;
    } else |err| {
        switch (err) {
            error.ConvertFailure => print("ERR: Cannot convert argument 'required' (value='{s}') to {s}\n", .{ required.value.?, @typeName(MyEnum) }),
            error.Unassigned => print("ERR: Argument 'required' was unassigned\n", .{}),
        }
        return err;
    }
}

fn runBenchmark(io: Io, gpa: Allocator) (Io.ConcurrentError || benchmark.Runner.Error)!void {
    var mother_ship: region_allocator.MotherShip(.@"8") = undefined;
    try mother_ship.init(gpa, .{ .region_size = 1024, .region_count = 10 });
    defer mother_ship.deinit(gpa);

    var runner: benchmark.Runner = .init(gpa, .{ .track_allocations = .{} });
    const results: benchmark.Results = try benchmarkRegionAllocator(io, &runner, &mother_ship);
    defer results.deinit(runner);
}

fn benchmarkRegionAllocator(
    io: Io,
    runner: *benchmark.Runner,
    mother_ship: *region_allocator.MotherShip(.@"8"),
) benchmark.Runner.Error!benchmark.Results {
    return try runner.run(io, .{}, struct {
        fn run(r: *benchmark.Runner, m: *region_allocator.MotherShip(.@"8")) Allocator.Error!void {
            const region: *region_allocator.Region(.@"8") = m.claimRegion(.{
                .packing_strategy = .{ .first_open = 8 },
            }) orelse return error.OutOfMemory;
            defer region.freeChain();

            const allocator: Allocator = region.allocator();
            r.tracked_allocator.?.backing = allocator;
            // TODO : allocate stuff!
        }
    }.run, .{ runner, mother_ship });
}

fn benchmarkArenaAllocator(
    io: Io,
    runner: *benchmark.Runner,
    arena: *ArenaAllocator,
) benchmark.Runner.Error!benchmark.Results {
    return try runner.run(io, .{}, struct {
        fn run(r: *benchmark.Runner, a: *ArenaAllocator) Allocator.Error!void {
            defer a.reset(.retain_capacity);

            const allocator: Allocator = a.allocator();
            r.tracked_allocator.?.backing = allocator;
            // TODO : allocate stuff!
        }
    }.run, .{ runner, arena });
}

const MyEnum = enum { cake, watermelon, pickles, benchmark };

const std = @import("std");
const zutil = @import("zutil");
const region_allocator = @import("region_allocator.zig");
const benchmark = zutil.benchmark;
const Io = std.Io;
const Arg = zutil.cli.Arg;
const Flag = zutil.cli.Flag;
const FlagSet = zutil.cli.FlagSet;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const DebugAllocator = std.heap.DebugAllocator;
const print = std.debug.print;
