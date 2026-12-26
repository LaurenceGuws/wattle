//! Scoped text-input-v3 wire-v1 transaction owner. One exact object on
//! one caller-selected seat. Consumer owns all editing and field policy.
const std = @import("std");
const wire = @import("wire");
const wl = @import("protocols").wl;
const zwp = @import("protocols").zwp;
const TextInput = zwp.TextInputV3;

/// Wire-v1 text payload bound in UTF-8 bytes, excluding NUL.
pub const max_text_bytes = 4000;
/// Maximum published events retained until consumer delivery.
pub const queue_capacity = 8;
/// Exact text-input surface focus occurrence.
pub const Focus = struct { surface: wl.Surface, occurrence: u64 };
/// One enabled editable field within an exact focus occurrence.
pub const Field = struct { focus: Focus, occurrence: u64 };

fn same(a: wl.Surface, b: wl.Surface) bool {
    return a.id == b.id and a.stamp == b.stamp;
}

fn boundary(bytes: []const u8, offset: i32) bool {
    if (offset < 0 or offset > bytes.len) return false;
    const i: usize = @intCast(offset);
    return i == bytes.len or bytes[i] & 0xc0 != 0x80;
}

fn validateText(bytes: []const u8) !void {
    if (bytes.len > max_text_bytes) return error.ImeTextLimit;
    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes))
        return error.ImeTextEncoding;
}

/// Bounded UTF-8 value preserving default, null and present distinctions.
pub const Text = struct {
    kind: enum { default, null, value } = .default,
    length: u16 = 0,
    bytes: [max_text_bytes]u8 = @splat(0),

    /// Borrow the admitted text bytes without its terminator.
    pub fn utf8(t: *const Text) []const u8 {
        return t.bytes[0..t.length];
    }

    fn set(t: *Text, value: ?[]const u8) !void {
        if (value) |bytes| try validateText(bytes);
        t.* = .{};
        if (value) |bytes| {
            t.kind = .value;
            t.length = @intCast(bytes.len);
            @memcpy(t.bytes[0..bytes.len], bytes);
        } else t.kind = .null;
    }
};

/// Latest preedit value and byte cursor range; negative pair hides cursor.
pub const Preedit = struct { text: Text = .{}, begin: i32 = 0, end: i32 = 0 };
/// Double-buffered edit facts applied atomically by the consumer on done.
pub const Batch = struct {
    preedit: Preedit = .{},
    commit: Text = .{},
    before: u32 = 0,
    after: u32 = 0,
};
/// Published edit batch tagged with exact field and compositor serial.
pub const Transaction = struct { field: Field, serial: u32, matched: bool, batch: Batch };
/// Ordered focus transitions and complete edit transactions.
pub const Event = union(enum) {
    enter: Focus,
    leave: Focus,
    transaction: Transaction,

    /// Return the exact target occurrence of this delivery.
    pub fn surface(e: *const Event) wl.Surface {
        return switch (e.*) {
            .enter, .leave => |focus| focus.surface,
            .transaction => |t| t.field.focus.surface,
        };
    }
};

/// Consumer-owned NUL-terminated snapshot and UTF-8 byte offsets.
pub const Surrounding = struct { text: [:0]const u8, cursor: i32, anchor: i32 };
/// Admitted upstream wire-v1 content hint and purpose.
pub const Content = struct { hint: TextInput.ContentHint, purpose: TextInput.ContentPurpose };
/// Surface-local caret rectangle with nonnegative extent.
pub const Rectangle = struct { x: i32, y: i32, width: i32, height: i32 };
/// Complete context snapshot for enable or an admitted update.
pub const Context = struct {
    surrounding: ?Surrounding = null,
    content: ?Content = null,
    rectangle: ?Rectangle = null,
    cause: TextInput.ChangeCause = .input_method,

    fn validate(s: Context) !void {
        if (s.surrounding) |v| {
            try validateText(v.text);
            if (!boundary(v.text, v.cursor) or !boundary(v.text, v.anchor))
                return error.ImeTextBoundary;
        }
        if (s.content) |v| {
            // Wire v1 admits hints through multiline, not v2 hints.
            const bits: u32 = @bitCast(v.hint);
            if (bits & ~@as(u32, 0x3ff) != 0 or @backingInt(v.purpose) > 13)
                return error.ImeContentType;
        }
        if (s.rectangle) |v| {
            if (v.width < 0 or v.height < 0) return error.ImeRectangle;
        }
        if (@backingInt(s.cause) > 1) return error.ImeChangeCause;
    }
};

/// One text-input object, bounded pending batch and published queue.
pub fn TextInputSession(comptime client: type) type {
    return struct {
        const Self = @This();
        object: ?TextInput = null,
        focus: ?Focus = null,
        sequence: u64 = 0,
        serial: u32 = 0,
        field: ?Field = null,
        context_blocked: bool = false,
        drain: ?wl.Callback = null,
        features: packed struct(u3) { surrounding: bool = false, content: bool = false, rectangle: bool = false } = .{},
        pending: Batch = .{},
        events: [queue_capacity]Event = undefined,
        head: usize = 0,
        count: usize = 0,

        /// Manager is bound to wire v1 by caller. Seat admission is external.
        pub fn attach(
            p: *Self,
            conn: *client.Connection,
            manager: zwp.TextInputManagerV3,
            seat: wl.Seat,
            // zig-audit: acknowledge anytype
            // reason: Exact stable caller-owned listener context; transport checks its concrete type.
            ctx: anytype,
            // zig-audit: acknowledge anytype
            // reason: Zig and C adapter listener thunks retain the caller's concrete typed event signature.
            comptime listener: anytype,
        ) !void {
            if (p.object != null) return error.ImeAlreadyAttached;
            if (conn.requests().versionOf(wire.handle(manager)) != 1) return error.ImeVersion;
            const object = try manager.getTextInput(conn.requests(), seat);
            p.object = object;
            conn.setListener(object, ctx, listener) catch |err| {
                conn.abandon(err);
                return err;
            };
        }

        fn check(p: *const Self, focus: Focus) !TextInput {
            const actual = p.focus orelse return error.ImeFocus;
            if (actual.occurrence != focus.occurrence or !same(actual.surface, focus.surface))
                return error.ImeFocus;
            return p.object orelse error.ImeUnavailable;
        }

        fn checkField(p: *const Self, field: Field) !TextInput {
            const object = try p.check(field.focus);
            const active = p.field orelse return error.ImeInactive;
            if (active.occurrence != field.occurrence) return error.ImeField;
            return object;
        }

        fn push(p: *Self, event: Event) !void {
            if (p.count == queue_capacity) return error.ImeQueueFull;
            p.events[(p.head + p.count) % queue_capacity] = event;
            p.count += 1;
        }

        /// Consume the oldest published event.
        pub fn pop(p: *Self) ?Event {
            if (p.count == 0) return null;
            const result = p.events[p.head];
            p.events[p.head] = undefined;
            p.head = (p.head + 1) % queue_capacity;
            p.count -= 1;
            return result;
        }

        /// Consume the earliest event for this exact surface, preserving siblings.
        pub fn popFor(p: *Self, surface: wl.Surface) ?Event {
            for (0..p.count) |i| {
                const index = (p.head + i) % queue_capacity;
                if (!same(p.events[index].surface(), surface)) continue;
                if (i == 0) return p.pop();
                const result = p.events[index];
                for (i..p.count - 1) |j| {
                    p.events[(p.head + j) % queue_capacity] = p.events[(p.head + j + 1) % queue_capacity];
                }
                p.count -= 1;
                p.events[(p.head + p.count) % queue_capacity] = undefined;
                return result;
            }
            return null;
        }

        /// Return the newest published target; caller must have observed publication.
        pub fn lastSurface(p: *const Self) wl.Surface {
            std.debug.assert(p.count != 0);
            return p.events[(p.head + p.count - 1) % queue_capacity].surface();
        }

        fn commit(p: *Self, conn: *client.Connection, object: TextInput) !void {
            try object.commit(conn.requests());
            p.serial +%= 1;
        }

        fn context(p: *Self, conn: *client.Connection, object: TextInput, state: Context) !void {
            const req = conn.requests();
            if (state.surrounding) |v| try object.setSurroundingText(req, v.text, v.cursor, v.anchor);
            try object.setTextChangeCause(req, state.cause);
            if (state.content) |v| try object.setContentType(req, v.hint, v.purpose);
            if (state.rectangle) |v| try object.setCursorRectangle(req, v.x, v.y, v.width, v.height);
            try p.commit(conn, object);
        }

        /// Admit a fresh field after old authority and queued events retire.
        pub fn enable(p: *Self, conn: *client.Connection, focus: Focus, state: Context) !Field {
            const object = try p.check(focus);
            if (p.field != null or p.drain != null or p.count != 0) return error.ImeTransitionPending;
            try state.validate();
            const next = std.math.add(u64, p.sequence, 1) catch return error.ImeFocusExhausted;
            // Validate everything before queue mutation. Compound publication
            // failure poisons the connection rather than leaving half state.
            object.enable(conn.requests()) catch |err| {
                conn.abandon(err);
                return err;
            };
            p.context(conn, object, state) catch |err| {
                conn.abandon(err);
                return err;
            };
            p.features = .{ .surrounding = state.surrounding != null, .content = state.content != null, .rectangle = state.rectangle != null };
            p.sequence = next;
            const field: Field = .{ .focus = focus, .occurrence = next };
            p.field = field;
            p.context_blocked = false;
            p.pending = .{};
            return field;
        }

        /// False means caller retains the latest snapshot and retries after
        /// a matching done. All queued edits must be consumed first.
        pub fn update(p: *Self, conn: *client.Connection, field: Field, state: Context) !bool {
            const object = try p.checkField(field);
            if (p.drain != null) return error.ImeTransitionPending;
            try state.validate();
            if ((state.surrounding != null and !p.features.surrounding) or
                (state.content != null and !p.features.content) or
                (state.rectangle != null and !p.features.rectangle)) return error.ImeFeatureNotEnabled;
            if (p.count != 0 or p.context_blocked) return false;
            p.context(conn, object, state) catch |err| {
                conn.abandon(err);
                return err;
            };
            return true;
        }

        /// Explicitly finish the old field before enabling another on the
        /// same surface. A real sync fence drains earlier server messages.
        pub fn disable(p: *Self, conn: *client.Connection, field: Field) !void {
            const object = try p.checkField(field);
            if (p.drain != null or p.count != 0) return error.ImeTransitionPending;
            p.disableWire(conn, object) catch |err| {
                conn.abandon(err);
                return err;
            };
            // Keep old field authority until the disable fence. In-flight
            // done events still belong to it, even with a mismatched serial.
        }

        fn disableWire(p: *Self, conn: *client.Connection, object: TextInput) !void {
            const req = conn.requests();
            try object.disable(req);
            try p.commit(conn, object);
            const cb = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).sync(req);
            p.drain = cb;
            try conn.setListener(cb, p, onDrain);
        }

        fn onDrain(p: *Self, _: *client.Connection, cb: wl.Callback, _: wl.Callback.Event) !void {
            if (p.drain == null or p.drain.?.stamp != cb.stamp) return error.ImeDrainOccurrence;
            p.drain = null;
            p.field = null;
            p.context_blocked = false;
            p.pending = .{};
        }

        /// Local target removal purges only that surface. If it still
        /// owns the text-input focus, disable before discarding authority.
        pub fn forget(p: *Self, conn: *client.Connection, surface: wl.Surface) !void {
            var kept: usize = 0;
            for (0..p.count) |i| {
                const index = (p.head + i) % queue_capacity;
                if (same(p.events[index].surface(), surface)) continue;
                const dst = (p.head + kept) % queue_capacity;
                if (dst != index) p.events[dst] = p.events[index];
                kept += 1;
            }
            for (kept..p.count) |i| p.events[(p.head + i) % queue_capacity] = undefined;
            p.count = kept;
            const focus = p.focus orelse return;
            if (!same(focus.surface, surface)) return;
            const should_disable = p.field != null and p.drain == null;
            p.focus = null;
            p.field = null;
            p.context_blocked = false;
            p.pending = .{};
            if (should_disable and conn.failure() == null) {
                p.disableWire(conn, p.object.?) catch |err| {
                    conn.abandon(err);
                    return err;
                };
            }
        }

        /// Seat retirement preserves already published ordered facts;
        /// locally retire any outstanding disable fence before the object.
        pub fn retire(p: *Self, conn: *client.Connection) !void {
            const object = p.object orelse return error.ImeUnavailable;
            if (p.focus != null and p.count == queue_capacity) return error.ImeQueueFull;
            if (p.drain) |cb| conn.retireCallback(cb) catch |err| {
                conn.abandon(err);
                return err;
            };
            object.destroy(conn.requests()) catch |err| {
                conn.abandon(err);
                return err;
            };
            if (p.focus) |focus| try p.push(.{ .leave = focus });
            p.object = null;
            p.focus = null;
            p.field = null;
            p.serial = 0;
            p.drain = null;
            p.features = .{};
            p.context_blocked = false;
            p.pending = .{};
        }

        /// Validate and stage wire events; publish a complete batch only at done.
        pub fn onTextInput(p: *Self, _: *client.Connection, object: TextInput, event: TextInput.Event) !void {
            if (p.object == null or p.object.?.stamp != object.stamp) return error.ImeObjectOccurrence;
            switch (event) {
                .enter => |e| {
                    if (p.focus != null) return error.ImeFocusOrder;
                    if (e.surface.id == .null or e.surface.stamp == 0) return;
                    p.sequence = std.math.add(u64, p.sequence, 1) catch return error.ImeFocusExhausted;
                    const focus: Focus = .{ .surface = e.surface, .occurrence = p.sequence };
                    try p.push(.{ .enter = focus });
                    p.focus = focus;
                },
                .leave => |e| {
                    const focus = p.focus orelse return;
                    if (!same(focus.surface, e.surface)) return error.ImeFocusOrder;
                    try p.push(.{ .leave = focus });
                    p.focus = null;
                    p.field = null;
                    p.context_blocked = false;
                    p.pending = .{};
                },
                .preedit_string => |e| {
                    if (p.field == null) return;
                    const bytes = e.text orelse "";
                    try validateText(bytes);
                    if (!(e.cursor_begin == -1 and e.cursor_end == -1) and
                        (!boundary(bytes, e.cursor_begin) or !boundary(bytes, e.cursor_end)))
                        return error.ImeTextBoundary;
                    try p.pending.preedit.text.set(e.text);
                    p.pending.preedit.begin = e.cursor_begin;
                    p.pending.preedit.end = e.cursor_end;
                },
                .commit_string => |e| {
                    if (p.field != null) try p.pending.commit.set(e.text);
                },
                .delete_surrounding_text => |e| {
                    if (p.field == null) return;
                    // Actual validity against editor text belongs to caller.
                    p.pending.before = e.before_length;
                    p.pending.after = e.after_length;
                },
                .done => |e| {
                    const field = p.field orelse return;
                    const matched = e.serial == p.serial;
                    try p.push(.{ .transaction = .{ .field = field, .serial = e.serial, .matched = matched, .batch = p.pending } });
                    p.pending = .{};
                    p.context_blocked = !matched;
                },
                else => return error.ImeUnsupportedEvent,
            }
        }
    };
}
