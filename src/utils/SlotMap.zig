const std = @import("std");

pub fn SlotMap(comptime T: type) type {
    return struct {
        const Self = @This();

        /// The underlying data structure for the contiguous block of memory.
        slots: std.ArrayList(Slot),

        /// Index of `slots` that will be used on the next call of `insert`.
        /// This will be null when the SlotMap is full.
        free_head: ?usize,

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
                next_free: ?usize,
            },
        };

        /// Initialises the underlying memory to have capacity equal to exactly num elements.
        pub fn initCapacity(allocator: std.mem.Allocator, num: usize) !Self {
            return .{
                .slots = try std.ArrayList(Slot).initCapacity(allocator, num),
                .free_head = 0,
                .size = 0,
            };
        }

        /// Deinit the underlying memory.
        pub fn deinit(slot_map: *Self, allocator: std.mem.Allocator) void {
            slot_map.slots.deinit(allocator);
        }

        /// Attempt to insert a value and return the key for later retrieval.
        pub fn insertBounded(slot_map: *Self, value: T) !Key {
            const free_head = slot_map.free_head orelse return error.OutOfMemory;

            const slots = &slot_map.slots;

            var slot: *Slot = undefined;
            if (free_head >= slots.items.len) {
                slot = try slots.addOneBounded();
                // If this activates a previously invalidated slot,
                // ensure the generation is even to reflect it is free.
                slot.generation +%= slot.generation % 2;
                // set free_head
                slot_map.free_head = if (free_head == slots.capacity) null else free_head + 1;
            } else {
                slot = &slots.items[free_head];
                // Assert this free slot is free, and that it points to a free slot
                {
                    std.debug.assert(slot.generation % 2 == 0);
                    std.debug.assert(slot.content == .next_free);
                    std.debug.assert(slots.items[slot.content.next_free.?].generation % 2 == 0);
                }
                slot_map.free_head = slot.content.next_free;
            }

            slot.content = .{ .data = value };
            slot.generation +%= 1;
            slot_map.size += 1;

            return .{
                .index = free_head,
                .generation = slot.generation,
            };
        }

        /// Removes a key from the slot map, returning the value at the key if the
        /// key was not previously removed.
        pub fn remove(slot_map: *Self, key: Key) ?T {
            const value_ptr = slot_map.get(key) orelse return null;

            // Since we succesully got the value, we can now free up the slot
            const slot = &slot_map.slots.items[key.index];
            slot.generation +%= 1;
            slot.content = .{ .next_free = slot_map.free_head };
            slot_map.free_head = key.index;
            slot_map.size -= 1;

            return value_ptr.*;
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
