//! Benchmarking module - very primitive

pub fn run(opts: Opts, testFn: anytype, args: std.meta.ArgsTuple(@TypeOf(testFn))) error{CouldNotCompleteBenchmark}!void {
    for (0..opts.runs) |_| {
        @call(.auto, testFn, args) catch return error.CouldNotCompleteBenchmark;
    }
}

pub const Opts = struct {
    runs: u32 = 1000,
};

pub const Results = struct {
    time_elapsed_ns: i96,
    allocations: usize,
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

    inline fn Type(comptime self: MeterOverflowBehavior) type {
        return switch (self) {
            .no_overflow, .overwrite_newest => void,
            .overwrite_oldest => usize,
        };
    }

    inline fn initialValue(comptime self: MeterOverflowBehavior) self.Type() {
        return switch (self) {
            .no_overflow, .overwrite_newest => {},
            .overwrite_oldest => 0,
        };
    }
};

pub fn Meter(
    comptime T: type,
    comptime overflow_behavior: MeterOverflowBehavior,
) type {
    switch (@typeInfo(T)) {
        .float, .int => {},
        else => @compileError("T must be a numeric type, found `" ++ T ++ "`"),
    }
    return struct {
        data_points: ArrayList(T),
        overflow_counter: overflow_behavior.Type(),
        lock: root.SpinLock,

        const MeterSelf = @This();

        /// All meters are bounded for simplicity.
        /// It's most convenient if they simply don't return OOM errors while recording data points with pre-configured overflow behavior.
        pub fn init(buffer: []T, concurrency: root.Concurrency) MeterSelf {
            std.debug.assert(buffer.len > 0);
            return .{
                .data_points = .initBuffer(buffer),
                .overflow_counter = overflow_behavior.initialValue(),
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
            self.data_points.appendBounded(value) catch switch (comptime overflow_behavior) {
                .no_overflow => return false,
                .overwrite_newest => self.data_points.items[self.data_points.items.len - 1] = value,
                .overwrite_oldest => {
                    if (self.overflow_counter >= self.data_points.items.len) {
                        self.overflow_counter = 0;
                    }
                    defer self.overflow_counter += 1;
                    self.data_points.items[self.overflow_counter] = value;
                }
            };
            return true;
        }

        /// Creates a copy of the items, sorts them, and returns the median.
        /// The reason we do not simply sort the data points is because its order preserves the historical arrival of values.
        /// This is important to prevent bias when overwriting is allowed.
        /// However, the data is cleaned up in this function, so there is nothing for the caller to free.
        pub fn median(
            self: MeterSelf,
            gpa: Allocator,
            context: anytype,
            comptime lessThanFn: fn (@TypeOf(context), a: T, b: T) bool,
        ) Allocator.Error!T {
            const copy: []T = try gpa.dupe(T, self.data_points.items);
            defer gpa.free(copy);
            mem.sortUnstable(T, copy, context, lessThanFn);
            const median_idx: usize = @divCeil(self.data_points.items.len, 2) -| 1;
            return self.data_points.items[median_idx];
        }

        /// Will attempt to calculate an average.
        /// If the running sum becomes NaN, (-/+) infinity, or SNaN, will return `error.CannotBeCalculated`.
        /// Since we're calculating the average with such a large floating-point number, this should be unlikely.
        pub fn avg(self: MeterSelf) error{CannotBeCalculated}!f64 {
            var sum: f64 = 0;
            for (self.data_points.items) |data| {
                sum += @as(f64, switch (@typeInfo(T)) {
                    .float => @floatCast(data),
                    .int => @floatFromInt(data),
                    else => comptime unreachable,
                });
                if (sum != 0.0 and !std.math.isNormal(sum)) {
                    return error.CannotBeCalculated;
                }
            }
            return sum / @as(f64, @floatFromInt(self.data_points.items.len));
        }
    };
}

test "Meter median/avg - odd data points" {
    var buffer: [3]u8 = undefined;
    var meter: Meter(u8, .no_overflow) = .init(&buffer, .single_threaded);
    var data_point: u8 = 1;
    while (meter.record(data_point)) data_point += 1;
    const ctx: struct {
        fn lessThan(_: @This(), a: u8, b: u8) bool {
            return a < b;
        }
    } = .{};
    try testing.expectEqual(2, try meter.median(testing.allocator, ctx, @TypeOf(ctx).lessThan));
    try testing.expectEqual(2.0, try meter.avg());
}
test "Meter median/avg - even data points" {
    var buffer: [4]u8 = undefined;
    var meter: Meter(u8, .no_overflow) = .init(&buffer, .single_threaded);
    var data_point: u8 = 1;
    while (meter.record(data_point)) data_point += 1;
    const ctx: struct {
        fn lessThan(_: @This(), a: u8, b: u8) bool {
            return a < b;
        }
    } = .{};
    try testing.expectEqual(2, try meter.median(testing.allocator, ctx, @TypeOf(ctx).lessThan));
    try testing.expectEqual(2.5, try meter.avg());
}
test "Meter(f128, ...)" {
    var buffer: [4]f128 = undefined;
    var meter: Meter(f128, .no_overflow) = .init(&buffer, .single_threaded);
    const data_points: [4]f128 = .{ 3.00, 6.00, 9.00, 2.00 };
    for (data_points) |data| try testing.expect(meter.record(data));
    try testing.expectEqual(5.0, try meter.avg());
}

const std = @import("std");
const root = @import("root.zig");
const mem = std.mem;
const testing = std.testing;
const Io = std.Io;
const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;
