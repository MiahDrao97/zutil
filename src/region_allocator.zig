//! A take on the `FixedBufferAllocator`, where we create X aligned bytes and divide them into Y regions.
//! Each region is essentially an implementation like `FixedBufferAllocator` (the mother ship does not implement `Allocator`).
//! However, when memory runs out in a region, it's able to pop a new region from the mothershipand chain allocations to the next region.
//! When a region is reclaimed, the whole chain is added back to the free list.
//! No invidual allocation is allowed to exceed the size of a region (doing so will invoke a panic).
//! All memory used is pre-allocated. No new memory will be created while a `RegionAllocator` is in use.

/// The mother ship that owns the regions and undivided buffer.
/// It's recommended to align the mothership to your max possible alignment among allocations you anticipate.
pub fn MotherShip(comptime alignment: Alignment) type {
    return struct {
        /// All bytes that are divided into regions
        bytes: [*]align(alignment.toByteUnits()) u8,
        /// All regions
        regions: [*]Region(alignment),
        /// Available regions
        free_list: SinglyLinkedList,
        /// Lock when chaining regions together or pushing/popping to/from the free list
        lock: std.atomic.Mutex,
        /// Holds configuration such as how many regions there are and how large each region is
        opts: Opts,

        const MotherShipSelf = @This();

        pub fn init(self: *MotherShipSelf, gpa: Allocator, opts: Opts) Allocator.Error!void {
            assert(opts.region_size > 0);
            assert(opts.region_count > 0);
            assert(opts.region_size % alignment.toByteUnits() == 0);

            try landmine.stepOn(.init_bytes);
            const bytes: []align(alignment.toByteUnits()) u8 = try gpa.alignedAlloc(u8, alignment, opts.totalSize());
            errdefer gpa.free(bytes);

            try landmine.stepOn(.init_regions);
            const regions: []Region(alignment) = try gpa.alloc(Region(alignment), opts.region_count);
            errdefer comptime unreachable;

            for (regions, 0..) |*r, i| r.* = .{
                .node = .{ .next = if (i + 1 < regions.len) &regions[i + 1].node else null },
                .mother_ship = self,
                .ptr = @alignCast(bytes.ptr + (i * opts.region_size)),
                .len = opts.region_size,
                .idx = 0,
                .strategy = .compact,
            };

            self.* = .{
                .bytes = bytes.ptr,
                .regions = regions.ptr,
                .free_list = .{ .first = &regions[0].node },
                .lock = .unlocked,
                .opts = opts,
            };
        }

        pub fn deinit(self: *MotherShipSelf, gpa: Allocator) void {
            const slice: []align(alignment.toByteUnits()) u8 = self.bytes[0..self.opts.totalSize()];
            gpa.free(slice);
            gpa.free(self.regions[0..self.opts.region_count]);
        }

        /// Claim a region to store values in the `ObjectPool`.
        /// This operation is always thread safe.
        pub fn claimRegion(self: *MotherShipSelf) ?*Region(alignment) {
            while (!self.lock.tryLock()) {}
            defer self.lock.unlock();
            return self.claimRegionLocked();
        }

        /// Reclaims the entire chain into the free list.
        /// All memory created by that region chain is assumed to be invalid.
        /// `safety` only configures the region safety if multiple threads share this region.
        pub fn reclaimRegion(self: *MotherShipSelf, region: *Region(alignment), safety: Safety) void {
            var current: ?*Region(alignment) = region;
            while (current) |r| {
                switch (safety) {
                    .single_threaded => r.idx = 0,
                    // hmm, there's no way to mark a region as inactive currently...
                    .thread_safe => @atomicStore(u32, &r.idx, 0, .release),
                }
                current = r.nextRegion(safety);
            }

            while (!self.lock.tryLock()) {}
            defer self.lock.unlock();

            // insert this chain at the front
            self.free_list.prepend(&region.node);
        }

        fn claimRegionLocked(self: *MotherShipSelf) ?*Region(alignment) {
            assert(self.lock == .locked);

            if (self.free_list.popFirst()) |free| {
                free.next = null; // dissociate this from other free regions
                return @fieldParentPtr("node", free);
            }
            return null;
        }

        fn extendRegion(self: *MotherShipSelf, region: *Region(alignment), safety: Safety) ?*Region(alignment) {
            while (!self.lock.tryLock()) {}
            defer self.lock.unlock();

            // another thread may have extended this region while we waited
            if (region.nextRegion(safety)) |next| {
                assert(next.node.next == null); // this should be the end of the chain
                assert(next.idx == 0);
                return next;
            }

            assert(region.node.next == null); // we should always be at the end of the chain before extending
            if (self.claimRegionLocked()) |new| {
                assert(new.node.next == null); // new regions should always be isolated nodes
                assert(new.idx == 0);
                region.node.next = &new.node; // no need for atomicity
                return new;
            }
            return null;
        }
    };
}

/// Technically, this struct is what actually implements `Allocator`.
/// No allocation is allowed to exceed a region's buffer size (doing so will invoke a panic).
/// Currently, next allocations start at the head of the chain and iterate until the next hole that can fit the alloation, resulting in O(n) time, where n is the number of regions in the chain.
/// Keep that in mind when configuring `region_size` on the mothership.
/// Chaining should be considered a cold(er) path.
pub fn Region(alignment: Alignment) type {
    return struct {
        /// Tethering point for region chaining (either to other regions or the free list)
        node: SinglyLinkedList.Node,
        /// A pointer to the mothership, if we need to extend this region
        mother_ship: *MotherShip(alignment),
        /// The pointer to our segment in the buffer (do not modify)
        ptr: [*]align(alignment.toByteUnits()) u8,
        /// How long the buffer is (do not modify)
        len: u32,
        /// How far in our buffer we've written
        idx: u32,
        /// How allocations proceed from the head of the chain
        strategy: ChainStrategy,
        // OPTIMIZE : use hint strategy to configure iteration behavior (if we wanna compact versus always move forward)

        const RegionSelf = @This();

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

        const ChainStrategy = union(HintStrategy) {
            last_region: *RegionSelf,
            compact,
        };

        /// Choose `.single_threaded` if you anticipate a region chain belonging to a single thread.
        /// Otherwise, `.thread_safe` can handle multiple threads sharing the same region chain.
        pub fn allocator(self: *RegionSelf, mode: Safety) Allocator {
            return .{
                .ptr = self,
                .vtable = switch (mode) {
                    .single_threaded => &vtable,
                    .thread_safe => &thread_safe_vtable,
                },
            };
        }

        /// Free this chain
        pub fn freeChain(self: *RegionSelf, mode: Safety) void {
            self.mother_ship.reclaimRegion(self, mode);
        }

        fn extend(self: *RegionSelf, safety: Safety) ?*RegionSelf {
            return self.mother_ship.extendRegion(self, safety);
        }

        fn nextRegion(self: *RegionSelf, safety: Safety) ?*RegionSelf {
            return if (switch (safety) {
                .single_threaded => self.node.next,
                .thread_safe => @atomicLoad(?*SinglyLinkedList.Node, &self.node.next, .acquire),
            }) |n| @fieldParentPtr("node", n) else null;
        }

        fn sliceContainsSlice(container: []u8, slice: []u8) bool {
            return @intFromPtr(slice.ptr) >= @intFromPtr(container.ptr) and
                (@intFromPtr(slice.ptr) + slice.len) <= (@intFromPtr(container.ptr) + container.len);
        }

        fn isLastAllocation(self: *RegionSelf, buf: []u8, safety: union(Safety) { single_threaded, thread_safe: *u32 }) bool {
            const current_idx: u32 = switch (safety) {
                .single_threaded => self.idx,
                .thread_safe => |out_current_idx| atomic: {
                    out_current_idx.* = @atomicLoad(u32, &self.idx, .monotonic);
                    break :atomic out_current_idx.*;
                },
            };
            return buf.ptr + buf.len == self.ptr + current_idx;
        }

        fn ownsSlice(self: *RegionSelf, slice: []u8) bool {
            return sliceContainsSlice(self.ptr[0..self.len], slice);
        }

        fn alloc(ptr: *anyopaque, len: usize, _alignment: Alignment, ret_addr: usize) ?[*]u8 {
            _ = ret_addr;
            // some sanity checks:
            assert(_alignment.toByteUnits() <= alignment.toByteUnits());
            const self: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(len <= self.len);
            var resolved: *RegionSelf = self;
            var offset: u32 = mem.alignForward(u32, resolved.idx, @intCast(_alignment.toByteUnits()));
            var remaining_space: u32 = resolved.len -| offset;
            switch (self.strategy) {
                .compact => {
                    // iterate through each region to find available space
                    while (remaining_space < len) {
                        resolved = resolved.nextRegion(.single_threaded) orelse
                            resolved.extend(.single_threaded) orelse
                            return null;
                        offset = mem.alignForward(u32, resolved.idx, @intCast(_alignment.toByteUnits()));
                        remaining_space = resolved.len -| offset;
                    }
                },
                .last_region => |last| {
                    resolved = last;
                    offset = mem.alignForward(u32, resolved.idx, @intCast(_alignment.toByteUnits()));
                    remaining_space = resolved.len -| offset;
                    if (remaining_space < len) {
                        resolved = resolved.extend(.single_threaded) orelse return null;
                        offset = 0;
                    }
                }
            }
            resolved.idx = offset + @as(u32, @intCast(len));
            return resolved.ptr + offset;
        }

        fn resize(ptr: *anyopaque, memory: []u8, _alignment: Alignment, new_len: usize, ret_addr: usize) bool {
            _ = _alignment;
            _ = ret_addr;

            const self: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(new_len <= self.len);

            var resolved: *RegionSelf = self;
            while (!resolved.ownsSlice(memory)) {
                resolved = resolved.nextRegion(.single_threaded) orelse
                    panic("Attempted to resize memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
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
            if (add + resolved.idx > resolved.mother_ship.opts.region_size) {
                // we can't resize into another region because regions aren't guaranteed to be contiguous
                return false;
            }

            resolved.idx += @intCast(add);
            return true;
        }

        fn remap(ptr: *anyopaque, memory: []u8, _alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            return if (resize(ptr, memory, _alignment, new_len, ret_addr)) memory.ptr else null;
        }

        fn free(ptr: *anyopaque, memory: []u8, _alignment: Alignment, ret_addr: usize) void {
            _ = _alignment;
            _ = ret_addr;

            const self: *RegionSelf = @ptrCast(@alignCast(ptr));
            var resolved: *RegionSelf = self;
            while (!resolved.ownsSlice(memory)) {
                resolved = resolved.nextRegion(.single_threaded) orelse
                    panic("Attempted to free memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
            }
            if (resolved.isLastAllocation(memory, .single_threaded)) {
                resolved.idx -= @intCast(memory.len);
            }
        }

        fn threadSafeAlloc(ptr: *anyopaque, len: usize, _alignment: Alignment, ret_addr: usize) ?[*]u8 {
            _ = ret_addr;
            assert(_alignment.toByteUnits() <= alignment.toByteUnits());
            const self: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(len <= self.len);

            var current: *RegionSelf = self;
            var idx: u32 = @atomicLoad(u32, &current.idx, .monotonic);
            var offset: u32 = mem.alignForward(u32, idx, @intCast(_alignment.toByteUnits()));
            var new_idx: u32 = offset + idx;
            while (true) {
                while (new_idx > current.len) : ({
                    idx = @atomicLoad(u32, &current.idx, .monotonic);
                    offset = mem.alignForward(u32, idx, @intCast(_alignment.toByteUnits()));
                    new_idx = offset + idx;
                }) {
                    const next: *RegionSelf = current.nextRegion(.thread_safe) orelse
                        current.extend(.thread_safe) orelse
                        return null; // we're outta regions
                    current = next;
                }
                if (@cmpxchgWeak(u32, &current.idx, idx, new_idx, .acquire, .monotonic)) |actual| {
                    // another thread beat us here
                    idx = actual;
                    offset = mem.alignForward(u32, idx, @intCast(_alignment.toByteUnits()));
                    new_idx = offset + idx;
                    continue;
                }
                return current.ptr + new_idx;
            }
        }

        fn threadSafeResize(ptr: *anyopaque, memory: []u8, _alignment: Alignment, new_len: usize, ret_addr: usize) bool {
            _ = _alignment;
            _ = ret_addr;

            const self: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(new_len <= self.len);

            var resolved: *RegionSelf = self;
            while (!resolved.ownsSlice(memory)) {
                resolved = resolved.nextRegion(.thread_safe) orelse
                    panic("Attempted to resize memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
            }

            var current_idx: u32 = undefined;
            if (!resolved.isLastAllocation(memory, .{ .thread_safe = &current_idx })) {
                return new_len <= memory.len;
            }

            if (new_len <= memory.len) {
                const sub: usize = memory.len - new_len;
                const new_idx: u32 = @intCast(current_idx - sub);
                _ = @cmpxchgStrong(u32, &resolved.idx, current_idx, new_idx, .release, .monotonic);
                // shrinking should always succeed
                return true;
            }

            const add: usize = new_len - memory.len;
            const new_idx: u32 = @intCast(add + current_idx);
            if (new_idx < resolved.len) {
                return @cmpxchgStrong(u32, &resolved.idx, current_idx, new_idx, .release, .monotonic) == null;
            }
            return false;
        }

        fn threadSafeRemap(ptr: *anyopaque, memory: []u8, _alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            return if (threadSafeResize(ptr, memory, _alignment, new_len, ret_addr)) memory.ptr else null;
        }

        fn threadSafeFree(ptr: *anyopaque, memory: []u8, _alignment: Alignment, ret_addr: usize) void {
            _ = _alignment;
            _ = ret_addr;

            const self: *RegionSelf = @ptrCast(@alignCast(ptr));
            var resolved: *RegionSelf = self;
            while (!resolved.ownsSlice(memory)) {
                resolved = resolved.nextRegion(.thread_safe) orelse
                    panic("Attempted to free memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
            }

            var current_idx: u32 = undefined;
            if (!resolved.isLastAllocation(memory, .{ .thread_safe = &current_idx })) {
                // cannot "free" anything that's not the latest allocation
                return;
            }
            const new_idx: u32 = current_idx - @as(u32, @intCast(memory.len));
            _ = @cmpxchgStrong(u32, &self.idx, current_idx, new_idx, .release, .monotonic);
        }
    };
}

/// Region configuration
pub const Opts = struct {
    region_count: u32,
    region_size: u32,

    fn totalSize(self: Opts) u64 {
        return self.region_size * self.region_count;
    }
};

/// Region safety:
/// `.single_threaded` assumes that only 1 thread has access to a region chain, which is ideal.
/// `.thread_safe` allows multiple threads to share a region chain.
pub const Safety = enum {
    single_threaded,
    thread_safe,
};

/// Used to configure chain strategy
pub const HintStrategy = enum {
    /// Always allocates in the last region, resulting in O(1) time but potentially more wasted space
    last_region,
    /// Will begin at the head and iterate through each region to see if we can fill the space with an allocation, resulting in O(n) operations
    compact,
};

const landmine = @import("minefield.zig").set(enum { init_bytes, init_regions }, error{OutOfMemory});

test "MotherShip init" {
    const opts: Opts = .{ .region_size = 256, .region_count = 4 };
    var mother_ship: MotherShip(.@"8") = undefined;

    landmine.detonateOn(.init_bytes, error.OutOfMemory);
    try testing.expectError(error.OutOfMemory, mother_ship.init(testing.allocator, opts));
    landmine.reset();

    landmine.detonateOn(.init_regions, error.OutOfMemory);
    try testing.expectError(error.OutOfMemory, mother_ship.init(testing.allocator, opts));
    landmine.reset();

    try mother_ship.init(testing.allocator, opts);
    mother_ship.deinit(testing.allocator);
}
test "Region alloc" {
    const opts: Opts = .{ .region_size = 256, .region_count = 4 };
    var mother_ship: MotherShip(.@"8") = undefined;
    try mother_ship.init(testing.allocator, opts);
    defer mother_ship.deinit(testing.allocator);

    {
        const region: *Region(.@"8") = mother_ship.claimRegion() orelse return error.NoRegionsLeft;
        defer region.freeChain(.single_threaded);
        const gpa: Allocator = region.allocator(.single_threaded);

        const buf: []u8 = try gpa.alloc(u8, opts.region_size);
        try testing.expectEqual(opts.region_size, region.idx); // idx will "overcommit," meaning that if it's full, it should equal the region len
        gpa.free(buf); // should succeed because it's the last allocation
        try testing.expectEqual(0, region.idx);
    }
}

const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const Allocator = mem.Allocator;
const Alignment = mem.Alignment;
const SinglyLinkedList = std.SinglyLinkedList;
const assert = std.debug.assert;
const panic = std.debug.panic;
