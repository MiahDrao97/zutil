//! Various utilities that I find myself reusing across Zig codebases.
//! - MiahDrao97

/// Command line utilies namespace
pub const cli = @import("cli.zig");
/// String utilities namespace
pub const string = struct {
    /// Casing utilities
    pub const Casing = @import("string/Casing.zig");
    /// Date format utilities
    pub const DateTimeFormat = @import("string/DateTimeFormat.zig");
};
/// Minefield namespace for testing error paths, exactly like M. Hashimoto's Tripwire
pub const minefield = @import("minefield.zig");
/// Meta-programming utilities
pub const meta = @import("meta.zig");
/// Memory cache and related types
pub const mem_cache = @import("mem_cache.zig");
/// General-purpose memory cache for memoizing values
pub const MemCache = mem_cache.Default;
/// Create a memory cache of any max alignment
pub const MemCacheAligned = mem_cache.Aligned;
/// Universallty unique identifer
pub const Uuid = @import("uuid.zig").Uuid;

/// A managed value is useful when memory won't be or can't be freed after doing the work to create said value.
/// However, when this managed value is freed, all memory allocated when it was created will also be freed.
pub fn Managed(comptime T: type) type {
    return struct {
        /// Value itself
        value: T,
        /// Arena used to create the managed value
        arena: ArenaAllocator,

        const mine = minefield.set(enum { init }, anyerror);

        /// Create a new managed value.
        /// Returns `self.*` (usually because you're returning this managed value or passing it as an argument).
        /// This requires a 2-step initialization. Example:
        /// ```zig
        /// var managed: Managed(T) = undefined;
        /// _ = try managed.create(gpa, ctx, @TypeOf(ctx).initValue);
        /// ```
        pub fn create(
            self: *Managed(T),
            gpa: Allocator,
            context: anytype,
            initFn: fn (@TypeOf(context), Allocator) anyerror!T,
        ) !Managed(T) {
            self.arena = .init(gpa);
            errdefer self.arena.deinit();

            try mine.stepOn(.init);
            self.value = try initFn(context, self.arena.allocator());
            return self.*;
        }

        /// Destroy the managed value and all memory allocated when creating it.
        pub fn deinit(self: Managed(T)) void {
            self.arena.deinit();
        }

        test create {
            const Value = struct {
                str: []const u8,
            };
            const init_ctx: struct {
                fn initValue(_: @This(), gpa: Allocator) anyerror!Value {
                    return .{ .str = try gpa.dupe(u8, "test") };
                }
            } = .{};

            // success
            {
                var val: Managed(Value) = undefined;
                _ = try val.create(testing.allocator, init_ctx, @TypeOf(init_ctx).initValue);
                defer val.deinit();

                try testing.expectEqualStrings("test", val.value.str);
            }
            // failure
            {
                mine.detonateOn(.init, error.OutOfMemory);

                var val: Managed(Value) = undefined;
                try testing.expectError(
                    error.OutOfMemory,
                    val.create(testing.allocator, init_ctx, @TypeOf(init_ctx).initValue),
                );
                try mine.cleanup(.reset);
            }
        }
    };
}

/// Intern segments of `[]const u8` for better memory storage.
/// Note that this structure is expected only to grow.
pub const InternedByteArray = InternedByteArrayAligned(.@"1");

/// Align the bytes, if desired.
/// Each segment will be aligned, according to whichever alignment you specify.
pub fn InternedByteArrayAligned(comptime alignment: Alignment) type {
    return struct {
        inner: ArrayListAligned(u8, alignment),
        segment_count: u32,

        const Self = @This();

        pub const Index = enum(u32) { _ };

        pub const empty: Self = .{ .inner = .empty, .segment_count = 0 };

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.inner.deinit(gpa);
            self.* = undefined;
        }

        /// Intern a segment at the end of the byte array.
        /// Each segment is aligned, and padding will prepend any segment if needed.
        pub fn append(self: *Self, gpa: Allocator, str: []const u8) Allocator.Error!Index {
            const next: usize = self.inner.items.len;
            const offset: Index = if (alignment.check(next))
                @fromBackingInt(@intCast(next))
            else unaligned: {
                const diff: usize = alignment.forward(next) - next;
                try self.inner.appendNTimes(gpa, 0, diff);
                break :unaligned @fromBackingInt(@intCast(self.inner.items.len));
            };
            std.debug.assert(alignment.check(@backingInt(offset)));
            try self.inner.appendSlice(gpa, str);
            try self.inner.append(gpa, 0);
            self.segment_count += 1;
            return offset;
        }

        /// Get a segment.
        /// Each segment is aligned.
        /// Note that if more segments are appended, that may invalidate the returned pointer.
        pub fn get(self: *const Self, index: Index) []align(alignment.toByteUnits()) const u8 {
            return @alignCast(mem.sliceTo(self.inner.items[@backingInt(index)..], 0));
        }

        pub fn iterator(self: *const Self) Iterator {
            return .{ .offset = 0, .byte_array = self };
        }

        pub const Iterator = struct {
            offset: u32,
            byte_array: *const Self,

            pub fn next(self: *Iterator) ?[]align(alignment.toByteUnits()) const u8 {
                var result: ?[]align(alignment.toByteUnits()) const u8 = null;
                if (self.offset < self.byte_array.inner.items.len) {
                    std.debug.assert(alignment.check(self.offset));
                    result = @alignCast(mem.sliceTo(self.byte_array.inner.items[self.offset..], 0));
                    self.offset += @intCast(result.?.len + 1); // add 1 to include the sentinel value
                    // alignment check...
                    if (!alignment.check(self.offset)) {
                        self.offset = @intCast(alignment.forward(self.offset));
                    }
                }
                return result;
            }
        };
    };
}

test InternedByteArray {
    var byte_array: InternedByteArray = .empty;
    defer byte_array.deinit(testing.allocator);

    errdefer std.debug.print("Bytes: {s}\n    {x}\n", .{ byte_array.inner.items, byte_array.inner.items });

    var idx: InternedByteArray.Index = try byte_array.append(testing.allocator, "hi");
    try testing.expectEqual(0, @backingInt(idx));
    idx = try byte_array.append(testing.allocator, "hello");
    try testing.expectEqual(3, @backingInt(idx));

    try testing.expectEqual(2, byte_array.segment_count);

    const hello: []const u8 = byte_array.get(idx);
    try testing.expectEqualStrings("hello", hello);

    idx = try byte_array.append(testing.allocator, "");
    try testing.expectEqual(9, @backingInt(idx));
    try testing.expectEqual(3, byte_array.segment_count);

    var iter: InternedByteArray.Iterator = byte_array.iterator();
    try testing.expectEqualStrings("hi", iter.next().?);
    try testing.expectEqualStrings("hello", iter.next().?);
    try testing.expectEqualStrings("", iter.next().?);
    try testing.expectEqual(null, iter.next());
}
test InternedByteArrayAligned {
    const Aligned = InternedByteArrayAligned(.@"4");
    var byte_array: Aligned = .empty;
    defer byte_array.deinit(testing.allocator);

    errdefer std.debug.print("Bytes: {s}\n    {x}\n", .{ byte_array.inner.items, byte_array.inner.items });

    var idx: Aligned.Index = try byte_array.append(testing.allocator, "hello");
    try testing.expectEqual(0, @backingInt(idx));
    idx = try byte_array.append(testing.allocator, "hi");
    try testing.expectEqual(8, @backingInt(idx));
    idx = try byte_array.append(testing.allocator, "");
    try testing.expectEqual(12, @backingInt(idx));

    var iter: Aligned.Iterator = byte_array.iterator();
    var next_str: []align(4) const u8 = iter.next() orelse return error.ValueNotFound;
    try testing.expectEqualStrings("hello", next_str);

    next_str = iter.next() orelse return error.ValueNotFound;
    try testing.expectEqualStrings("hi", next_str);

    next_str = iter.next() orelse return error.ValueNotFound;
    try testing.expectEqualStrings("", next_str);

    // end
    try testing.expectEqual(null, iter.next());
}

pub fn RegionAllocator(comptime alignment: Alignment) type {
    return struct {
        bytes: [*]align(alignment.toByteUnits()) u8,
        regions: [*]Region,
        free_list: SinglyLinkedList,
        lock: std.atomic.Mutex,
        opts: Opts,

        const RegionAllocatorSelf = @This();

        const log = std.log.scoped(.RegionAllocator);

        pub fn init(self: *RegionAllocatorSelf, gpa: Allocator, opts: Opts) Allocator.Error!void {
            std.debug.assert(opts.region_size % alignment.toByteUnits() == 0);

            const bytes: []align(alignment.toByteUnits()) u8 = try gpa.alignedAlloc(u8, alignment, opts.totalSize());
            errdefer gpa.free(bytes);

            const regions: []Region = try gpa.alloc(Region, opts.region_count);
            errdefer comptime unreachable;

            for (regions, 0..) |*r, i| r.* = .{
                .node = .{ .next = if (i + 1 < regions.len) &regions[i + 1].node else null },
                .owner = self,
                .ptr = @alignCast(bytes.ptr + (i * opts.region_size)),
                .len = opts.region_size,
                .idx = 0,
            };

            self.* = .{
                .bytes = bytes,
                .regions = regions,
                .free_list = .{ .first = &regions[0].node },
                .lock = .unlocked,
                .opts = opts,
            };
        }

        pub fn deinit(self: *RegionAllocatorSelf, gpa: Allocator) void {
            const slice: []align(alignment.toByteUnits()) u8 = self.bytes[0..self.opts.totalSize()];
            gpa.free(slice);
            gpa.free(self.regions[0..self.opts.region_count]);
        }

        /// Claim a region to store values in the `ObjectPool`.
        pub fn claimRegion(self: *RegionAllocatorSelf) ?*Region {
            while (!self.lock.tryLock()) {}
            defer self.lock.unlock();
            return self.claimRegionLocked();
        }

        fn claimRegionLocked(self: *RegionAllocatorSelf) ?*Region {
            std.debug.assert(self.lock == .locked);

            if (self.free_list.popFirst()) |free| {
                free.next = null; // dissociate this from other free regions
                return @fieldParentPtr("node", free);
            }
            return null;
        }

        fn extendRegion(self: *RegionAllocatorSelf, region: *Region, safety: Safety) bool {
            while (!self.lock.tryLock()) {}
            defer self.lock.unlock();

            // another thread may have extended this region while we waited
            if (region.nextRegion(safety)) |_| return true;

            std.debug.assert(region.node.next == null); // this should be assured by the region
            if (self.claimRegionLocked()) |new| {
                @atomicStore(?*SinglyLinkedList.Node, &region.node.next, &new.node, switch (safety) {
                    .single_threaded => .unordered,
                    .thread_safe => .release
                });
                return true;
            }
            return false;
        }

        pub const Opts = struct {
            region_count: u16,
            region_size: u16,

            fn totalSize(self: Opts) usize {
                return self.region_size * self.region_count;
            }
        };

        pub const Safety = enum {
            single_threaded,
            thread_safe,
        };

        /// Technically, this struct is what actually implements `Allocator`.
        pub const Region = struct {
            /// Tethering point for region chaining
            node: SinglyLinkedList.Node,
            /// A pointer to the mothership, if we need to extend this region
            owner: *RegionAllocatorSelf,
            /// The pointer to our segment in the buffer
            ptr: [*]align(alignment.toByteUnits()) u8,
            /// How long the buffer is
            len: u16,
            /// How far in our buffer we've written
            idx: u16,

            const vtable: Allocator.VTable = .{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            };

            const thread_safe_vtable: Allocator.VTable = .{
                .alloc = threadSafeAlloc,
                .resize = threadSafeResize,
                .remap = threadSafeRemap,
                .free = threadSafeFree,
            };

            /// Choose `.single_threaded` if anticipate a region chain belonging to a single thread.
            /// Otherwise, `.thread_safe` can handle multiple threads sharing the same region chain.
            pub fn allocator(self: *Region, mode: Safety) Allocator {
                return .{
                    .ptr = self,
                    .vtable = switch (mode) {
                        .single_threaded => &vtable,
                        .thread_safe => &thread_safe_vtable,
                    },
                };
            }

            fn extend(self: *Region, safety: Safety) ?*Region {
                return if (self.owner.extendRegion(self, safety)) self.nextRegion(safety) else null;
            }

            fn nextRegion(self: *Region, safety: Safety) ?*Region {
                return if (@atomicLoad(?*SinglyLinkedList.Node, &self.node.next, switch (safety) {
                    .single_threaded => .unordered,
                    .thread_safe => .acquire,
                })) |n| @fieldParentPtr("node", n) else null;
            }

            fn sliceContainsSlice(container: []u8, slice: []u8) bool {
                return @intFromPtr(slice.ptr) >= @intFromPtr(container.ptr) and
                    (@intFromPtr(slice.ptr) + slice.len) <= (@intFromPtr(container.ptr) + container.len);
            }

            fn memSlice(self: *const Region) []align(alignment.toByteUnits()) u8 {
                return self.ptr[0..self.len];
            }

            fn reset(self: *Region) void {
                var current: ?*Region = self;
                while (current) |region| {
                    region.idx.store(0, .release);
                    current = region.nextRegion();
                }
            }

            fn isLastAllocation(self: *Region, buf: []u8, safety: Safety) bool {
                return buf.ptr + buf.len == self.ptr + @atomicLoad(u16, &self.idx, switch (safety) {
                    .single_threaded => .unordered,
                    .thread_safe => .monotonic,
                });
            }

            fn ownsSlice(self: *Region, slice: []u8) bool {
                return sliceContainsSlice(self.memSlice(), slice);
            }

            fn alloc(ptr: *anyopaque, len: usize, _alignment: Alignment, ret_addr: usize) ?[*]u8 {
                _ = ret_addr;
                // some sanity checks:
                std.debug.assert(_alignment.toByteUnits() <= alignment.toByteUnits());
                const self: *Region = @ptrCast(@alignCast(ptr));
                std.debug.assert(len <= self.len);
                // iterate through each region to find available space
                var resolved: *Region = self;
                var offset: u16 = @intCast(_alignment.forward(resolved.idx));
                var remaining_space: u16 = resolved.owner.opts.region_size - offset;
                while (remaining_space < len) {
                    resolved = resolved.nextRegion(.single_threaded) orelse
                        resolved.extend(.single_threaded) orelse
                        return null;
                    offset = @intCast(_alignment.forward(resolved.idx));
                    remaining_space = resolved.owner.opts.region_size - offset;
                }
                resolved.idx = offset + len;
                return resolved.ptr + offset;
            }

            fn resize(ptr: *anyopaque, memory: []u8, _alignment: Alignment, new_len: usize, ret_addr: usize) bool {
                _ = _alignment;
                _ = ret_addr;

                const self: *Region = @ptrCast(@alignCast(ptr));
                std.debug.assert(new_len <= self.len);

                var resolved: *Region = self;
                while (!resolved.ownsSlice(memory)) {
                    resolved = resolved.nextRegion() orelse
                        std.debug.panic("Attempted to resize memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
                }
                if (!resolved.isLastAllocation(memory, .single_threaded)) {
                    return new_len <= memory.len;
                }

                if (new_len <= memory.len) {
                    const sub: usize = memory.len - new_len;
                    resolved.idx -= @intCast(sub);
                    return true;
                }

                const add: usize = new_len - memory.len;
                if (add + resolved.idx > resolved.owner.opts.region_size) {
                    // we can't resize into another region because regions aren't guaranteed to be contiguous
                    return false;
                }

                resolved.idx += @intCast(add);
                return true;
            }

            fn remap(ptr: *anyopaque, memory: []u8, _alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
                return if (remap(ptr, memory, _alignment, new_len, ret_addr)) memory.ptr else null;
            }

            fn free(ptr: *anyopaque, memory: []u8, _alignment: Alignment, ret_addr: usize) void {
                _ = _alignment;
                _ = ret_addr;

                const self: *Region = @ptrCast(@alignCast(ptr));
                var resolved: *Region = self;
                while (!resolved.ownsSlice(memory)) {
                    resolved = resolved.nextRegion() orelse
                        std.debug.panic("Attempted to free memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
                }
                if (resolved.isLastAllocation(memory, .single_threaded)) {
                    resolved.idx -= memory.len;
                }
            }

            fn threadSafeAlloc(ptr: *anyopaque, len: usize, _alignment: Alignment, ret_addr: usize) ?[*]u8 {
                _ = ret_addr;
                std.debug.assert(_alignment.toByteUnits() <= alignment.toByteUnits());
                const self: *Region = @ptrCast(@alignCast(ptr));
                std.debug.assert(len <= self.len);

                var current: *Region = self;
                var idx: u16 = @atomicLoad(u16, &current.idx, .monotonic);
                var offset: usize = _alignment.forward(idx);
                var new_idx: usize = offset + idx;
                while (true) {
                    while (new_idx > current.len) : ({
                        idx = @atomicLoad(u16, &current.idx, .monotonic);
                        offset = _alignment.forward(idx);
                        new_idx = offset + idx;
                    }) {
                        const next: *Region = current.nextRegion(.thread_safe) orelse
                            current.extend(.thread_safe) orelse
                            return null; // we're outta regions
                        current = next;
                    }
                    if (@cmpxchgWeak(u16, &current.idx, idx, new_idx, .acquire, .monotonic)) |actual| {
                        // another thread beat us here
                        idx = actual;
                        offset = _alignment.forward(idx);
                        new_idx = offset + idx;
                        continue;
                    }
                    return current.ptr + new_idx;
                }
            }

            fn threadSafeResize(ptr: *anyopaque, memory: []u8, _alignment: Alignment, new_len: usize, ret_addr: usize) bool {
                _ = _alignment;
                _ = ret_addr;

                const self: *Region = @ptrCast(@alignCast(ptr));
                std.debug.assert(new_len <= self.len);

                var resolved: *Region = self;
                while (!resolved.ownsSlice(memory)) {
                    resolved = resolved.nextRegion() orelse
                        std.debug.panic("Attempted to resize memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
                }
                // OPTIMIZE : maybe we can also have old_idx as an out-param?
                if (!resolved.isLastAllocation(memory, .thread_safe)) {
                    return new_len <= memory.len;
                }

                if (new_len <= memory.len) {
                    const sub: usize = memory.len - new_len;
                    const old_idx: u16 = @atomicLoad(u16, &resolved.idx, .monotonic);
                    const new_idx: u16 = @intCast(old_idx - sub);
                    _ = @cmpxchgStrong(u16, &resolved.idx, old_idx, new_idx, .release, .monotonic);
                    // shrinking should always succeed
                    return true;
                }

                const add: usize = new_len - memory.len;
                const old_idx: u16 = @atomicLoad(u16, &resolved.idx, .monotonic);
                const new_idx: u16 = @intCast(add + old_idx);
                if (new_idx < resolved.len) {
                    return @cmpxchgStrong(u16, &resolved.idx, old_idx, new_idx, .release, .monotonic) == null;
                }
                return false;
            }

            fn threadSafeRemap(ptr: *anyopaque, memory: []u8, _alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
                return if (threadSafeResize(ptr, memory, _alignment, new_len, ret_addr)) memory.ptr else null;
            }

            fn threadSafeFree(ptr: *anyopaque, memory: []u8, _alignment: Alignment, ret_addr: usize) void {
                _ = _alignment;
                _ = ret_addr;

                const self: *Region = @ptrCast(@alignCast(ptr));
                var resolved: *Region = self;
                while (!resolved.ownsSlice(memory)) {
                    resolved = resolved.nextRegion() orelse
                        std.debug.panic("Attempted to free memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
                }
                // OPTIMIZE : maybe we can also have old_idx as an out-param?
                if (!resolved.isLastAllocation(memory, .thread_safe)) {
                    // cannot "free" anything that's not the latest allocation
                    return;
                }
                const old_idx: u16 = @atomicLoad(u16, &self.idx, .monotonic);
                const new_idx: u16 = old_idx - @as(u16, @intCast(memory.len));
                _ = @cmpxchgStrong(u16, &self.idx, old_idx, new_idx, .release, .monotonic);
            }
        };
    };
}

comptime {
    _ = string.Casing;
    _ = string.DateTimeFormat;
    _ = cli;
    _ = minefield;
    _ = Uuid;
    _ = Managed(void);
    _ = MemCache;
    _ = InternedByteArray;
}

const std = @import("std");
const testing = std.testing;
const mem = std.mem;
const Allocator = mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const FixedBufferAllocator = std.heap.FixedBufferAllocator;
const ArrayList = std.ArrayList;
const ArrayListAligned = std.array_list.Aligned;
const Alignment = mem.Alignment;
const SinglyLinkedList = std.SinglyLinkedList;
const Atomic = std.atomic.Value;
