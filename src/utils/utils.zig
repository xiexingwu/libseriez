const std = @import("std");

pub const SlotMap = @import("./SlotMap.zig").SlotMap;
pub const log = @import("./log.zig");

/// Moves pointer by a signed integer.
pub inline fn ptrAddSigned(comptime T: type, ptr: [*]T, value: isize) [*]T {
    const abs_value = @abs(value);
    return if (value >= 0) ptr + abs_value else ptr - abs_value;
}

/// Checks that `slice` contains an element pointed by `val_ptr`, returning the index
pub fn findScalarByPtr(comptime T: type, slice: []const T, val_ptr: *T) ?usize {
    const ptr_val = val_ptr[0..1];
    const ptr_slice = slice.ptr;

    if (@intFromPtr(ptr_val) < @intFromPtr(ptr_slice)) return null;
    const loc = ptr_val - ptr_slice;
    if (loc >= slice.len) return null;
    return loc;
}

/// Checks that slice contains an element by value (using std.meta.eql), returning the index
pub fn findStruct(comptime T: type, slice: []T, val: T) ?usize {
    for (slice, 0..) |item, i| {
        if (std.meta.eql(item, val)) return i;
    }
    return null;
}

/// Converts a string to an enum by name. Case-sensitive.
pub fn enumFromString(comptime T: type, string: []u8) !T {
    const t_type_info = @typeInfo(T);
    if (t_type_info != .@"enum") @compileError("expected enum argument, found " ++ @typeName(T));

    inline for (t_type_info.@"enum".fields) |field| {
        if (std.mem.eql(u8, string, field.name)) return @enumFromInt(field.value);
    } else {
        return error.InvalidEnumName;
    }
}

test {
    _ = SlotMap;
}
