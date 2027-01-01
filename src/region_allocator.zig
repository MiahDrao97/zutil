//! A take on the `FixedBufferAllocator`, where we create X aligned bytes and divide them into Y regions.
//! Each region is essentially an implementation like `FixedBufferAllocator` (the mother ship does not implement `Allocator`).
//! However, when memory runs out in a region, it's able to pop a new region from the mother ship and chain allocations to the next region.
//! When a region is reclaimed, the whole chain is added back to the free list.
//! All memory used is pre-allocated. No new memory will be created while a `RegionAllocator` is in use.
//! This allocator implementation performs faster than `ArenaAllocator` in release modes when there are lots of smaller allocations over the course of several operations
//! (specifically in safe/fast release modes but is slower in debug and (sometimes) release small).
//! Alternatively, with this allocator, you can use pointer compression with handles instead of the `Allocator` implementation,
//! which provides a 4-byte handle and avoids virtual function calls entirely.

/// The mother ship that owns the regions and undivided buffer.
/// Align the mothership to your max possible alignment among allocations you anticipate.
/// The resulting region allocators will return `error.OutOfMemory` with an error log stating that the requested alignment was bigger than configured.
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
                new.chain_len = .one;
                return new;
            }
            return null;
        }

        /// Reclaims the entire chain into the free list.
        /// All memory created by that region chain is assumed to be invalid.
        /// `safety` only configures the region safety if multiple threads share this region.
        pub fn reclaimRegion(self: *MotherShipSelf, region: *Region(alignment)) void {
            var current: ?*Region(alignment) = region;
            var tail: *Region(alignment) = undefined; // guaranteed assignment because we'll iterate through the loop at least once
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

        /// Get the value from a handle
        pub fn get(self: *const MotherShipSelf, comptime T: type, handle: Handle) *T {
            comptime assert(Alignment.of(T).compare(.lte, alignment));
            if (comptime builtin.mode.runtimeSafety()) {
                self.validateHandle(handle);
            }
            return @alignCast(mem.bytesAsValue(T, handle.buffer(T, self.bytes)));
        }

        /// Get the slice from a multi-handle
        pub fn getMulti(self: *const MotherShipSelf, comptime T: type, handle: MultiHandle(T)) []T {
            comptime assert(Alignment.of(T).compare(.lte, alignment));
            if (comptime builtin.mode.runtimeSafety()) {
                self.validateHandle(handle.offset);
            }
            return @alignCast(mem.bytesAsSlice(T, handle.buffer(self.bytes)));
        }

        fn validateHandle(self: *const MotherShipSelf, handle: Handle) void {
            if (self.regionOf(self.bytes + @backingInt(handle))) |region| switch (region.state) {
                .inactive => unreachable,
                else => {},
            } else unreachable;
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
                        .last_region => .{ .last_region = undefined },
                        .first_open => |threshold| .{
                            .first_open = .{ .threshold = threshold, .hint = undefined },
                        },
                        .compact => .compact,
                        .compact_limited => |limit| .{
                            .compact_limited = .{ .lookback = limit, .hint = undefined },
                        },
                    },
                };
                new_region.state = state;
                return new_region;
            }
            return null;
        }

        fn extendRegion(self: *MotherShipSelf, tail: *Region(alignment)) ?*Region(alignment) {
            while (!self.lock.tryLock()) {}
            defer self.lock.unlock();

            // another thread may have extended this region while we waited
            if (tail.nextRegion()) |next| {
                // don't assert state because other thread(s) may have started working on this region
                return next;
            }

            assert(tail.node.next == null); // we should always be at the end of the chain before extending
            const region_opts: RegionOpts = .{
                .safety = tail.opts.safety,
                .packing_strategy = switch (tail.opts.packing_strategy) {
                    .last_region => .last_region,
                    .first_open => |f| .{ .first_open = f.threshold },
                    .compact => .compact,
                    .compact_limited => |limited| .{ .compact_limited = limited.lookback },
                },
            };
            if (self.claimRegionLocked(region_opts, .vassal)) |new| {
                assert(new.node.next == null); // new regions should always be isolated nodes
                assert(new.idx == 0);
                switch (tail.opts.safety) {
                    .single_threaded => tail.node.next = &new.node,
                    .thread_safe => @atomicStore(?*SinglyLinkedList.Node, &tail.node.next, &new.node, .release),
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
/// If an allocation is larger than the region's size or alignment, it will always return `error.OutOfMemory`.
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

        /// Only call this method on the head of a region chain;
        /// assertions in allocator implementions ensure we're at the head of the chain.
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

        /// Use for pointer compression if you have the opportunity.
        /// We can avoid virtual function calls this way and can store pointers as handles with half the bytes.
        pub fn createHandle(self: *RegionSelf, obj: anytype) error{OutOfMemory}!Handle {
            const T = @TypeOf(obj);
            const alignment_obj: Alignment = .of(T);
            comptime assert(alignment_obj.compare(.lte, alignment));
            if (switch (self.opts.safety) {
                .single_threaded => alloc(self, @sizeOf(T), alignment_obj, @returnAddress()),
                .thread_safe => threadSafeAlloc(self, @sizeOf(T), alignment_obj, @returnAddress()),
            }) |ptr| {
                @memcpy(ptr[0..@sizeOf(T)], &mem.toBytes(obj));
                return @fromBackingInt(
                    @intCast(@intFromPtr(ptr) - @intFromPtr(self.mother_ship.bytes)),
                );
            }
            return error.OutOfMemory;
        }

        /// Use for pointer compression if you have the opportunity.
        /// We can avoid virtual function calls this way and can store pointers as handles with half the bytes.
        pub fn createMultiHandle(self: *RegionSelf, comptime T: type, slice: []const T) error{OutOfMemory}!MultiHandle(T) {
            const alignment_slice: Alignment = .of(T);
            comptime assert(alignment_slice.compare(.lte, alignment));
            const len: usize = @sizeOf(T) * slice.len;
            if (switch (self.opts.safety) {
                .single_threaded => alloc(self, len, alignment_slice, @returnAddress()),
                .thread_safe => threadSafeAlloc(self, len, alignment_slice, @returnAddress()),
            }) |ptr| {
                @memcpy(ptr[0..len], mem.sliceAsBytes(slice));
                return .{
                    .offset = @fromBackingInt(
                        @intCast(@intFromPtr(ptr) - @intFromPtr(self.mother_ship.bytes)),
                    ),
                    .len = @intCast(slice.len),
                };
            }
            return error.OutOfMemory;
        }

        /// Updates the hint on `head` if successfully extended
        fn extend(self: *RegionSelf, head: *RegionSelf) ?*RegionSelf {
            if (head.mother_ship.extendRegion(self)) |new| {
                head.noteExtended(new);
                return new;
            }
            return null;
        }

        fn noteExtended(head: *RegionSelf, new: *RegionSelf) void {
            const incremented: ChainLength = head.chain_len.increment();
            switch (head.opts.safety) {
                .single_threaded => {
                    head.chain_len = incremented;
                    switch (head.opts.packing_strategy) {
                        .compact => {},
                        .last_region => |*hint| hint.* = new,
                        .first_open => |*f| {
                            var r: *RegionSelf = f.hint;
                            while (r.len - r.idx < f.threshold) {
                                r = r.nextRegion() orelse break;
                            }
                            f.hint = r;
                        },
                        .compact_limited => |*c| if (@backingInt(incremented) > c.lookback) {
                            // hint index is max(0, len- lookback), so each extension advanced it by one
                            c.hint = c.hint.nextRegion() orelse c.hint;
                        }
                    }
                },
                .thread_safe => {
                    @atomicStore(ChainLength, &head.chain_len, incremented, .release);
                    switch (head.opts.packing_strategy) {
                        .compact => {},
                        .last_region => |*hint| @atomicStore(*RegionSelf, hint, new, .release),
                        .first_open => |*f| {
                            var r: *RegionSelf = f.hint;
                            while (r.len - @atomicLoad(u32, &r.idx, .monotonic) < f.threshold) {
                                r = r.nextRegion() orelse break;
                            }
                            @atomicStore(*RegionSelf, &f.hint, r, .release);
                        },
                        .compact_limited => |*c| if (@backingInt(incremented) > c.lookback) {
                            if (c.hint.nextRegion()) |next| {
                                // hint index is max(0, len- lookback), so each extension advanced it by one
                                @atomicStore(*RegionSelf, &c.hint, next, .release);
                            }
                        }
                    }
                },
            }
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

        fn isLastAllocation(
            self: *RegionSelf,
            buf: []const u8,
            safety: union(root.Concurrency) { single_threaded, thread_safe: *u32 },
        ) bool {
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
                log.err("Requested allocation of alignment {d} is greater than configured region allocator alignment {d}.", .{ a.toByteUnits(), alignment.toByteUnits() });
                return null;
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
                const sub: u32 = @intCast(memory.len - new_len);
                resolved.idx -= sub;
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
                log.err("Requested allocation of alignment {d} is greater than configured region allocator alignment {d}.", .{ a.toByteUnits(), alignment.toByteUnits() });
                return null;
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
                    idx = @cmpxchgWeak(u32, &resolved.idx, idx, new_idx, .monotonic, .monotonic) orelse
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
            safety: root.Concurrency = .single_threaded,
            packing_strategy: StrategyConfiguration = .compact,
        };

        const StrategyConfiguration = union(MemoryPackingStrategy) {
            /// Pointer to the tail of the chain; once the chain extends, new allocations always go to the tail
            last_region: *Region(alignment),
            /// Once a region's free space falls below this threshold, it is no longer eligible for new allocations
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

    fn shouldIterate(self: *const ChainLength, safety: root.Concurrency) bool {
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
    safety: root.Concurrency = .single_threaded,
    /// Chaining strategy (how we loop or don't loop through the chain to find the next available spot for allocation)
    packing_strategy: PackingStrategyConfiguration = .compact,

    pub const PackingStrategyConfiguration = union(MemoryPackingStrategy) {
        /// Always allocates in the last region, resulting in O(1) time but potentially more wasted space
        last_region,
        /// Once a region's free space falls below this threshold, it is no longer eligible for new allocations
        first_open: u32,
        /// Will begin at the head and iterate through each region to see if we can fill the space with an allocation, resulting in O(n) operations
        compact,
        /// Only find a hole for the last X regions in the chain (think compact with a subset of the chain)
        compact_limited: u32,
    };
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

/// Internal region state
const State = enum(u8) {
    /// Region is in the mother ship's free_list
    inactive,
    /// This is the head of an active chain
    head,
    /// This is a node in an active chain but not the head
    vassal,
};

/// Use for pointer compression if the `region_count` * `region_size` can fit in a u32.
/// Represents a compressed pointer.
pub const Handle = enum(u32) {
    _,

    fn buffer(self: Handle, comptime T: type, ptr: [*]u8) []u8 {
        return ptr[@backingInt(self)..][0..@sizeOf(T)];
    }
};

/// Use for pointer compression if the `region_count` * `region_size` can fit in a u32.
/// Represents a compressed slice.
pub fn MultiHandle(comptime T: type) type {
    return struct {
        offset: Handle,
        len: u32,

        fn buffer(self: MultiHandle(T), ptr: [*]u8) []u8 {
            return ptr[@backingInt(self.offset)..][0..(self.len * @sizeOf(T))];
        }
    };
}

const landmine = @import("minefield.zig").set(enum { init_bytes, init_regions }, error{OutOfMemory});

const log = if (builtin.is_test) struct {
    var null_logger: Io.Writer.Discarding = .init(&.{});

    fn err(comptime msg: []const u8, args: anytype) void {
        if (testing.log_level == .debug) {
            std.debug.print("region_allocator [err]: " ++ msg ++ "\n", args);
        } else {
            null_logger.writer.print(msg, args) catch {};
        }
    }

    fn debug(comptime msg: []const u8, args: anytype) void {
        if (testing.log_level == .debug) {
            std.debug.print("region_allocator [debug]: " ++ msg ++ "\n", args);
        } else {
            null_logger.writer.print(msg, args) catch {};
        }
    }
} else std.log.scoped(.region_allocator);

// TODO : More basic tests to write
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
    {
        const region: *Region(.@"8") = mother_ship.claimRegion(.{}) orelse return error.NoRegionsLeft;
        defer region.freeChain();
        const gpa: Allocator = region.allocator();

        const allocation_1: []u8 = try gpa.alloc(u8, 10);
        try testing.expectEqual(10, region.idx);

        const allocation_2: []u8 = try gpa.alloc(u8, 10);
        try testing.expectEqual(20, region.idx);

        // should be no-op since allocation 1 was not the last allocation
        gpa.free(allocation_1);
        try testing.expectEqual(20, region.idx);
        gpa.free(allocation_2);
        try testing.expectEqual(10, region.idx);
        gpa.free(allocation_1);
        try testing.expectEqual(0, region.idx);
    }
    {
        const region: *Region(.@"8") = mother_ship.claimRegion(.{}) orelse return error.NoRegionsLeft;
        var should_free: bool = true;
        defer if (should_free) region.freeChain();
        const gpa: Allocator = region.allocator();

        _ = try gpa.alloc(u8, opts.region_size);
        _ = try gpa.alloc(u8, opts.region_size);
        try testing.expectEqual(2, @backingInt(region.chain_len));
        try testing.expect(region.nextRegion() != null);

        _ = try gpa.alloc(u8, opts.region_size);
        try testing.expectEqual(3, @backingInt(region.chain_len));

        _ = try gpa.alloc(u8, opts.region_size);
        try testing.expectEqual(4, @backingInt(region.chain_len));

        // okay, we've used all the regions in the mother ship now, so any allocation will return an OOM
        try testing.expectError(error.OutOfMemory, gpa.alloc(u8, 1));
        region.freeChain();
        should_free = false;
        try testing.expectEqual(4, mother_ship.free_list.len());
    }
    // negative cases...
    {
        const region: *Region(.@"8") = mother_ship.claimRegion(.{}) orelse return error.NoRegionsLeft;
        defer region.freeChain();
        const gpa: Allocator = region.allocator();

        try testing.expectError(error.OutOfMemory, gpa.alloc(u8, opts.region_size + 1));
        try testing.expectError(error.OutOfMemory, gpa.alignedAlloc(u8, .@"16", 1));
    }
}
test "region remap/resize" {
    const opts: Opts = .{ .region_size = 256, .region_count = 4 };
    var mother_ship: MotherShip(.@"8") = undefined;
    try mother_ship.init(testing.allocator, opts);
    defer mother_ship.deinit(testing.allocator);

    {
        const region: *Region(.@"8") = mother_ship.claimRegion(.{}) orelse return error.NoRegionsLeft;
        defer region.freeChain();
        const gpa: Allocator = region.allocator();

        const old_allocation: []u8 = try gpa.alloc(u8, 10);
        const to_change: []u8 = try gpa.alloc(u8, 10);
        const changed: ?[]u8 = gpa.remap(to_change, 20);
        try testing.expect(changed != null);

        // shouldn't be able to increase size of old allocation
        try testing.expect(gpa.remap(old_allocation, 12) == null);
        // can make old allocation smaller, however
        const old_allocation_changed: ?[]u8 = gpa.remap(old_allocation, 8);
        try testing.expect(old_allocation_changed != null);
    }
}
test "thread_safe" {
    const opts: Opts = .{ .region_size = 64, .region_count = 4 };
    var mother_ship: MotherShip(.@"8") = undefined;
    try mother_ship.init(testing.allocator, opts);
    defer mother_ship.deinit(testing.allocator);

    var group: Io.Group = .init;
    defer group.cancel(testing.io);

    const test_cases: []const RegionOpts.PackingStrategyConfiguration = &.{
        .compact,
        .last_region,
        .{ .compact_limited = 2 },
        .{ .first_open = 16 },
    };
    for (test_cases) |case| {
        const region: *Region(.@"8") = mother_ship.claimRegion(.{ .safety = .thread_safe, .packing_strategy = case }) orelse return error.NoRegionsLeft;
        defer region.freeChain();
        for (0..20) |i| {
            try group.concurrent(testing.io, struct {
                fn worker(io: Io, gpa: Allocator, strategy: MemoryPackingStrategy, id: usize) void {
                    // TODO : challenge specific things based on the specific configuration test case

                    // randomly sleep
                    var rand_seed: u64 = undefined;
                    io.random(@as(*[8]u8, @ptrCast(&rand_seed)));
                    var prng: std.Random.DefaultPrng = .init(rand_seed);
                    io.sleep(
                        .fromMilliseconds(prng.random().intRangeAtMost(i64, 10, 150)),
                        .awake,
                    ) catch {};

                    const memory: []u8 = gpa.alloc(u8, 14) catch {
                        log.debug("Worker {d} encountered OOM ({t})", .{ id, strategy });
                        return;
                    };
                    defer gpa.free(memory);
                    if (gpa.resize(memory, 16)) {
                        @memset(memory, 0x88);
                    } else {
                        @memset(memory, 0x77);
                    }
                    log.debug("Worker {d} complete ({t}): {x}", .{ id, strategy, memory });
                }
            }.worker, .{ testing.io, region.allocator(), case, i });
        }
        try group.await(testing.io);
    }
}
test "handle" {
    const S = struct {
        field: u32,
        other_field: [16]u8,
    };

    var mother_ship: MotherShip(.@"8") = undefined;
    try mother_ship.init(testing.allocator, .{ .region_size = 256, .region_count = 4 });
    defer mother_ship.deinit(testing.allocator);

    inline for (@typeInfo(root.Concurrency).@"enum".field_values) |e| {
        const safety: root.Concurrency = @fromBackingInt(e);
        const region: *Region(.@"8") = mother_ship.claimRegion(.{ .safety = safety }) orelse return error.NoMoreRegions;
        const to_store: S = .{ .field = 119, .other_field = @splat('A') };
        const handle: Handle = try region.createHandle(to_store);
        const s: *S = mother_ship.get(S, handle);

        try testing.expectEqual(119, s.field);
        try testing.expectEqual(@as([16]u8, @splat('A')), s.other_field);

        s.field = 120;

        const s_val: S = mother_ship.get(S, handle).*;
        try testing.expectEqual(120, s_val.field);
        try testing.expectEqual(@as([16]u8, @splat('A')), s_val.other_field);
    }
}
test "multi-handle" {
    const S = struct {
        field: u32,
        other_field: [16]u8,
    };

    var mother_ship: MotherShip(.@"8") = undefined;
    try mother_ship.init(testing.allocator, .{ .region_size = 256, .region_count = 4 });
    defer mother_ship.deinit(testing.allocator);

    inline for (@typeInfo(root.Concurrency).@"enum".field_values) |e| {
        const safety: root.Concurrency = @fromBackingInt(e);
        const region: *Region(.@"8") = mother_ship.claimRegion(.{ .safety = safety }) orelse return error.NoMoreRegions;
        const to_store: []const S = &.{
            .{ .field = 1, .other_field = @splat('A') },
            .{ .field = 2, .other_field = @splat('B') },
        };
        const handle: MultiHandle(S) = try region.createMultiHandle(S, to_store);
        try testing.expectEqual(2, handle.len);

        var esses: []S = mother_ship.getMulti(S, handle);
        try testing.expectEqual(1, esses[0].field);
        try testing.expectEqual(@as([16]u8, @splat('A')), esses[0].other_field);

        const s_2: *S = &esses[1];
        try testing.expectEqual(2, s_2.field);
        try testing.expectEqual(@as([16]u8, @splat('B')), s_2.other_field);

        s_2.field = 3;
        esses = mother_ship.getMulti(S, handle);
        try testing.expectEqual(3, esses[1].field);
    }
}

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root.zig");
const mem = std.mem;
const testing = std.testing;
const Io = std.Io;
const Allocator = mem.Allocator;
const Alignment = mem.Alignment;
const SinglyLinkedList = std.SinglyLinkedList;
const assert = std.debug.assert;
const panic = std.debug.panic;
