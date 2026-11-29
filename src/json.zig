const std = @import("std");

/// Minimal JSON object writer. Hand-rolled on purpose: the output format is
/// part of the evidence contract, so it must be stable and not depend on a
/// serializer's opinion about field order or escaping.
pub const Out = struct {
    alloc: std.mem.Allocator,
    buf: std.Io.Writer.Allocating,

    pub fn init(alloc: std.mem.Allocator) Out {
        return .{ .alloc = alloc, .buf = .init(alloc) };
    }

    pub fn deinit(self: *Out) void {
        self.buf.deinit();
    }

    pub fn bytes(self: *Out) []const u8 {
        return self.buf.written();
    }

    pub fn raw(self: *Out, s: []const u8) !void {
        try self.buf.writer.writeAll(s);
    }

    pub fn print(self: *Out, comptime fmt: []const u8, args: anytype) !void {
        try self.buf.writer.print(fmt, args);
    }

    /// JSON string literal with escaping.
    pub fn str(self: *Out, s: []const u8) !void {
        try self.buf.writer.writeByte('"');
        for (s) |c| {
            switch (c) {
                '"' => try self.buf.writer.writeAll("\\\""),
                '\\' => try self.buf.writer.writeAll("\\\\"),
                '\n' => try self.buf.writer.writeAll("\\n"),
                '\r' => try self.buf.writer.writeAll("\\r"),
                '\t' => try self.buf.writer.writeAll("\\t"),
                0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try self.buf.writer.print("\\u{x:0>4}", .{c}),
                else => try self.buf.writer.writeByte(c),
            }
        }
        try self.buf.writer.writeByte('"');
    }

    /// `"key": ` (caller writes the value)
    pub fn key(self: *Out, k: []const u8) !void {
        try self.str(k);
        try self.buf.writer.writeAll(": ");
    }

    pub fn kvStr(self: *Out, k: []const u8, v: []const u8) !void {
        try self.key(k);
        try self.str(v);
    }

    pub fn kvInt(self: *Out, k: []const u8, v: anytype) !void {
        try self.key(k);
        try self.buf.writer.print("{d}", .{v});
    }

    pub fn kvBool(self: *Out, k: []const u8, v: bool) !void {
        try self.key(k);
        try self.buf.writer.writeAll(if (v) "true" else "false");
    }

    pub fn kvNullableInt(self: *Out, k: []const u8, v: ?u64) !void {
        try self.key(k);
        if (v) |x| try self.buf.writer.print("{d}", .{x}) else try self.buf.writer.writeAll("null");
    }

    pub fn kvNullableStr(self: *Out, k: []const u8, v: ?[]const u8) !void {
        try self.key(k);
        if (v) |x| try self.str(x) else try self.buf.writer.writeAll("null");
    }

    /// Comma handling for arrays/objects of scalars.
    pub fn comma(self: *Out, first: *bool) !void {
        if (!first.*) try self.buf.writer.writeByte(',');
        first.* = false;
    }
};

test "json escapes" {
    var o = Out.init(std.testing.allocator);
    defer o.deinit();
    try o.str("a\"b\\c\n");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\"", o.bytes());
}
