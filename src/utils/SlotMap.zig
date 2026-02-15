const std = @import("std");
const math = std.math;

pub fn SlotMap(comptime T: type) type {
    return struct {
        const Self = @This();

        /// The underlying data structure for the contiguous block of memory.
        slots: std.ArrayList(Slot),

        /// Index of `slots` that will be used on the next call of `insert`.
        /// free_head == slots.capacity is our primary indicator that the SlotMap is full.
        free_head: usize,

        /// The number of active slots
        size: usize,

        pub const Key = struct {
            index: usize,
            generation: usize,
        };

        const Slot = struct {
            /// Even = vacant, Odd = occupied. Does not necessarily start at 0.
            generation: usize,
            content: union(enum) {
                data: T,
                next_free: usize,
            },
        };

        /// Initialises the underlying memory to have capacity equal to exactly num elements.
        /// Initialises generation & next_free to make it easier to work with.
        pub fn initCapacity(allocator: std.mem.Allocator, num: usize) !Self {
            var slots: std.ArrayList(Slot) = try .initCapacity(allocator, num);
            slots.expandToCapacity();

            var slot_map: Self = .{
                .slots = slots,
                .free_head = 0,
                .size = 0,
            };
            slot_map.zeroSlots(0, num);
            return slot_map;
        }

        /// Deinit the underlying memory.
        pub fn deinit(slot_map: *Self, allocator: std.mem.Allocator) void {
            slot_map.slots.deinit(allocator);
        }

        pub fn insert(slot_map: *Self, allocator: std.mem.Allocator, value: T) !Key {
            if (slot_map.free_head == slot_map.slots.capacity) {
                std.debug.assert(slot_map.size == slot_map.slots.capacity);
                try slot_map.slots.ensureTotalCapacity(allocator, slot_map.size + 1);
                slot_map.slots.expandToCapacity();

                const new_slots = slot_map.slots.items[slot_map.size..];
                slot_map.zeroSlots(slot_map.free_head, new_slots.len);
            }
            return slot_map.insertAssumingCapacity(value);
        }

        fn zeroSlots(slot_map: *Self, start: usize, count: usize) void {
            for (slot_map.slots.items[start .. start + count], 0..) |*slot, i| {
                slot.* = .{
                    .generation = 0,
                    .content = .{
                        .next_free = start + i + 1,
                    },
                };
            }
        }

        pub fn insertAssumingCapacity(slot_map: *Self, value: T) Key {
            std.debug.assert(slot_map.free_head < slot_map.slots.capacity);

            const free_head = slot_map.free_head;
            // Get a ptr to the slot, and assert:
            //  this free slot is actually free and points to a free slot
            var slot = &slot_map.slots.items[free_head];
            {
                std.debug.assert(slot.generation % 2 == 0);
                std.debug.assert(slot.content == .next_free);
                const next_free = slot.content.next_free;
                if (next_free < slot_map.slots.capacity) {
                    std.debug.assert(slot_map.slots.items[next_free].generation % 2 == 0);
                }
            }
            slot_map.free_head = slot.content.next_free;

            slot.content = .{ .data = value };
            slot.generation +%= 1;
            slot_map.size += 1;

            return .{
                .index = free_head,
                .generation = slot.generation,
            };
        }

        pub fn insertBounded(slot_map: *Self, value: T) !Key {
            if (slot_map.free_head == slot_map.slots.capacity) return error.OutOfMemory;
            return slot_map.insertAssumingCapacity(value);
        }

        /// Removes a key from the slot map, returning the value at the key if the
        /// key was not previously removed.
        pub fn remove(slot_map: *Self, key: Key) ?T {
            const value_ptr = slot_map.get(key) orelse return null;
            const value = value_ptr.*;

            // Since we now own the value, we can now properly free up the slot
            const slot = &slot_map.slots.items[key.index];
            slot.generation +%= 1;
            slot.content = .{ .next_free = slot_map.free_head };
            slot_map.free_head = key.index;
            slot_map.size -= 1;

            return value;
        }

        /// Returns a reference to the value corresponding to the key if it is valid.
        pub fn get(slot_map: Self, key: Key) ?*T {
            // Check if the slot is currently invalidated
            if (key.index >= slot_map.slots.items.len) return null;
            const slot = &slot_map.slots.items[key.index];

            // Check generation
            if (slot.generation != key.generation) return null;

            // Assert the slot is not free, and that it has data
            {
                std.debug.assert(slot.generation % 2 == 1);
                std.debug.assert(slot.content == .data);
            }
            return &slot.content.data;
        }

        pub fn keyIterator(slot_map: Self) FieldIterator(Key) {
            return .{
                .index = 0,
                .end = slot_map.slots.items.len,
                .items = slot_map.slots.items,
            };
        }

        fn FieldIterator(comptime F: type) type {
            return struct {
                index: usize,
                end: usize,
                items: []Slot,

                pub fn next(iter: *@This()) ?F {
                    while (iter.index < iter.end) : (iter.index += 1) {
                        const slot = iter.items[iter.index];
                        if (slot.generation % 2 == 0) continue;

                        switch (F) {
                            Key => {
                                const index = iter.index;
                                iter.index += 1;
                                return .{
                                    .index = index,
                                    .generation = slot.generation,
                                };
                            },
                            // @TypeOf(Slot.content) => return slot.content.data,
                            else => unreachable,
                        }
                    }
                    return null;
                }

                pub fn reset(iter: *@This()) void {
                    iter.index = 0;
                }
            };
        }
    };
}

test SlotMap {
    const allocator = std.testing.allocator;
    const S = struct { x: usize };
    const s1: S = .{ .x = 1 };
    const s2: S = .{ .x = 2 };
    var map: SlotMap(S) = try .initCapacity(allocator, 1);
    defer map.deinit(allocator);

    // Basic insert/get
    const k1 = map.insertAssumingCapacity(s1);
    {
        const s1_maybe = map.get(k1);
        try std.testing.expectEqualDeep(s1, s1_maybe.?.*);
    }

    // InsertBounded should fail
    try std.testing.expectError(error.OutOfMemory, map.insertBounded(s2));
    const k2 = try map.insert(allocator, s2);
    {
        const s2_maybe = map.get(k2);
        try std.testing.expectEqualDeep(s2, s2_maybe.?.*);
    }
    try std.testing.expectEqual(map.size, 2);

    // Remove valid key, then remove/get expired key
    try std.testing.expectEqualDeep(s1, map.remove(k1).?);
    try std.testing.expect(map.remove(k1) == null);
    try std.testing.expect(map.get(k1) == null);
    try std.testing.expectEqual(map.size, 1);

    // Available space should be reusable
    const s3: S = .{ .x = 3 };
    const k3 = map.insertAssumingCapacity(s3);
    {
        const s3_maybe = map.get(k3);
        try std.testing.expectEqualDeep(s3, s3_maybe.?.*);
    }
}
