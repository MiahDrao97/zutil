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
        /// Determine the region shift so we can use bit-shifting to determine which region holds an arbitrary position in the mother ship's bytes
        region_shift: std.math.Log2Int(u32),
        /// Holds configuration such as how many regions there are and how large each region is
        opts: Opts,

        const MotherShipSelf = @This();

        const undefined_region_ptr: *Region(alignment) = @ptrFromInt(Alignment.of(Region(alignment)).forward(0xDEADBEEF));

        /// Initialize the full buffer and regions.
        /// The memory location of the mother ship should be pinned at this point and should never move because every region points back to the mother ship.
        pub fn init(self: *MotherShipSelf, gpa: Allocator, opts: Opts) Allocator.Error!void {
            assert(opts.region_size > 0);
            assert(opts.region_count > 0);
            assert(std.math.isPowerOfTwo(opts.region_size));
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
                .chain_len = .zero,
                .state = .inactive,
                .idx = 0,
                .opts = .{},
            };

            self.* = .{
                .bytes = bytes.ptr,
                .regions = regions.ptr,
                .free_list = .{ .first = &regions[0].node },
                .lock = .unlocked,
                .region_shift = opts.regionShift(),
                .opts = opts,
            };
        }

        pub fn deinit(self: *MotherShipSelf, gpa: Allocator) void {
            const slice: []align(alignment.toByteUnits()) u8 = self.bytes[0..self.opts.totalSize()];
            gpa.free(slice);
            gpa.free(self.regions[0..self.opts.region_count]);
        }

        /// Claim a region: This operation is always thread safe.
        pub fn claimRegion(self: *MotherShipSelf, opts: RegionOpts) ?*Region(alignment) {
            while (!self.lock.tryLock()) {}
            defer self.lock.unlock();

            if (self.claimRegionLocked(opts, .head)) |new| {
                switch (new.opts.packing_strategy) {
                    .last_region => |*hint| hint.* = new,
                    .first_open => |*f| f.hint = new,
                    .compact_limited => |*c| c.hint = new,
                    .compact => {},
                }
                return new;
            }
            return null;
        }

        /// Reclaims the entire chain into the free list.
        /// All memory created by that region chain is assumed to be invalid.
        /// `safety` only configures the region safety if multiple threads share this region.
        pub fn reclaimRegion(self: *MotherShipSelf, region: *Region(alignment)) void {
            var current: ?*Region(alignment) = region;
            var tail: *Region(alignment) = undefined_region_ptr; // guaranteed assignment because we'll iterate through the loop at least once
            while (current) |r| {
                // assume thread-safe is necessary; this is practically neglible since reclaims are a cold path
                @atomicStore(u32, &r.idx, 0, .release);
                @atomicStore(State, &r.state, .inactive, .release);
                @atomicStore(ChainLength, &r.chain_len, .zero, .release);
                if (comptime builtin.mode.runtimeSafety()) {
                    // poison the region on safe builds
                    @memset(r.buffer(), 0xAA);
                }
                r.opts.packing_strategy = .compact;
                tail = r;
                current = r.nextRegion();
            }

            while (!self.lock.tryLock()) {}
            defer self.lock.unlock();

            // insert this chain at the front: `region` is our head
            tail.node.next = self.free_list.first;
            self.free_list.first = &region.node;
        }

        fn claimRegionLocked(self: *MotherShipSelf, region_opts: RegionOpts, state: State) ?*Region(alignment) {
            assert(self.lock == .locked);

            if (self.free_list.popFirst()) |free| {
                free.next = null; // dissociate this from other free regions
                const new_region: *Region(alignment) = @alignCast(@fieldParentPtr("node", free));
                // Leave hints undefined...
                // They will be assigned on the head region, but we don't know the context of who's calling this method.
                new_region.opts = .{
                    .safety = region_opts.safety,
                    .packing_strategy = switch (region_opts.packing_strategy) {
                        .last_region => .{ .last_region = undefined_region_ptr },
                        .first_open => |threshold| .{
                            .first_open = .{ .threshold = threshold, .hint = undefined_region_ptr },
                        },
                        .compact => .compact,
                        .compact_limited => |limit| .{
                            .compact_limited = .{ .lookback = limit, .hint = undefined_region_ptr },
                        },
                    },
                };
                new_region.state = state;
                return new_region;
            }
            return null;
        }

        fn extendRegion(self: *MotherShipSelf, region: *Region(alignment)) ?*Region(alignment) {
            while (!self.lock.tryLock()) {}
            defer self.lock.unlock();

            // another thread may have extended this region while we waited
            if (region.nextRegion()) |next| {
                // don't assert state because other thread(s) may have started working on this region
                return next;
            }

            assert(region.node.next == null); // we should always be at the end of the chain before extending
            const region_opts: RegionOpts = .{
                .safety = region.opts.safety,
                .packing_strategy = switch (region.opts.packing_strategy) {
                    .last_region => .last_region,
                    .first_open => |f| .{ .first_open = f.threshold },
                    .compact => .compact,
                    .compact_limited => |limited| .{ .compact_limited = limited.lookback },
                },
            };
            if (self.claimRegionLocked(region_opts, .vassal)) |new| {
                assert(new.node.next == null); // new regions should always be isolated nodes
                assert(new.idx == 0);
                switch (region.opts.safety) {
                    .single_threaded => region.node.next = &new.node,
                    .thread_safe => @atomicStore(?*SinglyLinkedList.Node, &region.node.next, &new.node, .release),
                }
                return new;
            }
            return null;
        }

        /// Determine which region owns this pointer by address
        fn regionOf(self: *const MotherShipSelf, ptr: [*]const u8) ?*Region(alignment) {
            const base: usize = @intFromPtr(self.bytes);
            const addr: usize = @intFromPtr(ptr);
            if (addr < base or addr - base >= self.opts.totalSize()) return null;
            return &self.regions[(addr - base) >> self.region_shift];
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
        /// How far in our buffer we've written (aligned to cache line because this is a hot field)
        idx: u32 align(std.atomic.cache_line),
        /// Tethering point for region chaining (either to other regions or the free list)
        node: SinglyLinkedList.Node,
        /// A pointer to the mothership, if we need to extend this region
        mother_ship: *MotherShip(alignment),
        /// The pointer to our segment in the buffer (do not modify)
        ptr: [*]align(alignment.toByteUnits()) u8,
        /// How long the buffer is (do not modify)
        len: u32,
        /// Length of the chain - only the head should have this set (if zero, we're dealing with an inactive region or a vassal region)
        chain_len: ChainLength,
        /// State of the region
        state: State,
        /// Options on how the region should behave
        opts: Configuration,

        // OPTIMIZE : use memory packing strategy to configure iteration behavior (if we wanna compact versus always move forward)
        // .compact (scan from the head) and .last_region (always append) are the two ends of the spectrum.
        // A cheap middle ground is a first_open hint.
        // Start the scan at a hint pointer, and advance it past a region once its remaining space falls under a threshold such as region_size / 8.
        // That gets most of the compaction benefit with amortized O(1) allocation.
        // A bounded lookback (check the last K regions) is another option.
        // Whichever we pick, the hint belongs only in the head, so we don't pay 16 bytes in the strategy union per region.
        // In thread-safe mode, make it an atomic pointer.
        // A racy, slightly stale hint is harmless as long as the scan can move forward from it.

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

        /// Choose `.single_threaded` if you anticipate a region chain belonging to a single thread.
        /// Otherwise, `.thread_safe` can handle multiple threads sharing the same region chain.
        pub fn allocator(self: *RegionSelf) Allocator {
            return .{
                .ptr = self,
                .vtable = switch (self.opts.safety) {
                    .single_threaded => &vtable,
                    .thread_safe => &thread_safe_vtable,
                },
            };
        }

        /// Free this chain
        pub fn freeChain(self: *RegionSelf) void {
            self.mother_ship.reclaimRegion(self);
        }

        /// Updates the hint on `head` if successfully extended
        fn extend(self: *RegionSelf, head: *RegionSelf) ?*RegionSelf {
            if (head.mother_ship.extendRegion(self)) |new| {
                switch (head.opts.safety) {
                    .single_threaded => head.chain_len = head.chain_len.increment(),
                    .thread_safe => {
                        const chain_len: *std.atomic.Value(u32) = @ptrCast(&head.chain_len);
                        _ = chain_len.fetchAdd(1, .release);
                    },
                }
                // modify hints if applicable...
                // FIXME : probably need CAS loop on .thread_safe
                switch (head.opts.packing_strategy) {
                    .last_region => |*hint| switch (head.opts.safety) {
                        .single_threaded => hint.* = new,
                        .thread_safe => @atomicStore(*RegionSelf, hint, new, .release),
                    },
                    .first_open => |*f| {
                        var region: *RegionSelf = switch (head.opts.safety) {
                            .single_threaded => f.hint,
                            .thread_safe => @atomicLoad(*RegionSelf, &f.hint, .monotonic),
                        };
                        var space_remaining: u32 = region.len - region.idx;
                        while (space_remaining < f.threshold) : (space_remaining = region.len - region.idx) {
                            region = region.nextRegion() orelse panic(
                                "Expected to find at least one region with at least {d} space left, but none were found after extending",
                                .{f.threshold},
                            );
                        }
                        switch (head.opts.safety) {
                            .single_threaded => f.hint = region,
                            .thread_safe => @atomicStore(*RegionSelf, &f.hint, region, .release),
                        }
                    },
                    .compact_limited => |*c| {
                        if (c.lookback >= @backingInt(head.chain_len)) {
                            c.hint = head;
                        } else {
                            const limit: u32 = @backingInt(head.chain_len) - c.lookback;
                            var i: u32 = 0;
                            var region: *RegionSelf = head;
                            while (i < limit) : (i += 1) region = region.nextRegion() orelse panic(
                                "Expected {d} regions according to the chain length on the head region, but only {d} were found.",
                                .{ @backingInt(head.chain_len), i + 1 },
                            );
                            switch (head.opts.safety) {
                                .single_threaded => c.hint = region,
                                .thread_safe => @atomicStore(*RegionSelf, &c.hint, region, .release),
                            }
                        }
                    },
                    .compact => {},
                }
                return new;
            }
            return null;
        }

        fn nextRegion(self: *RegionSelf) ?*RegionSelf {
            return if (@atomicLoad(?*SinglyLinkedList.Node, &self.node.next, .acquire)) |n|
                @alignCast(@fieldParentPtr("node", n))
            else
                null;
        }

        fn sliceContainsSlice(container: []const u8, slice: []const u8) bool {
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

        fn buffer(self: *RegionSelf) []align(alignment.toByteUnits()) u8 {
            return self.ptr[0..self.len];
        }

        fn ownsSlice(self: *RegionSelf, slice: []const u8) bool {
            return sliceContainsSlice(self.buffer(), slice);
        }

        /// Determine which region owns a given slice
        fn ownerOf(head: *RegionSelf, slice: []const u8) ?*RegionSelf {
            assert(slice.len > 0); // a zero-length slice at a region's end maps to the next region, which would yield false results
            if (head.chain_len.shouldIterate(head.opts.safety)) {
                var current: *RegionSelf = head;
                while (true) : (current = current.nextRegion() orelse return null) {
                    if (current.ownsSlice(slice)) return current;
                }
            }
            const region: *RegionSelf = head.mother_ship.regionOf(slice.ptr) orelse return null;
            const offset: usize = @intFromPtr(slice.ptr) - @intFromPtr(region.ptr); // region.len by construction
            return if (offset + slice.len <= region.len) region else null;
        }

        /// O(n) operation to confirm that a chain contains a target region.
        /// Recommended to check only in safe builds.
        fn chainContains(head: *RegionSelf, target: *RegionSelf) bool {
            var current: ?*RegionSelf = head;
            return while (current) |r| : (current = r.nextRegion()) {
                if (@intFromPtr(r) == @intFromPtr(target)) break true;
            } else false;
        }

        fn alloc(ptr: *anyopaque, len: usize, a: Alignment, ret_addr: usize) ?[*]u8 {
            _ = ret_addr;
            // some sanity checks:
            if (a.toByteUnits() > alignment.toByteUnits()) {
                // in theory, we can still align forward, but this can result in wasted space
                log.warn("Requested allocation of alignment {d} is greater than configured region allocator alignment {d}.", .{ a.toByteUnits(), alignment.toByteUnits() });
            }
            const head: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(head.opts.safety == .single_threaded);
            assert(head.state == .head);
            if (len > head.len) {
                log.err("Unable to fit allocation of size {d} in any region (region size is {d}).", .{ len, head.len });
                return null;
            }

            var resolved: *RegionSelf = switch (head.opts.packing_strategy) {
                .first_open => |f| f.hint,
                .last_region => |last| last,
                .compact => head,
                .compact_limited => |c| c.hint,
            };

            // iterate through each region to find available space
            var offset: u32 = mem.alignForward(u32, resolved.idx, @intCast(a.toByteUnits()));
            var remaining_space: u32 = resolved.len -| offset;
            while (remaining_space < len) {
                resolved = resolved.nextRegion() orelse
                    resolved.extend(head) orelse
                    return null;
                offset = mem.alignForward(u32, resolved.idx, @intCast(a.toByteUnits()));
                remaining_space = resolved.len -| offset;
            }

            resolved.idx = offset + @as(u32, @intCast(len));
            return resolved.ptr + offset;
        }

        fn resize(ptr: *anyopaque, memory: []u8, a: Alignment, new_len: usize, ret_addr: usize) bool {
            _ = a;
            _ = ret_addr;

            const head: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(head.opts.safety == .single_threaded);
            assert(head.state == .head);
            if (new_len > head.len) {
                log.err("Unable to fit allocation resize to new length {d} in any region (region size is {d}).", .{ new_len, head.len });
                return false;
            }

            const resolved: *RegionSelf = head.ownerOf(memory) orelse
                panic("Attempted to resize memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
            if (comptime builtin.mode.runtimeSafety()) {
                assert(head.chainContains(resolved));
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
            if (add + resolved.idx > resolved.len) {
                // we can't resize into another region because regions aren't guaranteed to be contiguous
                return false;
            }

            resolved.idx += @intCast(add);
            return true;
        }

        fn remap(ptr: *anyopaque, memory: []u8, a: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            return if (resize(ptr, memory, a, new_len, ret_addr)) memory.ptr else null;
        }

        fn free(ptr: *anyopaque, memory: []u8, a: Alignment, ret_addr: usize) void {
            _ = a;
            _ = ret_addr;

            const head: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(head.opts.safety == .single_threaded);
            assert(head.state == .head);
            const resolved: *RegionSelf = head.ownerOf(memory) orelse
                panic("Attempted to free memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
            if (comptime builtin.mode.runtimeSafety()) {
                assert(head.chainContains(resolved));
            }
            if (resolved.isLastAllocation(memory, .single_threaded)) {
                resolved.idx -= @intCast(memory.len);
            }
        }

        fn threadSafeAlloc(ptr: *anyopaque, len: usize, a: Alignment, ret_addr: usize) ?[*]u8 {
            _ = ret_addr;
            if (a.toByteUnits() > alignment.toByteUnits()) {
                // in theory, we can still align forward, but this can result in wasted space
                log.warn("Requested allocation of alignment {d} is greater than configured region allocator alignment {d}.", .{ a.toByteUnits(), alignment.toByteUnits() });
            }
            const head: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(head.opts.safety == .thread_safe);
            if (comptime builtin.mode.runtimeSafety()) {
                assert(@atomicLoad(State, &head.state, .acquire) == .head);
            }
            if (len > head.len) {
                log.err("Unable to fit allocation of size {d} in any region (region size is {d}).", .{ len, head.len });
                return null;
            }

            var resolved: *RegionSelf = switch (head.opts.packing_strategy) {
                .first_open => |*f| @atomicLoad(*RegionSelf, &f.hint, .acquire),
                .last_region => |*last| @atomicLoad(*RegionSelf, last, .acquire),
                .compact => head,
                .compact_limited => |*c| @atomicLoad(*RegionSelf, &c.hint, .acquire),
            };

            while (true) {
                var idx: u32 = @atomicLoad(u32, &resolved.idx, .monotonic);
                region_loop: while (true) {
                    const offset: u32 = mem.alignForward(u32, idx, @intCast(a.toByteUnits()));
                    const new_idx: u32 = offset + @as(u32, @intCast(len));
                    if (new_idx > resolved.len) break :region_loop; // doesn't fit; move down the chain
                    idx = @cmpxchgWeak(u32, &resolved.idx, idx, new_idx, .acquire, .monotonic) orelse
                        return resolved.ptr + offset; // success!
                }
                resolved = resolved.nextRegion() orelse
                    resolved.extend(head) orelse
                    return null; // we're outta regions
            }
        }

        fn threadSafeResize(ptr: *anyopaque, memory: []u8, a: Alignment, new_len: usize, ret_addr: usize) bool {
            _ = a;
            _ = ret_addr;

            const head: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(head.opts.safety == .thread_safe);
            if (comptime builtin.mode.runtimeSafety()) {
                assert(@atomicLoad(State, &head.state, .acquire) == .head);
            }
            if (new_len > head.len) {
                log.err("Unable to fit allocation resize to new length {d} in any region (region size is {d}).", .{ new_len, head.len });
                return false;
            }

            const resolved: *RegionSelf = head.ownerOf(memory) orelse
                panic("Attempted to resize memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
            if (comptime builtin.mode.runtimeSafety()) {
                assert(head.chainContains(resolved));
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
            if (new_idx <= resolved.len) {
                return @cmpxchgStrong(u32, &resolved.idx, current_idx, new_idx, .release, .monotonic) == null;
            }
            return false;
        }

        fn threadSafeRemap(ptr: *anyopaque, memory: []u8, a: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            return if (threadSafeResize(ptr, memory, a, new_len, ret_addr)) memory.ptr else null;
        }

        fn threadSafeFree(ptr: *anyopaque, memory: []u8, a: Alignment, ret_addr: usize) void {
            _ = a;
            _ = ret_addr;

            const head: *RegionSelf = @ptrCast(@alignCast(ptr));
            assert(head.opts.safety == .thread_safe);
            if (comptime builtin.mode.runtimeSafety()) {
                assert(@atomicLoad(State, &head.state, .acquire) == .head);
            }
            const resolved: *RegionSelf = head.ownerOf(memory) orelse
                panic("Attempted to free memory that was not owned by this region chain: {*}, len {d}", .{ memory.ptr, memory.len });
            if (comptime builtin.mode.runtimeSafety()) {
                assert(head.chainContains(resolved));
            }

            var current_idx: u32 = undefined;
            if (!resolved.isLastAllocation(memory, .{ .thread_safe = &current_idx })) {
                // cannot "free" anything that's not the latest allocation
                return;
            }
            const new_idx: u32 = current_idx - @as(u32, @intCast(memory.len));
            _ = @cmpxchgStrong(u32, &resolved.idx, current_idx, new_idx, .release, .monotonic);
        }

        const Configuration = struct {
            safety: Safety = .single_threaded,
            packing_strategy: StrategyConfiguration = .compact,
        };

        const StrategyConfiguration = union(MemoryPackingStrategy) {
            /// Pointer to the tail of the chain; once the chain extends, new allocations always go to the tail
            last_region: *Region(alignment),
            /// Once a region's free space falls below a threshold, it is no longer eligible for new allocations
            first_open: FirstOpenStrategy,
            /// compact => start at the head and find the next hole (always a O(n) scan, but this strategy is ideal for larger regions where chaining almost never happens)
            compact,
            /// start iterating at the hint pointer
            compact_limited: CompactLimitedStrategy,
        };

        const FirstOpenStrategy = struct {
            /// region we start looking at first
            hint: *Region(alignment),
            /// once below this space threshold, a region is no longer eligible for new allocations
            threshold: u32,
        };

        const CompactLimitedStrategy = struct {
            /// region we start looking at first
            hint: *Region(alignment),
            /// look back to the last X regions of the chain and begin compacting from there
            lookback: u32,
        };
    };
}

/// Only the head of a chain should have a non-zero length.
/// Zero length indicates an inactive region or a vassal region (not the head).
pub const ChainLength = enum(u32) {
    /// Indicates inactive region or vassal region
    zero = 0,
    /// When a region is first claimed, the head region is assigned chain length equal to one
    one = 1,
    _,

    pub fn increment(self: ChainLength) ChainLength {
        return @fromBackingInt(@backingInt(self) + 1);
    }

    fn shouldIterate(self: *const ChainLength, safety: Safety) bool {
        return switch (safety) {
            .single_threaded => @backingInt(self.*),
            .thread_safe => @backingInt(@atomicLoad(ChainLength, self, .acquire)),
        } < 3;
    }
};

/// Region configuration
pub const Opts = struct {
    region_count: u32,
    region_size: u32,

    fn totalSize(self: Opts) u64 {
        return @as(u64, self.region_size) * self.region_count;
    }

    fn regionShift(self: Opts) std.math.Log2Int(u32) {
        return std.math.log2_int(u32, self.region_size);
    }
};

pub const RegionOpts = struct {
    /// This is the ideal: one region chain owned by a single thread
    safety: Safety = .single_threaded,
    /// Chaining strategy (how we loop or don't loop through the chain to find the next available spot for allocation)
    packing_strategy: union(MemoryPackingStrategy) {
        /// Always allocates in the last region, resulting in O(1) time but potentially more wasted space
        last_region,
        /// Once a region's free space falls below a threshold, it is no longer eligible for new allocations
        first_open: u32,
        /// Will begin at the head and iterate through each region to see if we can fill the space with an allocation, resulting in O(n) operations
        compact,
        /// Only find a hole for the last X regions in the chain (think compact with a subset of the chain)
        compact_limited: u32,
    } = .compact,
};

/// Region safety:
/// `.single_threaded` assumes that only 1 thread has access to a region chain, which is ideal.
/// `.thread_safe` allows multiple threads to share a region chain.
pub const Safety = enum {
    single_threaded,
    thread_safe,
};

/// Used to configure chain strategy
pub const MemoryPackingStrategy = enum {
    /// Always allocates in the last region, resulting in O(1) time but potentially more wasted space
    last_region,
    /// Once a region's free space falls below a threshold, it is no longer eligible for new allocations
    first_open,
    /// Will begin at the head and iterate through each region to see if we can fill the space with an allocation, resulting in O(n) operations
    compact,
    /// Only find a hole for the last X regions in the chain (think compact with a subset of the chain)
    compact_limited,
};

const State = enum(u8) {
    inactive,
    head,
    vassal,
};

const landmine = @import("minefield.zig").set(enum { init_bytes, init_regions }, error{OutOfMemory});
const log = std.log.scoped(.region_allocator);

// TODO : More basic tests to write
// An overflow chain test: a small region size, enough allocations to span 3+ regions, then freeChain and claim all regions again. This catches bugs 1 and 3 immediately.
// An exact-fit test for resize growth and shrink.
// A multi-threaded test with several threads sharing one .thread_safe chain, run under -fsanitize-thread. This exercises bugs 2, 4 and 5.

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
        const region: *Region(.@"8") = mother_ship.claimRegion(.{}) orelse return error.NoRegionsLeft;
        defer region.freeChain();
        const gpa: Allocator = region.allocator();

        const buf: []u8 = try gpa.alloc(u8, opts.region_size);
        try testing.expectEqual(opts.region_size, region.idx); // idx will "overcommit," meaning that if it's full, it should equal the region len
        gpa.free(buf); // should succeed because it's the last allocation
        try testing.expectEqual(0, region.idx);
    }
}

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const testing = std.testing;
const Allocator = mem.Allocator;
const Alignment = mem.Alignment;
const SinglyLinkedList = std.SinglyLinkedList;
const assert = std.debug.assert;
const panic = std.debug.panic;
