//! IMM32 composition for one explicitly managed editable HWND occurrence.
//! Native IME owns conversion and candidate UI; the caller owns preedit
//! drawing, text editing, field activation and caret geometry.
const std = @import("std");
const win32 = @import("win32-abi");
const Handle = std.os.windows.HANDLE;

/// Maximum UTF-16 code units per native composition or result string.
pub const max_units: u16 = 1024;
/// Worst-case UTF-8 bytes for the admitted UTF-16 storage.
pub const max_text_bytes: u16 = max_units * 3;
/// Maximum outstanding managed composition transactions per active field.
pub const max_transactions: u8 = 8;

/// Explicit native acquisition, composition and occurrence failures.
pub const Error = error{
    ImeFocus,
    ImeField,
    ImePending,
    ImeContext,
    ImeCaret,
    ImePlacement,
    ImeOverflow,
    ImeLimit,
    ImeRead,
    ImeEncoding,
    ImeUnsupported,
    ImeReentrant,
    ImeCancel,
    ImeOccurrence,
    ImeInvalidated,
};

/// One managed editable occurrence, unique across surfaces and displays.
pub const Field = struct { identity: u64 };
/// Ordered transaction identity within one field.
pub const Marker = struct { field: Field, serial: u64 };

/// Caller-supplied physical client-pixel caret rectangle.
pub const Caret = struct {
    x: i32,
    y: i32,
    width: u32,
    height: u32,

    fn rectangle(self: Caret) Error!win32.RECT {
        if (self.height == 0) return error.ImeCaret;
        const right = std.math.cast(i32, @as(i64, self.x) + self.width) orelse return error.ImeCaret;
        const bottom = std.math.cast(i32, @as(i64, self.y) + self.height) orelse return error.ImeCaret;
        return .{ .left = self.x, .top = self.y, .right = right, .bottom = bottom };
    }
};

/// Complete bounded Unicode text, without an implicit terminator.
pub const Text = struct {
    length: u16 = 0,
    bytes: [max_text_bytes]u8 = @splat(0),

    /// Borrow the admitted UTF-8 bytes from the caller-owned transaction.
    pub fn utf8(self: *const Text) []const u8 {
        return self.bytes[0..self.length];
    }
};

/// Current composition text and optional UTF-8 byte cursor boundary.
pub const Preedit = struct { text: Text = .{}, cursor: ?u16 = null };
/// One native start, composition update, or end occurrence.
pub const Kind = enum { start, update, end };
/// An ordered IMM32 transaction. Null update values mean unchanged/absent;
/// an empty preedit explicitly clears the old composition.
pub const Transaction = struct {
    marker: Marker,
    kind: Kind,
    preedit: ?Preedit = null,
    commit: ?Text = null,
};

const Mode = enum { active, invalidated, retiring };

/// Allocated only for an explicitly managed editable occurrence. Large text
/// lives here, not in the ordinary keyboard/pointer queue or hidden windows.
pub const Owner = struct {
    field: Field,
    caret: Caret,
    mode: Mode = .active,
    composing: bool = false,
    reading: bool = false,
    events: [max_transactions]Transaction = undefined,
    head: u8 = 0,
    count: u8 = 0,
    delivered: ?Marker = null,
    next_serial: u64 = 1,

    /// Admit caret placement before publishing the owner to the window procedure.
    pub fn init(hwnd: Handle, field: Field, caret: Caret) Error!Owner {
        if (win32.GetFocus() != hwnd) return error.ImeFocus;
        // zig-audit: acknowledge discard
        // reason: Validate geometry even when the current keyboard layout has no IME.
        _ = try caret.rectangle();
        if (selected()) {
            const context = win32.ImmGetContext(hwnd) orelse return error.ImeContext;
            defer releaseContext(hwnd, context);
            const existing = win32.ImmGetCompositionStringW(context, win32.GCS_COMPSTR, null, 0);
            if (existing > 0) return error.ImePending;
            if (existing < 0 and existing != win32.IMM_ERROR_NODATA) return error.ImeRead;
            try place(context, caret);
        }
        if (win32.GetFocus() != hwnd) return error.ImeFocus;
        return .{ .field = field, .caret = caret };
    }

    /// Update a specific active field. If no IME is selected the rectangle
    /// is retained for the next actual composition start.
    pub fn updateCaret(self: *Owner, hwnd: Handle, field: Field, caret: Caret) Error!void {
        try self.checkField(field);
        if (self.mode != .active or win32.GetFocus() != hwnd) return error.ImeFocus;
        // zig-audit: acknowledge discard
        // reason: Validate geometry even when the current keyboard layout has no IME.
        _ = try caret.rectangle();
        if (selected()) try placeForWindow(hwnd, caret);
        if (self.mode != .active or win32.GetFocus() != hwnd) return error.ImeFocus;
        self.caret = caret;
    }

    /// Explicit retirement cannot discard unread commit transactions.
    /// Cancel a still-focused composition before retiring its owner;
    /// focus loss leaves the input context's native retirement to Win32.
    pub fn retire(self: *Owner, hwnd: Handle, field: Field) Error!void {
        try self.checkField(field);
        if (self.count != 0 or self.delivered != null) return error.ImePending;
        self.mode = .retiring;
        if (self.composing and win32.GetFocus() == hwnd) {
            const context = win32.ImmGetContext(hwnd) orelse return error.ImeContext;
            defer releaseContext(hwnd, context);
            if (win32.ImmNotifyIME(context, win32.NI_COMPOSITIONSTR, win32.CPS_CANCEL, 0) == 0) return error.ImeCancel;
        }
        self.composing = false;
    }

    /// Clear unread composition transactions when the ordinary input queue
    /// faults. A caller must retire the invalidated field before resuming.
    pub fn invalidate(self: *Owner) void {
        self.mode = .invalidated;
        self.head = 0;
        self.count = 0;
        self.delivered = null;
    }

    /// Native focus or layout retirement precedes the ordinary input fact.
    /// The old input context has already lost its occurrence.
    pub fn retireOccurrence(self: *Owner) Error!?Marker {
        if (self.mode != .active) return null;
        self.mode = .invalidated;
        if (!self.composing) return null;
        self.composing = false;
        return try self.enqueue(.end, .{}, null);
    }

    /// Read composition data while the actual IMM notification is live.
    /// Return only an admitted marker for the common ordered input queue.
    pub fn receive(self: *Owner, hwnd: Handle, message: u32, flags: u32) Error!?Marker {
        if (self.mode != .active) return null;
        if (self.reading) return error.ImeReentrant;
        self.reading = true;
        defer self.reading = false;
        switch (message) {
            win32.WM_IME_STARTCOMPOSITION => {
                try placeForWindow(hwnd, self.caret);
                if (self.mode != .active) return error.ImeInvalidated;
                self.composing = true;
                return try self.enqueue(.start, .{}, null);
            },
            win32.WM_IME_ENDCOMPOSITION => {
                self.composing = false;
                return try self.enqueue(.end, .{}, null);
            },
            win32.WM_IME_COMPOSITION => return self.readComposition(hwnd, flags),
            else => return error.ImeUnsupported,
        }
    }

    fn readComposition(self: *Owner, hwnd: Handle, flags: u32) Error!?Marker {
        const has_result = flags & win32.GCS_RESULTSTR != 0;
        const has_preedit = flags & (win32.GCS_COMPSTR | win32.GCS_CURSORPOS) != 0;
        if (!has_result and !has_preedit) {
            if (flags & (win32.CS_INSERTCHAR | win32.CS_NOMOVECARET) != 0) return error.ImeUnsupported;
            if (flags != 0) return null;
            self.composing = false;
            return try self.enqueue(.update, .{}, null);
        }
        const context = win32.ImmGetContext(hwnd) orelse return error.ImeContext;
        defer releaseContext(hwnd, context);
        var storage: [max_units]u16 = undefined;
        var commit: ?Text = null;
        var preedit: ?Preedit = null;
        var composing = self.composing;
        if (has_result) {
            const count = try readString(context, win32.GCS_RESULTSTR, &storage, false);
            commit = try convert(storage[0..count]);
            preedit = .{};
            composing = false;
        }
        if (has_preedit) {
            const count = try readString(context, win32.GCS_COMPSTR, &storage, true);
            const cursor_units = win32.ImmGetCompositionStringW(context, win32.GCS_CURSORPOS, null, 0);
            const cursor: ?u16 = if (cursor_units == win32.IMM_ERROR_NODATA) null else std.math.cast(u16, cursor_units) orelse return error.ImeRead;
            preedit = try convertPreedit(storage[0..count], cursor);
            composing = count != 0;
        }
        if (self.mode != .active) return error.ImeInvalidated;
        self.composing = composing;
        return try self.enqueue(.update, preedit, commit);
    }

    fn enqueue(self: *Owner, kind: Kind, preedit: ?Preedit, commit: ?Text) Error!Marker {
        std.debug.assert(self.head < max_transactions);
        std.debug.assert(self.count <= max_transactions);
        if (self.count == max_transactions) return error.ImeOverflow;
        if (self.next_serial == std.math.maxInt(u64)) return error.ImeOverflow;
        const marker: Marker = .{ .field = self.field, .serial = self.next_serial };
        self.next_serial += 1;
        self.events[(self.head + self.count) % max_transactions] = .{ .marker = marker, .kind = kind, .preedit = preedit, .commit = commit };
        self.count += 1;
        return marker;
    }

    /// Mark the next exact queued transaction delivered when its ordinary
    /// input marker is consumed. No other transaction can supersede it.
    pub fn deliver(self: *Owner, marker: Marker) void {
        std.debug.assert(self.delivered == null);
        std.debug.assert(self.count > 0);
        std.debug.assert(std.meta.eql(self.events[self.head].marker, marker));
        self.delivered = marker;
    }

    /// Copy the delivered transaction to caller storage, or explicitly discard
    /// with null. Neither operation changes a different field or occurrence.
    pub fn take(self: *Owner, marker: Marker, destination: ?*Transaction) Error!void {
        if (self.delivered == null or !std.meta.eql(self.delivered.?, marker)) return error.ImeOccurrence;
        std.debug.assert(self.count > 0);
        std.debug.assert(std.meta.eql(self.events[self.head].marker, marker));
        if (destination) |out| out.* = self.events[self.head];
        self.delivered = null;
        self.head = (self.head + 1) % max_transactions;
        self.count -= 1;
    }

    fn checkField(self: *const Owner, field: Field) Error!void {
        if (self.field.identity != field.identity) return error.ImeField;
    }
};

/// Whether the current UI thread has selected a native input method.
pub fn selected() bool {
    return win32.ImmIsIME(win32.GetKeyboardLayout(0)) != 0;
}

fn releaseContext(hwnd: Handle, context: win32.HIMC) void {
    // zig-audit: acknowledge panic
    // reason: The exact successfully acquired context must be released on its owning window.
    if (win32.ImmReleaseContext(hwnd, context) == 0) @panic("IMM32 context retirement failed");
}

fn placeForWindow(hwnd: Handle, caret: Caret) Error!void {
    const context = win32.ImmGetContext(hwnd) orelse return error.ImeContext;
    defer releaseContext(hwnd, context);
    try place(context, caret);
}

fn place(context: win32.HIMC, caret: Caret) Error!void {
    const rect = try caret.rectangle();
    var composition: win32.COMPOSITIONFORM = .{ .dwStyle = win32.CFS_POINT, .ptCurrentPos = .{ .x = rect.left, .y = rect.top }, .rcArea = rect };
    if (win32.ImmSetCompositionWindow(context, &composition) == 0) return error.ImePlacement;
    var candidate: win32.CANDIDATEFORM = .{ .dwIndex = 0, .dwStyle = win32.CFS_EXCLUDE, .ptCurrentPos = .{ .x = rect.left, .y = rect.bottom }, .rcArea = rect };
    if (win32.ImmSetCandidateWindow(context, &candidate) == 0) return error.ImePlacement;
}

fn readString(context: win32.HIMC, index: u32, storage: *[max_units]u16, allow_absent: bool) Error!usize {
    const size = win32.ImmGetCompositionStringW(context, index, null, 0);
    if (size == win32.IMM_ERROR_NODATA and allow_absent) return 0;
    if (size < 0) return error.ImeRead;
    const bytes: u32 = @intCast(size);
    if (bytes % 2 != 0) return error.ImeEncoding;
    if (bytes > @sizeOf(@TypeOf(storage.*))) return error.ImeLimit;
    if (bytes == 0) return 0;
    if (win32.ImmGetCompositionStringW(context, index, storage, bytes) != size) return error.ImeRead;
    return bytes / 2;
}

fn convert(units: []const u16) Error!Text {
    if (units.len > max_units) return error.ImeLimit;
    if (std.mem.indexOfScalar(u16, units, 0) != null) return error.ImeEncoding;
    var text: Text = .{};
    text.length = @intCast(std.unicode.utf16LeToUtf8(&text.bytes, units) catch return error.ImeEncoding);
    return text;
}

fn convertPreedit(units: []const u16, cursor: ?u16) Error!Preedit {
    const text = try convert(units);
    var byte_cursor: ?u16 = null;
    if (cursor) |position| {
        if (position > units.len) return error.ImeEncoding;
        var iterator = std.unicode.Utf16LeIterator.init(units[0..position]);
        var bytes: u16 = 0;
        while (iterator.nextCodepoint() catch return error.ImeEncoding) |codepoint| {
            bytes += std.unicode.utf8CodepointSequenceLength(codepoint) catch return error.ImeEncoding;
        }
        std.debug.assert(bytes <= text.length);
        byte_cursor = bytes;
    }
    return .{ .text = text, .cursor = byte_cursor };
}

test "preedit UTF-16 cursor maps exactly to a UTF-8 scalar boundary" {
    const t = std.testing;
    const units = [_]u16{ 'a', 0xd83e, 0xdd89, 0x65e5 };
    const preedit = try convertPreedit(&units, 3);
    try t.expectEqualStrings("a🦉日", preedit.text.utf8());
    try t.expectEqual(@as(?u16, 5), preedit.cursor);
    try t.expectError(error.ImeEncoding, convertPreedit(&units, 2));
    try t.expectError(error.ImeEncoding, convertPreedit(&units, 5));
    try t.expectError(error.ImeEncoding, convert(&.{0xd800}));
    try t.expectError(error.ImeEncoding, convert(&.{ 'a', 0 }));
    try t.expectEqual(@as(?u16, null), (try convertPreedit(&units, null)).cursor);
    const largest: [max_units]u16 = @splat(0x65e5);
    try t.expectEqual(max_text_bytes, (try convert(&largest)).length);
    const oversized: [max_units + 1]u16 = @splat('a');
    try t.expectError(error.ImeLimit, convert(&oversized));
}

test "bounded IME events preserve exact occurrence and separate committed data" {
    const t = std.testing;
    var owner: Owner = .{ .field = .{ .identity = 1 }, .caret = .{ .x = 0, .y = 0, .width = 1, .height = 20 } };
    const start = try owner.enqueue(.start, .{}, null);
    const result = try owner.enqueue(.update, .{}, try convert(&.{0x65e5}));
    owner.deliver(start);
    var transaction: Transaction = undefined;
    try t.expectError(error.ImeOccurrence, owner.take(result, &transaction));
    try owner.take(start, &transaction);
    try t.expectEqual(Kind.start, transaction.kind);
    owner.deliver(result);
    try owner.take(result, &transaction);
    try t.expectEqualStrings("日", transaction.commit.?.utf8());
    try t.expectEqual(@as(u8, 0), owner.count);
    try t.expectError(error.ImeOccurrence, owner.take(result, null));
    for (0..max_transactions) |_| {
        // zig-audit: acknowledge discard
        // reason: Exhaust the exact transaction capacity before testing overflow.
        _ = try owner.enqueue(.update, .{}, null);
    }
    try t.expectError(error.ImeOverflow, owner.enqueue(.end, .{}, null));
    owner.invalidate();
    try t.expectEqual(@as(u8, 0), owner.count);
    try t.expectEqual(Mode.invalidated, owner.mode);
    try t.expectError(error.ImeField, owner.checkField(.{ .identity = 2 }));
}

test "caret placement uses checked physical client geometry" {
    const t = std.testing;
    const caret: Caret = .{ .x = -3, .y = 11, .width = 1, .height = 20 };
    const rect = try caret.rectangle();
    try t.expectEqual(@as(i32, -2), rect.right);
    try t.expectEqual(@as(i32, 31), rect.bottom);
    try t.expectError(error.ImeCaret, (Caret{ .x = 0, .y = 0, .width = 0, .height = 0 }).rectangle());
    try t.expectError(error.ImeCaret, (Caret{ .x = std.math.maxInt(i32), .y = 0, .width = 2, .height = 1 }).rectangle());
}
