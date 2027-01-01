//! Benchmarking module - very primitive.
//! Not documented because I don't really consider this done, but I wanted to at least get some of this written.
//! The `Meter(T)` is the most useful type in this namespace that I would imagine using for general telemetry, not just benchmarking.

/// Runs a benchmark
pub const Runner = struct {
    /// Optionally can track allocations that occur during a run in the benchmark
    tracked_allocator: union(AllocationTrackingStrategy) {
        /// Used primarily for correctness more than measurement
        safe_allocator: SafeAllocator,
        /// Use this to actually measure speed since it merely wraps the inner allocator and tracks allocation count/bytes
        metered_allocator: MeteredAllocator,
        /// No allocation tracking configured
        no_allocation_tracking,
    },
    /// Used internally by the runner
    internal_allocator: Allocator,

    var test_output: bool = true;

    const log = if (builtin.is_test) struct {
        var null_writer: Io.Writer.Discarding = .init(&.{});

        fn err(comptime msg: []const u8, args: anytype) void {
            switch (testing.log_level) {
                .debug => std.debug.print("benchmark.Runner [err]: " ++ msg ++ "\n", args),
                else => null_writer.writer.print(msg, args) catch {},
            }
        }
    } else std.log.scoped(.@"benchmark.Runner");

    pub const Error = error{ CouldNotComplete, MemoryLeak } || Allocator.Error;

    const AllocationTrackingStrategy = enum {
        safe_allocator,
        metered_allocator,
        no_allocation_tracking,
    };

    pub const ConfigureTrackAllocations = union(AllocationTrackingStrategy) {
        /// Used primarily for correctness more than measurement
        safe_allocator: SafeAllocator.Options,
        /// Use this to actually measure speed since it merely wraps the inner allocator and tracks allocation count/bytes
        metered_allocator,
        /// No allocation tracking configured
        no_allocation_tracking,
    };

    /// Initialize a runner, configuring whether or not it should track allocations.
    /// If you wish to track allocations, make sure to use the result of `trackedAllocator()` for the benchmark's `Allocator` argument, if one exists.
    pub fn init(gpa: Allocator, track_allocations: ConfigureTrackAllocations) Runner {
        return .{
            .internal_allocator = gpa,
            .tracked_allocator = switch (track_allocations) {
                .safe_allocator => |opts| .{ .safe_allocator = .init(gpa, opts) },
                .metered_allocator => .{ .metered_allocator = .init(gpa) },
                .no_allocation_tracking => .no_allocation_tracking,
            },
        };
    }

    /// Assumes `tracked_allocator` is not `no_allocation_tracking`.
    pub fn trackedAllocator(self: *Runner) Allocator {
        return switch (self.tracked_allocator) {
            .safe_allocator => |*s| s.allocator(),
            .metered_allocator => |*m| m.allocator(),
            .no_allocation_tracking => unreachable,
        };
    }

    /// Run a benchmark, configuring how often to run it.
    /// If a benchmark function returns an error, we will halt.
    /// `testFn` must coerce to `TError!void`, where `TError` is any error set.
    pub fn run(
        self: *Runner,
        io: Io,
        opts: Opts,
        testFn: anytype,
        args: std.meta.ArgsTuple(@TypeOf(testFn)),
    ) Error!Results {
        std.debug.assert(opts.run_batches > 0);
        std.debug.assert(opts.runs_per_batch > 0);

        const time_meter_buf: []i96 = try self.internal_allocator.alloc(i96, opts.run_batches);
        errdefer self.internal_allocator.free(time_meter_buf);

        const allocations_meter_buf: ?[]usize = switch (self.tracked_allocator) {
            .no_allocation_tracking => null,
            else => try self.internal_allocator.alloc(usize, opts.run_batches),
        };
        errdefer if (allocations_meter_buf) |buf| self.internal_allocator.free(buf);

        const allocated_bytes_meter_buf: ?[]usize = switch (self.tracked_allocator) {
            .metered_allocator => try self.internal_allocator.alloc(usize, opts.run_batches),
            else => null,
        };
        errdefer if (allocated_bytes_meter_buf) |buf| self.internal_allocator.free(buf);

        var results: Results = .{
            .total_time_elapsed_ns = 0,
            .allocations = if (allocations_meter_buf) |buf| .init(buf, .no_overflow, .single_threaded) else null,
            .allocated_bytes = if (allocated_bytes_meter_buf) |buf| .init(buf, .no_overflow, .single_threaded) else null,
            .elapsed_time_meter = .init(time_meter_buf, .no_overflow, .single_threaded),
        };

        // warm-up...
        for (0..opts.warmup_runs) |i| {
            const run_result: meta.ErrorComponent(@TypeOf(testFn))!void = @call(.auto, testFn, args);
            run_result catch |err| {
                if (test_output) if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                log.err("Encountered error on benchmark warmup run {d}: {t}", .{ i, err });
                return error.CouldNotComplete;
            };
            // don't record warmups
            try self.cleanup(null, null);
        }

        // now the real runs...
        const start_time: Io.Timestamp = .now(io, .awake);
        for (0..opts.run_batches) |i| {
            const run_start_time: Io.Timestamp = .now(io, .awake);
            var running_allocs_entry_count: usize = 0;
            var running_allocation_bytes: usize = 0;
            for (0..opts.runs_per_batch) |j| {
                const run_result: meta.ErrorComponent(@TypeOf(testFn))!void = @call(.auto, testFn, args);
                run_result catch |err| {
                    if (test_output) if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                    log.err("Encountered error on benchmark batch {d}, run {d}: {t}", .{ i, j, err });
                    return error.CouldNotComplete;
                };
                try self.cleanup(&running_allocs_entry_count, &running_allocation_bytes);
            }

            // record average time, allocation count, and allocated bytes from the batch
            const run_end_time: Io.Duration = run_start_time.untilNow(io, .awake);
            std.debug.assert(
                results.elapsed_time_meter.record(@divTrunc(run_end_time.nanoseconds, opts.runs_per_batch)),
            );
            if (results.allocations) |*meter| std.debug.assert(meter.record(@divTrunc(running_allocs_entry_count, opts.runs_per_batch)));
            if (results.allocated_bytes) |*meter| std.debug.assert(meter.record(@divTrunc(running_allocation_bytes, opts.runs_per_batch)));
        }
        results.total_time_elapsed_ns = start_time.untilNow(io, .awake).nanoseconds;
        return results;
    }

    /// Run after each run and warmup run, but those shouldn't be recorded (hence the optional results)
    fn cleanup(self: *Runner, out_allocs_entry_count: ?*usize, out_allocation_bytes: ?*usize) error{MemoryLeak}!void {
        switch (self.tracked_allocator) {
            .safe_allocator => |*safe_allocator| {
                if (out_allocs_entry_count) |out| out.* += safe_allocator.allocs_entry_count;
                const safe_allocator_opts: SafeAllocator.Options = .{
                    .stack_trace_frames = safe_allocator.stack_trace_size -| 1,
                    .check_write_after_free = safe_allocator.check_write_after_free,
                    .canary = safe_allocator.canary,
                    .bucket_size_log2 = safe_allocator.bucket_size_log2,
                    .block_size_log2 = safe_allocator.block_size_log2,
                };
                // we always have to reset this, even if it leaks (fails assertions in SafeAllocator otherwise)
                defer safe_allocator.* = .init(self.internal_allocator, safe_allocator_opts);
                const leaked: usize = safe_allocator.deinitLog(test_output);
                if (leaked > 0) {
                    log.err("Leaked {d} allocations.", .{leaked});
                    return error.MemoryLeak;
                }
            },
            .metered_allocator => |*metered_allocator| {
                if (out_allocs_entry_count) |out| out.* += metered_allocator.allocs_entry_count;
                if (out_allocation_bytes) |out| out.* += metered_allocator.total_allocated_bytes;
                metered_allocator.reset();
            },
            else => {},
        }
    }

    test run {
        Runner.test_output = false;
        defer Runner.test_output = true;

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();

        var runner: Runner = .init(arena.allocator(), .{ .safe_allocator = .{} });
        // failed case
        {
            try testing.expectError(error.CouldNotComplete, runner.run(testing.io, .{}, struct {
                fn runTest() error{Failure}!void {
                    return error.Failure;
                }
            }.runTest, .{}));
        }
        // leak case
        {
            try testing.expectError(error.MemoryLeak, runner.run(testing.io, .{}, struct {
                fn runTest(gpa: Allocator) Allocator.Error!void {
                    _ = try gpa.alloc(u8, 100);
                    // oops, it leaked
                }
            }.runTest, .{runner.trackedAllocator()}));
        }
        // success
        {
            var result: Results = try runner.run(testing.io, .{ .run_batches = 20 }, struct {
                fn runTest(gpa: Allocator) Allocator.Error!void {
                    const memory: []u8 = try gpa.alloc(u8, 100);
                    gpa.free(memory);
                }
            }.runTest, .{runner.trackedAllocator()});
            defer result.deinit(&runner);

            try testing.expectEqual(20, result.elapsed_time_meter.data_points.items.len);
            try testing.expectEqual(20, result.allocations.?.data_points.items.len);
        }
    }
};

/// Configure benchmarking
pub const Opts = struct {
    /// Number of measured run batches
    run_batches: u32 = 1000,
    /// Number of warmup runs (not recorded, but it gets the CPU optimized for ideal measuring)
    warmup_runs: u32 = 50,
    /// To reduce the noise caused by checking the clocks, we'll perform several runs in a batch and determine a more accurate time by dividing the total time by batch size.
    runs_per_batch: u32 = 1,
};

pub const Results = struct {
    /// Record total time for all benchmark runs to finish
    total_time_elapsed_ns: i96,
    /// Meter for how many allocations made
    allocations: ?Meter(usize),
    /// Meter for how many bytes have been allocated
    allocated_bytes: ?Meter(usize),
    /// Meter for how long each run took
    elapsed_time_meter: Meter(i96),

    pub fn dump(
        writer: *Io.Writer,
        results: []const Results,
        comptime result_names: []const []const u8,
    ) error{ CannotBeCalculated, WriteFailed }!void {
        std.debug.assert(results.len == result_names.len);

        const cell_width: usize = comptime cell_width: {
            var sum: usize = 0;
            for (result_names) |r| sum += r.len;
            break :cell_width @max(sum, 13);
        };
        const header_fmt: []const u8 = comptimePrint(comptimePrint(
            "| {{s:<{d}}} | {{s:<{d}}} | {{s:<{d}.3}} | {{s:<{d}.3}} |\n",
            .{ cell_width, cell_width, cell_width, cell_width },
        ), .{ "Results", "Alloc (count)", "Alloc (bytes)", "Time (ns)" });

        const horizontal_line: [(cell_width * 4) + 13]u8 = @splat('-');
        try writer.writeAll(horizontal_line ++ "\n");
        try writer.writeAll(header_fmt);
        try writer.writeAll(horizontal_line ++ "\n");

        const row_fmt: []const u8 = comptimePrint(
            "| {{s:<{d}}} | {{?d:>{d}.3}} | {{?d:>{d}.3}} | {{d:>{d}.3}} |\n",
            .{ cell_width, cell_width, cell_width, cell_width },
        );
        for (results, result_names) |r, name| {
            try writer.print(row_fmt, .{
                name,
                if (r.allocations) |a| try a.avg() else null,
                if (r.allocated_bytes) |a| try a.avg() else null,
                try r.elapsed_time_meter.avg(),
            });
            try writer.writeAll(horizontal_line ++ "\n");
        }
        try writer.flush();
    }

    pub fn deinit(self: *Results, runner: *const Runner) void {
        if (self.allocations) |*a| a.data_points.deinit(runner.internal_allocator);
        if (self.allocated_bytes) |*a| a.data_points.deinit(runner.internal_allocator);
        self.elapsed_time_meter.data_points.deinit(runner.internal_allocator);
        self.* = undefined;
    }
};

pub const MeteredAllocator = struct {
    backing: Allocator,
    allocs_entry_count: usize,
    total_allocated_bytes: usize,

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn init(gpa: Allocator) MeteredAllocator {
        return .{
            .backing = gpa,
            .allocs_entry_count = 0,
            .total_allocated_bytes = 0,
        };
    }

    pub fn allocator(self: *MeteredAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn reset(self: *MeteredAllocator) void {
        self.allocs_entry_count = 0;
        self.total_allocated_bytes = 0;
    }

    fn alloc(impl: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *MeteredAllocator = @ptrCast(@alignCast(impl));
        self.total_allocated_bytes += len;
        self.allocs_entry_count += 1;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(impl: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *MeteredAllocator = @ptrCast(@alignCast(impl));
        if (memory.len < new_len) {
            self.total_allocated_bytes += new_len - memory.len;
        }
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(impl: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *MeteredAllocator = @ptrCast(@alignCast(impl));
        if (memory.len < new_len) {
            self.total_allocated_bytes += new_len - memory.len;
        }
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(impl: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *MeteredAllocator = @ptrCast(@alignCast(impl));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

pub const MeterOverflowBehavior = enum {
    /// Meter will stop recording once its data points are full.
    no_overflow,
    /// Meter will only overwrite the newest record, thus preserving previous historical data points.
    overwrite_newest,
    /// Recommended on long-lived meters when a sliding window of current data is desired.
    /// This strategy does have a possible bias where as the lifetime of the meter continues, the values may trend up or down,
    /// and that trend can be hard to detect when constantly overwriting data points.
    overwrite_oldest,
};

pub fn Meter(comptime T: type) type {
    switch (@typeInfo(T)) {
        .float, .int => {},
        else => @compileError("T must be a numeric type, found `" ++ @typeName(T) ++ "`"),
    }
    return struct {
        data_points: ArrayList(T),
        overflow_behavior: union(MeterOverflowBehavior) {
            no_overflow,
            overwrite_newest,
            overwrite_oldest: usize,
        },
        lock: root.SpinLock,

        const MeterSelf = @This();

        /// All meters are bounded for simplicity.
        /// It's the most convenient if they simply don't return OOM errors while recording data points
        /// We'll lean on pre-configured overflow behavior if we end up recording more data than we have room for.
        pub fn init(buffer: []T, overflow_behavior: MeterOverflowBehavior, concurrency: root.Concurrency) MeterSelf {
            std.debug.assert(buffer.len > 0);
            return .{
                .data_points = .initBuffer(buffer),
                .overflow_behavior = switch (overflow_behavior) {
                    .no_overflow => .no_overflow,
                    .overwrite_newest => .overwrite_newest,
                    .overwrite_oldest => .{ .overwrite_oldest = 0 },
                },
                .lock = switch (concurrency) {
                    .single_threaded => .single_threaded,
                    .thread_safe => .{ .thread_safe = .unlocked },
                },
            };
        }

        /// Returns `true` if `value` was successfully recorded.
        /// `false` indicates this record was dropped.
        pub fn record(self: *MeterSelf, value: T) bool {
            while (!self.lock.tryLock()) {} // spin lock is acceptable; this operation is fast
            defer self.lock.unlock();
            self.data_points.appendBounded(value) catch switch (self.overflow_behavior) {
                .no_overflow => return false,
                .overwrite_newest => self.data_points.items[self.data_points.items.len - 1] = value,
                .overwrite_oldest => |*counter| {
                    if (counter.* >= self.data_points.items.len) {
                        counter.* = 0;
                    }
                    defer counter.* += 1;
                    self.data_points.items[counter.*] = value;
                }
            };
            return true;
        }

        /// Creates a copy of the items, sorts them, and returns the low, high, and median.
        /// The reason we do not simply sort the data points is because its order preserves the historical arrival of values.
        /// The copied data is cleaned up in this function, so there is nothing for the caller to free.
        /// In the event of an even number of data points, we'll take the lower median or higher median, depending on the value of `median_strategy`.
        pub fn sortedStats(
            self: *const MeterSelf,
            gpa: Allocator,
            median_strategy: enum { low_median, high_median },
        ) Allocator.Error!SortedStats(T) {
            if (self.data_points.items.len < 1) {
                return .zero;
            }
            const copy: []T = try gpa.dupe(T, self.data_points.items);
            defer gpa.free(copy);

            mem.sortUnstable(T, copy, {}, std.sort.asc(T));

            const median_idx: usize = switch (median_strategy) {
                .low_median => @divCeil(copy.len, 2) - 1,
                .high_median => @divFloor(copy.len, 2),
            };
            return .{
                .low = copy[0],
                .median = copy[median_idx],
                .high = copy[copy.len - 1],
            };
        }

        pub fn sum(self: *const MeterSelf) error{CannotBeCalculated}!f64 {
            var total: f64 = 0;
            for (self.data_points.items) |data| total += f64Convert(data);
            if (std.math.isNan(total)) {
                return error.CannotBeCalculated;
            }
            return total;
        }

        /// Will attempt to calculate an average.
        /// If the running sum becomes NaN, (-/+) infinity, or SNaN, will return `error.CannotBeCalculated`.
        /// Since we're calculating the average with such a large floating-point number, this should be unlikely.
        pub fn avg(self: *const MeterSelf) error{CannotBeCalculated}!f64 {
            return try self.sum() / @as(f64, @floatFromInt(self.data_points.items.len));
        }

        /// Calculate the standard deviation of the data points
        pub fn stdDev(self: *const MeterSelf) error{CannotBeCalculated}!f64 {
            const mean: f64 = try self.avg();
            return try self.stdDevFromAvg(mean);
        }

        pub fn stdDevFromAvg(self: *const MeterSelf, mean: f64) error{CannotBeCalculated}!f64 {
            var sum_of_squares: f64 = 0;
            for (self.data_points.items) |data| {
                const diff: f64 = f64Convert(data) - mean;
                sum_of_squares += diff * diff;
            }
            if (std.math.isNan(sum_of_squares)) {
                return error.CannotBeCalculated;
            }
            const variance: f64 = sum_of_squares / @as(f64, @floatFromInt(self.data_points.items.len -| 1));
            return std.math.sqrt(variance);
        }

        /// Calculate the standard error
        pub fn stdErr(self: *const MeterSelf) error{CannotBeCalculated}!f64 {
            const std_dev: f64 = try self.stdDev();
            return self.stdErrFromStdDev(std_dev);
        }

        pub fn stdErrFromStdDev(self: *const MeterSelf, std_dev: f64) f64 {
            return std_dev / std.math.sqrt(@as(f64, @floatFromInt(self.data_points.items.len)));
        }

        fn f64Convert(x: T) f64 {
            return switch (@typeInfo(T)) {
                .float => @floatCast(x),
                .int => @floatFromInt(x),
                else => comptime unreachable,
            };
        }
    };
}

/// Stats acquired from sorting our data points
pub fn SortedStats(comptime T: type) type {
    return struct {
        /// Lowest value recorded
        low: T,
        /// Median value recorded
        median: T,
        /// Lowest value recorded
        high: T,

        pub const zero: SortedStats(T) = .{
            .low = 0,
            .median = 0,
            .high = 0,
        };
    };
}

test "Meter median/avg - odd data points" {
    var buffer: [3]u8 = undefined;
    var meter: Meter(u8) = .init(&buffer, .no_overflow, .single_threaded);
    for ([_]u8{ 3, 1, 2 }) |d| try testing.expect(meter.record(d));
    try testing.expect(!meter.record(4));

    var stats: SortedStats(u8) = try meter.sortedStats(testing.allocator, .low_median);
    try testing.expectEqual(1, stats.low);
    try testing.expectEqual(2, stats.median);
    try testing.expectEqual(3, stats.high);

    stats = try meter.sortedStats(testing.allocator, .high_median);
    try testing.expectEqual(1, stats.low);
    try testing.expectEqual(2, stats.median);
    try testing.expectEqual(3, stats.high);

    try testing.expectEqual(2.0, try meter.avg());
}
test "Meter median/avg - even data points" {
    var buffer: [4]u8 = undefined;
    var meter: Meter(u8) = .init(&buffer, .no_overflow, .single_threaded);
    for ([_]u8{ 3, 4, 1, 2 }) |d| try testing.expect(meter.record(d));
    try testing.expect(!meter.record(5));

    var stats: SortedStats(u8) = try meter.sortedStats(testing.allocator, .low_median);
    try testing.expectEqual(1, stats.low);
    try testing.expectEqual(2, stats.median);
    try testing.expectEqual(4, stats.high);

    stats = try meter.sortedStats(testing.allocator, .high_median);
    try testing.expectEqual(1, stats.low);
    try testing.expectEqual(3, stats.median);
    try testing.expectEqual(4, stats.high);

    try testing.expectEqual(2.5, try meter.avg());
}
test "Meter(f128)" {
    var buffer: [4]f128 = undefined;
    var meter: Meter(f128) = .init(&buffer, .no_overflow, .single_threaded);
    const data: [4]f128 = .{ 3.00, 6.00, 9.00, 2.00 };
    for (data) |d| try testing.expect(meter.record(d));
    try testing.expectEqual(5.0, try meter.avg());
}
test "Meter stdDev" {
    var buffer: [8]u32 = undefined;
    var meter: Meter(u32) = .init(&buffer, .no_overflow, .single_threaded);
    const data: [8]u32 = .{ 2, 4, 4, 4, 5, 5, 7, 9 };
    for (data) |d| try testing.expect(meter.record(d));
    try testing.expectEqual(2.138, @round(try meter.stdDev() * 1000.0) / 1000.0);
}
test "Meter stdErr" {
    var buffer: [8]u32 = undefined;
    var meter: Meter(u32) = .init(&buffer, .no_overflow, .single_threaded);
    const data: [8]u32 = .{ 2, 4, 4, 4, 5, 5, 7, 9 };
    for (data) |d| try testing.expect(meter.record(d));
    try testing.expectEqual(0.756, @round(try meter.stdErr() * 1000.0) / 1000.0);
}

comptime {
    _ = Runner;
}

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root.zig");
const meta = @import("meta.zig");
const mem = std.mem;
const testing = std.testing;
const Io = std.Io;
const Allocator = mem.Allocator;
const Alignment = mem.Alignment;
const ArrayList = std.ArrayList;
const SafeAllocator = std.heap.SafeAllocator;
const comptimePrint = std.fmt.comptimePrint;
