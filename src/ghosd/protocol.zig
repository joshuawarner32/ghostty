//! Protocol for ghosd <-> ghostty client communication.
//!
//! Framing format: 4-byte big-endian length prefix + message type (1 byte) + payload
//!
//! Message types:
//!   - 0x01: Output - PTY output data to display (server -> client)
//!   - 0x02: Input - User input to send to PTY (client -> server)
//!   - 0x03: Resize - Terminal size change (client -> server, or server -> client for initial size)
//!   - 0x04: Ping - Keepalive (client -> server)
//!   - 0x05: Pong - Response to ping (server -> client)
//!   - 0x06: SessionEnded - Remote shell exited, client should close pane (server -> client)

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Message types in the ghosd protocol
pub const MessageType = enum(u8) {
    /// PTY output data (server -> client). Payload: raw bytes from PTY.
    output = 0x01,

    /// User input to send to PTY (client -> server). Payload: raw bytes (keyboard input, etc).
    input = 0x02,

    /// Terminal resize (client -> server or server -> client).
    /// Payload: 4 bytes - 2 bytes big-endian rows, 2 bytes big-endian cols.
    resize = 0x03,

    /// Ping for keepalive/connection check. No payload.
    ping = 0x04,

    /// Pong response to ping. No payload.
    pong = 0x05,

    /// Session ended - remote shell exited (server -> client). No payload.
    /// Ghostty client should close the pane/window when receiving this.
    session_ended = 0x06,
};

/// Protocol version for future compatibility. Sent as first message from server.
pub const PROTOCOL_VERSION: u8 = 1;

/// Maximum message payload size (1MB) to prevent memory exhaustion
pub const MAX_PAYLOAD_SIZE: u32 = 1024 * 1024;

/// Header size: 4 bytes length + 1 byte type = 5 bytes
pub const HEADER_SIZE: usize = 5;

/// Encode a message into a buffer. Returns the number of bytes written.
/// Caller must ensure buffer has at least HEADER_SIZE + payload.len bytes.
pub fn encodeMessage(buffer: []u8, msg_type: MessageType, payload: []const u8) !usize {
    if (payload.len > MAX_PAYLOAD_SIZE) return error.PayloadTooLarge;
    if (buffer.len < HEADER_SIZE + payload.len) return error.BufferTooSmall;

    // Length: 4 bytes big-endian (total message size including type byte)
    const total_len: u32 = @intCast(1 + payload.len);
    buffer[0] = @intCast((total_len >> 24) & 0xff);
    buffer[1] = @intCast((total_len >> 16) & 0xff);
    buffer[2] = @intCast((total_len >> 8) & 0xff);
    buffer[3] = @intCast(total_len & 0xff);

    // Type: 1 byte
    buffer[4] = @intFromEnum(msg_type);

    // Payload
    if (payload.len > 0) {
        @memcpy(buffer[5..][0..payload.len], payload);
    }

    return HEADER_SIZE + payload.len;
}

/// Decode message header from buffer. Returns message type and payload length.
/// Buffer must have at least HEADER_SIZE bytes.
pub fn decodeHeader(buffer: []const u8) !struct { msg_type: MessageType, payload_len: u32 } {
    if (buffer.len < HEADER_SIZE) return error.IncompleteHeader;

    const total_len = (@as(u32, buffer[0]) << 24) |
        (@as(u32, buffer[1]) << 16) |
        (@as(u32, buffer[2]) << 8) |
        @as(u32, buffer[3]);

    if (total_len < 1) return error.InvalidLength; // Must have at least type byte
    if (total_len > MAX_PAYLOAD_SIZE + 1) return error.PayloadTooLarge;

    const msg_type: MessageType = @enumFromInt(buffer[4]);
    const payload_len = total_len - 1; // Subtract type byte

    return .{
        .msg_type = msg_type,
        .payload_len = payload_len,
    };
}

/// Decode resize payload: 4 bytes -> rows (u16 BE), cols (u16 BE)
pub fn decodeResizePayload(payload: []const u8) !struct { rows: u16, cols: u16 } {
    if (payload.len < 4) return error.IncompleteResizePayload;

    const rows = (@as(u16, payload[0]) << 8) | @as(u16, payload[1]);
    const cols = (@as(u16, payload[2]) << 8) | @as(u16, payload[3]);

    return .{ .rows = rows, .cols = cols };
}

/// Encode resize payload: rows and cols as 4 bytes big-endian
pub fn encodeResizePayload(buffer: []u8, rows: u16, cols: u16) ![]const u8 {
    if (buffer.len < 4) return error.BufferTooSmall;

    buffer[0] = @intCast((rows >> 8) & 0xff);
    buffer[1] = @intCast(rows & 0xff);
    buffer[2] = @intCast((cols >> 8) & 0xff);
    buffer[3] = @intCast(cols & 0xff);

    return buffer[0..4];
}

/// Calculate total encoded message size for a given payload length
pub fn encodedSize(payload_len: usize) usize {
    return HEADER_SIZE + payload_len;
}

test "protocol encode/decode" {
    var buffer: [256]u8 = undefined;

    // Test output message
    const payload = "hello";
    const encoded_len = try encodeMessage(&buffer, .output, payload);
    try std.testing.expect(encoded_len == HEADER_SIZE + payload.len);

    const header = try decodeHeader(buffer[0..HEADER_SIZE]);
    try std.testing.expect(header.msg_type == .output);
    try std.testing.expect(header.payload_len == payload.len);
    try std.testing.expectEqualStrings(payload, buffer[HEADER_SIZE..][0..payload.len]);

    // Test resize message
    const resize_payload = try encodeResizePayload(&buffer, 24, 80);
    const resize_encoded = try encodeMessage(&buffer, .resize, resize_payload);
    try std.testing.expect(resize_encoded == HEADER_SIZE + 4);

    const resize_header = try decodeHeader(buffer[0..HEADER_SIZE]);
    try std.testing.expect(resize_header.msg_type == .resize);
    try std.testing.expect(resize_header.payload_len == 4);

    const decoded_resize = try decodeResizePayload(buffer[HEADER_SIZE..][0..4]);
    try std.testing.expect(decoded_resize.rows == 24);
    try std.testing.expect(decoded_resize.cols == 80);
}
