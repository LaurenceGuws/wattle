//! Shared bounded input owner. One exact selected seat per Display.
//! Local XKB composition and caller-armed repeat. Editing, repeat policy
//! and cursor policy remain external. All calls are on the owner reactor.
const std = @import("std");
const linux = std.os.linux;
const resources = @import("resources");
const wire = @import("wire");
const wl = @import("protocols").wl;
const cursor = @import("cursor.zig");
const ime = @import("ime.zig");
const zwp = @import("protocols").zwp;

/// Maximum ordinary events and IME ordering markers in the input queue.
pub const max_events = 128;
const max_pending = 32;
const max_keys = 768;
const max_buttons = 16;

/// Surface-local logical coordinates in Wayland fixed-point units.
pub const Point = struct { x: wire.Fixed, y: wire.Fixed };
/// Conventional shortcut modifier bits, independent of lock keys.
// zig-audit: acknowledge vague_name
// reason: These are the XKB core modifier names Shift, Control, Mod1 and Mod4.
pub const CoreModifiers = packed struct(u8) {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    logo: bool = false,
    reserved: u4 = 0,
};

/// Extended XKB component facts and exact count of logically down keys
/// within the admitted physical domain for which this focus/keymap
/// occurrence emitted no ordinary press.
/// The count is not a claim that any particular key causes a mask bit.
pub const ModifierSources = struct {
    depressed: CoreModifiers = .{},
    latched: CoreModifiers = .{},
    locked: CoreModifiers = .{},
    inherited_down: u16 = 0,
};

/// Effective conventional XKB Shift/Control/Mod1/Mod4 and locked
/// Lock/Mod2 facts from the latest received compositor masks.
/// A physical transition may precede its following modifier update.
pub const Modifiers = struct {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    logo: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,
    sources: ?ModifierSources = null,
};

/// Optional printable scalar identities from the same admitted keymap.
/// Primary and shifted remove conventional shortcut and lock masks,
/// retain the active group and remaining level selectors. Null means
/// that XKB did not supply one printable scalar for that identity.
pub const LayoutIdentity = struct {
    current: ?u21,
    primary: ?u21,
    shifted: ?u21,
};
/// One real key transition or caller-admitted repeat, with exact field fact.
pub const Key = struct {
    code: u32,
    symbol: u32,
    serial: ?u32, // Only real compositor key events carry a serial.
    time: ?u32,
    pressed: bool,
    repeated: bool = false,
    compose_consumed: bool = false,
    press_ticket: u64 = 0,
    ime_field: u64 = 0, // Active field at translation, not proof of provider grab.
    repeatable: bool,
    modifiers: Modifiers,
    layout: ?LayoutIdentity = null,
    text: [64]u8 = @splat(0),
    text_len: u8 = 0,

    /// Borrow the translated text bytes of this event.
    pub fn utf8(k: *const Key) []const u8 {
        return k.text[0..k.text_len];
    }
};

/// Independent ordinary and primary selection channels on one seat.
pub const SelectionChannel = enum { clipboard, primary };

/// Exact manager type for the selected protocol.
pub fn SelectionManager(comptime channel: SelectionChannel) type {
    return switch (channel) {
        .clipboard => wl.DataDeviceManager,
        .primary => zwp.PrimarySelectionDeviceManagerV1,
    };
}

fn SelectionBinding(comptime channel: SelectionChannel) type {
    return struct {
        const Binding = @This();
        requested: bool = false,
        global: ?u32 = null,
        manager: ?SelectionManager(channel) = null,
        removed: bool = false,
        lease: u64 = 0,
        seat: ?wl.Seat = null,
        serial: u64 = 0,
        floor: u64 = 0,
        trigger: ?struct { id: DataTrigger, serial: u32 } = null,

        /// Invalidate queued and delivered authority for this channel alone.
        pub fn revoke(binding: *Binding, sequence: u64) void {
            binding.floor = sequence;
            binding.trigger = null;
        }
    };
}

/// One exact delivered real input occurrence; not a raw compositor serial.
pub const DataTrigger = struct { surface: wl.Surface, ticket: u64 };

/// One exact delivered physical press for optional activation.
pub const ActivationTrigger = struct { surface: wl.Surface, ticket: u64 };

/// Internally retained authority; only Window consumes it.
pub const ActivationPress = struct { id: ActivationTrigger, serial: u32, received_ns: u64 };

/// Exact delivered first left-button press, not selection authority.
pub const DragTrigger = struct { surface: wl.Surface, ticket: u64 };

/// Exact first pointer press that may initiate a toplevel move or resize.
pub const ToplevelTrigger = struct { surface: wl.Surface, ticket: u64 };

const Grab = struct { id: ToplevelTrigger, serial: u32, delivered: bool = false, drag_eligible: bool };

// One seat-local sequence, reset with the exact pointer occurrence.
const Clicks = struct {
    count: u8 = 0,
    code: u32 = 0,
    time: u32 = 0,
    at: Point = .{ .x = .fromInt(0), .y = .fromInt(0) },
    modifiers: Modifiers = .{},
    const interval_ms = 500;
    const radius = 4;

    fn near(a: Point, b: Point) bool {
        return @abs(a.x.toDouble() - b.x.toDouble()) <= radius and
            @abs(a.y.toDouble() - b.y.toDouble()) <= radius;
    }

    fn motion(self: *Clicks, at: Point) void {
        if (self.count != 0 and !near(self.at, at)) self.count = 0;
    }

    fn press(self: *Clicks, code: u32, time: u32, at: Point, mods: Modifiers, sole: bool) u8 {
        // Wayland millisecond time wraps at 32 bits. A backwards
        // non-wrap event has a large elapsed value and starts anew.
        const consecutive = sole and self.count != 0 and self.code == code and
            time -% self.time < interval_ms and near(self.at, at) and std.meta.eql(self.modifiers, mods);
        const count: u8 = if (consecutive) self.count +| 1 else 1;
        self.* = .{ .count = if (sole) count else 0, .code = code, .time = time, .at = at, .modifiers = mods };
        return count;
    }
};

/// One ordinary input fact or IME marker for an exact surface occurrence.
pub const Event = struct {
    surface: wl.Surface,
    data_ticket: u64 = 0,
    /// Reception-time modifiers for pointer facts, not a lookup at delivery.
    pointer_modifiers: Modifiers = .{},
    value: union(enum) {
        keyboard_enter: u32,
        keyboard_leave,
        // Opt-in ordered compositor modifier updates. These are not
        // key presses, repeat tickets or selection/activation authority.
        modifiers: Modifiers,
        // Extended-only lifecycle facts, never key transitions. Old
        // holds become inherited on map replacement; retire app routes.
        keyboard_map: struct { generation: u64, modifiers: Modifiers },
        inherited_release: Modifiers,
        key: Key,
        pointer_enter: struct { serial: u32, at: Point },
        pointer_leave,
        motion: struct { time: u32, at: Point },
        button: struct {
            serial: u32,
            time: u32,
            code: u32,
            pressed: bool,
            at: Point,
            /// Consecutive click count for a real press; zero on release.
            clicks: u8 = 0,
            grab_ticket: u64 = 0,
            drag_eligible: bool = false,
        },
        axis: struct { time: u32, axis: wl.Pointer.Axis, value: wire.Fixed },
        axis_source: wl.Pointer.AxisSource,
        axis_stop: struct { time: u32, axis: wl.Pointer.Axis },
        axis_discrete: struct { axis: wl.Pointer.Axis, steps: i32 },
        axis_value120: struct { axis: wl.Pointer.Axis, units: i32 },
        pointer_frame,
        ime, // Marker for a separately bounded payload; use popDeliveryFor.
    },

    /// Candidate toplevel grab authority exists only for a real first
    /// left press. It is checked against the still-active delivered grab.
    pub fn toplevelTrigger(event: Event) ?ToplevelTrigger {
        if (event.value != .button or !event.value.button.pressed or event.value.button.grab_ticket == 0) return null;
        return .{ .surface = event.surface, .ticket = event.value.button.grab_ticket };
    }

    /// Candidate drag authority additionally requires the ordinary
    /// selection lease at reception, and shares the same one-use grab.
    pub fn dragTrigger(event: Event) ?DragTrigger {
        const id = event.toplevelTrigger() orelse return null;
        if (!event.value.button.drag_eligible) return null;
        return .{ .surface = id.surface, .ticket = id.ticket };
    }

    /// Activation candidates are real presses, never releases or repeats.
    pub fn activationTrigger(event: Event) ?ActivationTrigger {
        if (event.data_ticket == 0) return null;
        const pressed = switch (event.value) {
            .key => |key| key.pressed and !key.repeated,
            .button => |button| button.pressed,
            else => false,
        };
        return if (pressed) .{ .surface = event.surface, .ticket = event.data_ticket } else null;
    }

    /// Candidate selection authority exists only for an admitted physical transition.
    pub fn dataTrigger(event: Event) ?DataTrigger {
        if (event.data_ticket == 0) return null;
        return .{ .surface = event.surface, .ticket = event.data_ticket };
    }
};

/// Per-surface ordered ordinary fact or complete text-input delivery.
pub const Delivery = union(enum) { input: Event, ime: ime.Event };

const Press = struct { surface: wl.Surface, code: u32, ticket: u64 };
const Repeat = struct { press: Press, deadline: u64, interval: u64 };

const Masks = struct { depressed: u32 = 0, latched: u32 = 0, locked: u32 = 0, group: u32 = 0 };
const Seat = struct { global: u32, object: wl.Seat, caps: wl.Seat.Capability = .{} };
/// At most one target per output plus transient shell roles.
pub const target_capacity = 35;
const Target = struct { surface: wl.Surface, keyboard: bool };

fn same(a: wl.Surface, b: wl.Surface) bool {
    return a.stamp == b.stamp and a.id == b.id;
}

/// Selected-seat input owner, specialized for transport and XKB ABI.
pub fn SeatInput(comptime client: type, comptime xkb: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator = undefined,
        seat_name: [96]u8 = undefined,
        seat_name_len: usize = 0,
        seats: [8]?Seat = @splat(null),
        selected: ?wl.Seat = null,
        keyboard: ?wl.Keyboard = null,
        pointer: ?wl.Pointer = null,
        targets: [target_capacity]?Target = @splat(null),
        keyboard_focus: ?wl.Surface = null,
        // A leave/enter of the same surface must invalidate an older
        // authorization. Saturation permanently refuses fresh authority.
        keyboard_focus_sequence: u64 = 0,
        selections: struct {
            clipboard: SelectionBinding(.clipboard) = .{},
            primary: SelectionBinding(.primary) = .{},
        } = .{},
        trigger_sequence: u64 = 0,
        activation_enabled: bool = false,
        activation_press: ?ActivationPress = null,
        activation_delivered: bool = false,
        pointer_focus: ?wl.Surface = null,
        pointer_serial: ?u32 = null,
        pointer_sequence: u64 = 0,
        grab: ?Grab = null,
        // An untracked button makes the first-press guarantee uncertain
        // until a fresh pointer-focus occurrence.
        grab_blocked: bool = false,
        cursor: cursor.Cursor(client) = .{},
        ime_requested: bool = false,
        ime_global: ?u32 = null,
        ime_manager: ?zwp.TextInputManagerV3 = null,
        text_input: ?*ime.TextInputSession(client) = null,
        point: Point = .{ .x = .fromInt(0), .y = .fromInt(0) },
        keys: std.StaticBitSet(max_keys) = .empty,
        emitted: std.StaticBitSet(max_keys) = .empty,
        buttons: std.StaticBitSet(max_buttons) = .empty,
        clicks: Clicks = .{},
        masks: Masks = .{},
        modifiers: Modifiers = .{},
        extended_keyboard: bool = false,
        // One private normalized query state per admitted keymap; never
        // mutate live keyboard or compose state for identity queries.
        identity_state: ?*xkb.struct_xkb_state = null,
        identity_strip: u32 = 0,
        identity_shift: u32 = 0,
        map: ?*xkb.struct_xkb_keymap = null,
        state: ?*xkb.struct_xkb_state = null,
        map_bytes: u32 = 0,
        map_count: u64 = 0,
        compose_locale: [96:0]u8 = @splat(0),
        compose: ?*xkb.struct_xkb_compose_state = null,
        press_sequence: u64 = 0,
        candidate: ?Press = null,
        repeat: ?Repeat = null,
        repeat_rate: i32 = 0,
        repeat_delay: i32 = 0,
        queue: [max_events]Event = undefined,
        count: usize = 0,
        pending: [max_pending]Event = undefined,
        pending_count: usize = 0,

        /// Copy and validate seat/locale names before any protocol binding.
        pub fn init(p: *Self, allocator: std.mem.Allocator, seat_name: []const u8, compose_locale: ?[]const u8) !void {
            if (seat_name.len == 0 or seat_name.len > p.seat_name.len or std.mem.indexOfScalar(u8, seat_name, 0) != null)
                return error.InvalidSeatName;
            p.* = .{ .allocator = allocator };
            @memcpy(p.seat_name[0..seat_name.len], seat_name);
            p.seat_name_len = seat_name.len;
            if (compose_locale) |locale| {
                if (locale.len == 0 or locale.len >= p.compose_locale.len or std.mem.indexOfScalar(u8, locale, 0) != null)
                    return error.InvalidComposeLocale;
                @memcpy(p.compose_locale[0..locale.len], locale);
            }
        }

        /// Connection owner is already closed. No callback or wire action.
        pub fn deinit(p: *Self) void {
            if (p.text_input) |owner| p.allocator.destroy(owner);
            p.clearMap();
            if (p.compose) |compose| xkb.xkb_compose_state_unref(compose);
            p.* = undefined;
        }

        /// Write the canonical XKB name for a translated key symbol.
        pub fn keyName(symbol: u32, storage: []u8) ?[]const u8 {
            if (storage.len == 0) return null;
            const size = xkb.xkb_keysym_get_name(symbol, storage.ptr, storage.len);
            if (size <= 0 or size >= storage.len) return null;
            return storage[0..@intCast(size)];
        }

        /// Admit an exact surface target and its keyboard eligibility.
        pub fn register(p: *Self, slot: usize, surface: wl.Surface, keyboard: bool) void {
            std.debug.assert(slot < p.targets.len and p.targets[slot] == null);
            p.targets[slot] = .{ .surface = surface, .keyboard = keyboard };
        }

        /// Retire one target and its queued facts, preserving siblings.
        pub fn forget(p: *Self, conn: *client.Connection, slot: usize) !void {
            const retired = p.targets[slot] orelse return;
            p.targets[slot] = null;
            if (p.keyboard_focus) |focus| if (same(focus, retired.surface)) {
                p.resetKeyboard();
            };
            if (p.pointer_focus) |focus| if (same(focus, retired.surface)) {
                p.resetPointer();
            };
            var kept: usize = 0;
            for (p.queue[0..p.count]) |event| {
                if (same(event.surface, retired.surface)) continue;
                p.queue[kept] = event;
                kept += 1;
            }
            p.count = kept;
            kept = 0;
            for (p.pending[0..p.pending_count]) |event| {
                if (same(event.surface, retired.surface)) continue;
                p.pending[kept] = event;
                kept += 1;
            }
            p.pending_count = kept;
            if (p.text_input) |owner| try owner.forget(conn, retired.surface);
        }

        fn target(p: *const Self, surface: wl.Surface, keyboard: bool) bool {
            for (p.targets) |entry| if (entry) |t| {
                if (same(t.surface, surface) and (!keyboard or t.keyboard)) return true;
            };
            return false;
        }

        fn removeEvent(p: *Self, i: usize) Event {
            const event = p.queue[i];
            p.count -= 1;
            std.mem.copyForwards(Event, p.queue[i..p.count], p.queue[i + 1 ..][0 .. p.count - i]);
            if (event.activationTrigger()) |id| {
                if (p.activation_press) |press| {
                    if (std.meta.eql(press.id, id)) p.activation_delivered = true;
                }
            }
            if (event.toplevelTrigger()) |id| {
                if (p.grab) |*grab| {
                    if (std.meta.eql(grab.id, id)) grab.delivered = true;
                }
            }
            if (event.dataTrigger()) |id| {
                // Delivery, not mere queue membership, grants authority.
                // Each channel has an independent lease, revocation floor
                // and one-use trigger. Neither implicitly publishes.
                inline for (std.enums.values(SelectionChannel)) |channel| {
                    const binding = &@field(p.selections, @tagName(channel));
                    if (id.ticket > binding.floor) {
                        binding.revoke(id.ticket);
                        if (binding.lease != 0 and !binding.removed and p.keyboard_focus != null and same(p.keyboard_focus.?, id.surface)) {
                            const serial = switch (event.value) {
                                .key => |key| key.serial,
                                .button => |button| if (p.pointer_focus != null and same(p.pointer_focus.?, id.surface)) button.serial else null,
                                else => null,
                            };
                            if (serial) |value| binding.trigger = .{ .id = id, .serial = value };
                        }
                    }
                }
            }
            return event;
        }

        /// Revoke only activation authority.
        pub fn revokeActivation(p: *Self) void {
            p.activation_press = null;
            p.activation_delivered = false;
        }

        /// Invalidate selection and activation on shared input retirement.
        pub fn revokeDataTrigger(p: *Self) void {
            p.revokeActivation();
            inline for (std.enums.values(SelectionChannel)) |channel|
                @field(p.selections, @tagName(channel)).revoke(p.trigger_sequence);
        }

        fn issueDataTicket(p: *Self, surface: wl.Surface) !u64 {
            if (p.keyboard_focus == null or !same(p.keyboard_focus.?, surface)) return 0;
            var eligible = p.activation_enabled;
            inline for (std.enums.values(SelectionChannel)) |channel| {
                const binding = &@field(p.selections, @tagName(channel));
                if (binding.lease != 0 and !binding.removed) eligible = true;
            }
            if (!eligible) return 0;
            p.trigger_sequence = std.math.add(u64, p.trigger_sequence, 1) catch return error.IdentityExhausted;
            return p.trigger_sequence;
        }

        fn recordActivation(p: *Self, event: Event) !void {
            if (!p.activation_enabled) return;
            p.activation_press = null;
            p.activation_delivered = false;
            const id = event.activationTrigger() orelse return;
            const serial = switch (event.value) {
                .key => |key| key.serial orelse return,
                .button => |button| button.serial,
                else => return,
            };
            p.activation_press = .{ .id = id, .serial = serial, .received_ns = try client.wait.nowNs() };
        }

        /// Exact latest delivered press, bounded to five seconds from receipt.
        pub fn checkActivation(p: *const Self, id: ActivationTrigger, now: u64) !ActivationPress {
            const press = p.activation_press orelse return error.StaleActivationTrigger;
            if (!p.activation_enabled or !p.activation_delivered or !std.meta.eql(press.id, id) or
                p.keyboard_focus == null or !same(p.keyboard_focus.?, id.surface) or
                p.keyboard_focus_sequence == std.math.maxInt(u64) or p.selected == null or
                now < press.received_ns or now - press.received_ns >= 5 * std.time.ns_per_s)
                return error.StaleActivationTrigger;
            return press;
        }

        /// Check a delivered trigger before allocating publication storage.
        pub fn checkDataTrigger(p: *const Self, comptime channel: SelectionChannel, id: DataTrigger) !void {
            const binding = &@field(p.selections, @tagName(channel));
            const trigger = binding.trigger orelse return error.StaleDataTrigger;
            if (!std.meta.eql(trigger.id, id) or p.keyboard_focus == null or !same(p.keyboard_focus.?, id.surface))
                return error.StaleDataTrigger;
        }

        /// Consume one delivered trigger for this channel only.
        pub fn takeDataSerial(p: *Self, comptime channel: SelectionChannel, id: DataTrigger) !u32 {
            try p.checkDataTrigger(channel, id);
            const binding = &@field(p.selections, @tagName(channel));
            const serial = binding.trigger.?.serial;
            binding.trigger = null;
            return serial;
        }

        /// Revoke only drag eligibility when the ordinary lease changes.
        /// A live pointer press can still authorize its toplevel chrome.
        pub fn revokeDrag(p: *Self) void {
            if (p.grab) |*grab| grab.drag_eligible = false;
        }

        /// Exact active delivered first left press. The serial never
        /// comes from caller fields, and keyboard focus is not required.
        pub fn checkToplevelGrab(p: *const Self, id: ToplevelTrigger) !u32 {
            const grab = p.grab orelse return error.StaleToplevelTrigger;
            if (!grab.delivered or !std.meta.eql(grab.id, id) or p.grab_blocked or
                p.pointer_focus == null or !same(p.pointer_focus.?, id.surface) or
                p.selected == null or p.pointer == null or !p.buttons.isSet(0) or p.buttons.count() != 1)
                return error.StaleToplevelTrigger;
            return grab.serial;
        }

        /// Consume one exact admitted grab after the window request
        /// was queued. Drag, move and resize cannot reuse that press.
        pub fn consumeGrab(p: *Self, id: ToplevelTrigger) void {
            std.debug.assert(p.grab != null and std.meta.eql(p.grab.?.id, id));
            p.grab = null;
        }

        /// A drag additionally requires the original ordinary lease.
        pub fn checkDrag(p: *const Self, id: DragTrigger) !void {
            const grab = p.grab orelse return error.StaleDragTrigger;
            if (!grab.drag_eligible) return error.StaleDragTrigger;
            // zig-audit: acknowledge discard
            // reason: Check the shared active press without yet consuming its serial.
            _ = p.checkToplevelGrab(.{ .surface = id.surface, .ticket = id.ticket }) catch return error.StaleDragTrigger;
        }

        /// Consume the internally retained drag serial exactly once.
        pub fn takeDragSerial(p: *Self, id: DragTrigger) !u32 {
            try p.checkDrag(id);
            const serial = p.grab.?.serial;
            p.consumeGrab(.{ .surface = id.surface, .ticket = id.ticket });
            return serial;
        }

        /// Legacy ordinary input accessor. An IME marker is an ordering
        /// barrier, not a key; opt-in users drain with popDeliveryFor.
        pub fn popFor(p: *Self, surface: wl.Surface) ?Event {
            for (p.queue[0..p.count], 0..) |event, i| {
                if (!same(event.surface, surface)) continue;
                if (event.value == .ime) return null;
                return p.removeEvent(i);
            }
            return null;
        }

        /// Report whether the target has any queued ordinary or IME facts.
        pub fn hasFor(p: *const Self, surface: wl.Surface) bool {
            for (p.queue[0..p.count]) |event| if (same(event.surface, surface)) return true;
            return false;
        }

        /// Consumer declines/replaces its currently armed repeat without
        /// invalidating an as-yet undelivered real press ticket.
        pub fn cancelActiveRepeat(p: *Self) void {
            p.repeat = null;
        }

        /// Preserve keyboard/IME publication order for each exact target
        /// without storing maximum-sized text in every ordinary event.
        pub fn popDeliveryFor(p: *Self, surface: wl.Surface) ?Delivery {
            for (p.queue[0..p.count], 0..) |event, i| {
                if (!same(event.surface, surface)) continue;
                if (event.value == .ime) {
                    // zig-audit: acknowledge panic
                    // reason: A published marker and its owner are admitted and retired together; absence is internal corruption.
                    const owner = p.text_input orelse @panic("IME marker without payload owner");
                    // zig-audit: acknowledge panic
                    // reason: The marker is published only after its matching payload; fail closed rather than invent or drop an edit.
                    const delivery = owner.popFor(surface) orelse @panic("IME marker without matching payload");
                    const marker = p.removeEvent(i);
                    std.debug.assert(marker.value == .ime);
                    return .{ .ime = delivery };
                }
                return .{ .input = p.removeEvent(i) };
            }
            return null;
        }

        fn push(p: *Self, event: Event) !void {
            if (p.count == p.queue.len) return error.InputOverflow;
            p.queue[p.count] = event;
            p.count += 1;
        }

        fn stagePointer(p: *Self, received: Event) !void {
            var event = received;
            event.pointer_modifiers = p.modifiers;
            // Coalesce only adjacent motion with the same captured
            // modifier facts inside one pointer frame.
            if (event.value == .motion and p.pending_count > 0) {
                const last = &p.pending[p.pending_count - 1];
                if (last.value == .motion and same(last.surface, event.surface) and std.meta.eql(last.pointer_modifiers, event.pointer_modifiers)) {
                    last.* = event;
                    return;
                }
            }
            if (p.pending_count == p.pending.len) return error.InputOverflow;
            p.pending[p.pending_count] = event;
            p.pending_count += 1;
        }

        fn publishPointer(p: *Self) !void {
            // Append a frame terminator for each affected target, in the
            // order it first occurred. A frame can contain leave + enter.
            var seen: [8]wl.Surface = undefined;
            var count: usize = 0;
            for (p.pending[0..p.pending_count]) |event| {
                for (seen[0..count]) |surface| {
                    if (same(surface, event.surface)) break;
                } else {
                    if (count == seen.len) return error.InputOverflow;
                    seen[count] = event.surface;
                    count += 1;
                }
            }
            if (p.pending_count + count > p.queue.len - p.count) return error.InputOverflow;
            @memcpy(p.queue[p.count..][0..p.pending_count], p.pending[0..p.pending_count]);
            p.count += p.pending_count;
            for (seen[0..count]) |surface| try p.push(.{ .surface = surface, .value = .pointer_frame });
            p.pending_count = 0;
        }

        fn ensureIme(p: *Self, conn: *client.Connection) !void {
            const manager = p.ime_manager orelse return;
            const seat = p.selected orelse return;
            if (p.text_input == null) {
                const owner = try p.allocator.create(ime.TextInputSession(client));
                owner.* = .{};
                p.text_input = owner;
            }
            const owner = p.text_input.?;
            if (owner.object == null) try owner.attach(conn, manager, seat, p, onIme);
        }

        fn resetImeLocal(p: *Self, surface: wl.Surface) void {
            if (p.keyboard_focus) |focus| if (same(focus, surface)) {
                p.cancelRepeat();
                p.resetCompose();
            };
        }

        fn onIme(p: *Self, conn: *client.Connection, object: zwp.TextInputV3, event: zwp.TextInputV3.Event) !void {
            const owner = p.text_input orelse return error.ImeUnavailable;
            if (owner.object == null or owner.object.?.stamp != object.stamp) return error.ImeObjectOccurrence;
            // Zig dead occurrence and C zombie/null normalization are
            // both nonoperable. Never admit a retired or ineligible target.
            switch (event) {
                inline .enter, .leave => |e| if (!p.target(e.surface, true)) return,
                else => {},
            }
            const publishes = switch (event) {
                .enter => true,
                .leave => owner.focus != null,
                .done => owner.field != null,
                else => false,
            };
            if (publishes and p.count == p.queue.len) return error.InputOverflow;
            const before = owner.count;
            try owner.onTextInput(conn, object, event);
            if (owner.count != before) {
                const surface = owner.lastSurface();
                p.resetImeLocal(surface);
                try p.push(.{ .surface = surface, .value = .ime });
            }
        }

        /// Return the currently admitted text-input focus occurrence.
        pub fn imeFocus(p: *const Self) ?ime.Focus {
            const owner = p.text_input orelse return null;
            return owner.focus;
        }

        /// Enable a new field and invalidate matching local compose/repeat.
        pub fn enableIme(p: *Self, conn: *client.Connection, focus: ime.Focus, state: ime.Context) !ime.Field {
            const owner = p.text_input orelse return error.ImeUnavailable;
            const field = try owner.enable(conn, focus, state);
            p.resetImeLocal(focus.surface);
            return field;
        }

        /// Publish context if the exact field is ready; false defers publication.
        pub fn updateIme(p: *Self, conn: *client.Connection, field: ime.Field, state: ime.Context) !bool {
            const owner = p.text_input orelse return error.ImeUnavailable;
            return owner.update(conn, field, state);
        }

        /// Start retirement of the exact field and its disable fence.
        pub fn disableIme(p: *Self, conn: *client.Connection, field: ime.Field) !void {
            const owner = p.text_input orelse return error.ImeUnavailable;
            try owner.disable(conn, field);
            p.resetImeLocal(field.focus.surface);
        }

        /// Report whether the field retirement fence remains outstanding.
        pub fn imeTransitionPending(p: *const Self) bool {
            const owner = p.text_input orelse return false;
            return owner.drain != null;
        }

        /// Called by the existing Display registry, before generic globals.
        pub fn registry(p: *Self, conn: *client.Connection, reg: wl.Registry, event: wl.Registry.Event) !bool {
            const manager_before = p.cursor.manager;
            if (try p.cursor.registry(conn, reg, event)) {
                if (manager_before == null and p.cursor.manager != null and p.cursor.applied == .fallback) {
                    if (p.cursorFocus()) |focus| try p.cursor.show(conn, focus, .default);
                }
                return true;
            }
            switch (event) {
                .global => |g| {
                    inline for (std.enums.values(SelectionChannel)) |channel| {
                        const binding = &@field(p.selections, @tagName(channel));
                        const Manager = SelectionManager(channel);
                        const version = if (channel == .clipboard) 3 else 1;
                        if (binding.requested and std.mem.eql(u8, g.interface, Manager.interface.name)) {
                            // Bind once per channel. No implicit rebinding
                            // after removal or competition between seats.
                            if (binding.manager == null and !binding.removed and g.version >= version) {
                                binding.manager = try reg.bind(conn.requests(), g.name, Manager, version);
                                binding.global = g.name;
                            }
                            return true;
                        }
                    }
                    if (p.ime_requested and std.mem.eql(u8, g.interface, "zwp_text_input_manager_v3")) {
                        if (p.ime_manager != null) return true;
                        if (g.version < 1) return true;
                        p.ime_manager = try reg.bind(conn.requests(), g.name, zwp.TextInputManagerV3, 1);
                        p.ime_global = g.name;
                        try p.ensureIme(conn);
                        return true;
                    }
                    if (!std.mem.eql(u8, g.interface, "wl_seat")) return false;
                    for (p.seats) |slot| if (slot) |seat| {
                        if (seat.global == g.name) return error.DuplicateSeat;
                    };
                    if (g.version < 5) return true;
                    for (&p.seats) |*slot| {
                        if (slot.* != null) continue;
                        const seat = try reg.bind(conn.requests(), g.name, wl.Seat, @min(g.version, 8));
                        slot.* = .{ .object = seat, .global = g.name };
                        try conn.setListener(seat, p, onSeat);
                        return true;
                    }
                    return error.SeatLimit;
                },
                .global_remove => |r| {
                    inline for (std.enums.values(SelectionChannel)) |channel| {
                        const binding = &@field(p.selections, @tagName(channel));
                        if (binding.global == r.name) {
                            binding.removed = true;
                            binding.global = null;
                            binding.revoke(p.trigger_sequence);
                            if (channel == .clipboard) p.revokeDrag();
                            return true;
                        }
                    }
                    if (p.ime_global == r.name) return error.ImeManagerRemoved;
                    for (&p.seats) |*slot| {
                        const seat = slot.* orelse continue;
                        if (seat.global != r.name) continue;
                        if (p.selected != null and p.selected.?.stamp == seat.object.stamp) {
                            if (p.text_input) |owner| if (owner.object != null) {
                                if (owner.focus != null and p.count == p.queue.len) return error.InputOverflow;
                                const before = owner.count;
                                try owner.retire(conn);
                                if (owner.count != before) {
                                    const surface = owner.lastSurface();
                                    p.resetImeLocal(surface);
                                    try p.push(.{ .surface = surface, .value = .ime });
                                }
                            };
                            try p.devices(conn, seat.object, .{});
                            p.selected = null;
                        }
                        try seat.object.release(conn.requests());
                        slot.* = null;
                        return true;
                    }
                    return false;
                },
            }
        }

        fn onSeat(p: *Self, conn: *client.Connection, object: wl.Seat, event: wl.Seat.Event) !void {
            const s = for (&p.seats) |*slot| {
                if (slot.* != null and slot.*.?.object.stamp == object.stamp) break &slot.*.?;
            } else return error.SeatOccurrence;
            switch (event) {
                .name => |e| {
                    if (!std.mem.eql(u8, e.name, p.seat_name[0..p.seat_name_len])) return;
                    if (p.selected != null and p.selected.?.stamp != object.stamp) return error.AmbiguousSeat;
                    p.selected = object;
                },
                .capabilities => |caps| s.caps = caps.capabilities,
            }
            if (p.selected != null and p.selected.?.stamp == object.stamp) {
                try p.devices(conn, object, s.caps);
                // Text input belongs to the seat, not the keyboard object.
                try p.ensureIme(conn);
            }
        }

        fn devices(p: *Self, conn: *client.Connection, seat: wl.Seat, caps: wl.Seat.Capability) !void {
            if (caps.keyboard) {
                if (p.keyboard == null) {
                    const keyboard = try seat.getKeyboard(conn.requests());
                    p.keyboard = keyboard;
                    try conn.setListener(keyboard, p, onKeyboard);
                }
            } else if (p.keyboard) |keyboard| {
                try p.leaveKeyboard();
                p.clearMap();
                p.repeat_rate = 0;
                p.repeat_delay = 0;
                try keyboard.release(conn.requests());
                p.keyboard = null;
            }
            if (caps.pointer) {
                if (p.pointer == null) {
                    const pointer = try seat.getPointer(conn.requests());
                    p.pointer = pointer;
                    try conn.setListener(pointer, p, onPointer);
                }
            } else if (p.pointer) |pointer| {
                // An incomplete frame cannot publish after capability loss.
                p.pending_count = 0;
                const focus = p.pointer_focus;
                p.resetPointer();
                if (focus) |surface| try p.push(.{ .surface = surface, .value = .pointer_leave });
                try p.cursor.releasePointer(conn);
                try pointer.release(conn.requests());
                p.pointer = null;
            }
        }

        fn clearMap(p: *Self) void {
            p.revokeDataTrigger();
            p.cancelRepeat();
            p.resetCompose();
            if (p.identity_state) |state| xkb.xkb_state_unref(state);
            if (p.state) |state| xkb.xkb_state_unref(state);
            if (p.map) |map| xkb.xkb_keymap_unref(map);
            p.state = null;
            p.identity_state = null;
            p.identity_strip = 0;
            p.identity_shift = 0;
            p.modifiers = .{};
            p.map = null;
            p.map_bytes = 0;
        }
        fn loadMap(p: *Self, fd: wire.Fd, size: u32, format: wl.Keyboard.KeymapFormat) !void {
            defer resources.closeOwned(fd);
            // Same bounded pread and parsing contract as accepted Wayspot.
            if (format != .xkb_v1 or size == 0 or size > 1024 * 1024) return error.KeymapFormat;
            const bytes = try p.allocator.alloc(u8, size);
            defer p.allocator.free(bytes);
            var offset: usize = 0;
            while (offset < bytes.len) {
                const n = linux.pread(fd, bytes[offset..].ptr, bytes.len - offset, @intCast(offset));
                switch (linux.errno(n)) {
                    .SUCCESS => {
                        if (n == 0) return error.KeymapTruncated;
                        offset += n;
                    },
                    .INTR => continue,
                    else => return error.KeymapRead,
                }
            }
            if (bytes[bytes.len - 1] != 0 or std.mem.indexOfScalar(u8, bytes[0 .. bytes.len - 1], 0) != null) return error.KeymapFormat;
            const context = xkb.xkb_context_new(xkb.XKB_CONTEXT_NO_DEFAULT_INCLUDES | xkb.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
            defer xkb.xkb_context_unref(context);
            const map = xkb.xkb_keymap_new_from_buffer(context, bytes.ptr, bytes.len - 1, xkb.XKB_KEYMAP_FORMAT_TEXT_V1, xkb.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.KeymapParse;
            errdefer xkb.xkb_keymap_unref(map);
            const state = xkb.xkb_state_new(map) orelse return error.XkbState;
            errdefer xkb.xkb_state_unref(state);
            const replaces_focused = p.extended_keyboard and p.map != null and p.keyboard_focus != null;
            if (replaces_focused and p.count == p.queue.len) return error.InputOverflow;
            const generation = std.math.add(u64, p.map_count, 1) catch return error.KeymapGenerationExhausted;
            const identity = if (p.extended_keyboard) xkb.xkb_state_new(map) orelse return error.XkbState else null;
            p.clearMap();
            p.map = map;
            p.state = state;
            p.identity_state = identity;
            if (identity != null) {
                p.identity_shift = modBit(map, "Shift");
                for ([_][*:0]const u8{ "Shift", "Lock", "Control", "Mod1", "Mod2", "Mod4" }) |name| p.identity_strip |= modBit(map, name);
            }
            p.map_bytes = size;
            p.map_count = generation;
            if (replaces_focused) p.emitted = .empty;
            p.applyMasks();
            if (replaces_focused) {
                // Capacity was admitted before ownership transfer.
                p.queue[p.count] = .{ .surface = p.keyboard_focus.?, .value = .{ .keyboard_map = .{ .generation = generation, .modifiers = p.modifiers } } };
                p.count += 1;
            }
        }

        fn modBit(map: *xkb.struct_xkb_keymap, name: [*:0]const u8) u32 {
            const index = xkb.xkb_keymap_mod_get_index(map, name);
            return if (index < 32) @as(u32, 1) << @intCast(index) else 0;
        }

        fn shortcutModifiers(map: *xkb.struct_xkb_keymap, mask: u32) CoreModifiers {
            return .{
                .shift = mask & modBit(map, "Shift") != 0,
                .control = mask & modBit(map, "Control") != 0,
                .alt = mask & modBit(map, "Mod1") != 0,
                .logo = mask & modBit(map, "Mod4") != 0,
            };
        }

        fn refreshInherited(p: *Self) void {
            if (p.modifiers.sources) |*sources| {
                sources.inherited_down = @intCast(p.keys.count() - p.emitted.count());
            }
        }

        fn applyMasks(p: *Self) void {
            p.modifiers = .{};
            if (p.state) |state| {
                // zig-audit: acknowledge discard
                // reason: XKB returns changed-component bits, not failure; subsequent translation uses the updated state.
                _ = xkb.xkb_state_update_mask(state, p.masks.depressed, p.masks.latched, p.masks.locked, 0, 0, p.masks.group);
                const effective = xkb.xkb_state_serialize_mods(state, xkb.XKB_STATE_MODS_EFFECTIVE);
                const locked = xkb.xkb_state_serialize_mods(state, xkb.XKB_STATE_MODS_LOCKED);
                const map = p.map.?;
                const effective_shortcuts = shortcutModifiers(map, effective);
                p.modifiers = .{
                    .shift = effective_shortcuts.shift,
                    .control = effective_shortcuts.control,
                    .alt = effective_shortcuts.alt,
                    .logo = effective_shortcuts.logo,
                    .caps_lock = locked & modBit(map, "Lock") != 0,
                    .num_lock = locked & modBit(map, "Mod2") != 0,
                    .sources = if (p.extended_keyboard) .{
                        .depressed = shortcutModifiers(map, xkb.xkb_state_serialize_mods(state, xkb.XKB_STATE_MODS_DEPRESSED)),
                        .latched = shortcutModifiers(map, xkb.xkb_state_serialize_mods(state, xkb.XKB_STATE_MODS_LATCHED)),
                        .locked = shortcutModifiers(map, locked),
                    } else null,
                };
                p.refreshInherited();
            }
        }

        fn printable(symbol: u32) ?u21 {
            const scalar = xkb.xkb_keysym_to_utf32(symbol);
            if (scalar < 32 or (scalar >= 127 and scalar <= 159) or scalar > 0x10ffff) return null;
            const value: u21 = @intCast(scalar);
            return if (std.unicode.utf8ValidCodepoint(value)) value else null;
        }

        fn layoutIdentity(p: *Self, code: u32, symbol: u32) ?LayoutIdentity {
            const state = p.identity_state orelse return null;
            const keep = ~p.identity_strip;
            // zig-audit: acknowledge discard
            // reason: The separate query state deliberately removes conventional shortcut/lock masks while preserving group and other selectors.
            _ = xkb.xkb_state_update_mask(state, p.masks.depressed & keep, p.masks.latched & keep, p.masks.locked & keep, 0, 0, p.masks.group);
            const primary = printable(xkb.xkb_state_key_get_one_sym(state, code + 8));
            // zig-audit: acknowledge discard
            // reason: Query the same level selection with only the conventional Shift bit additionally depressed.
            _ = xkb.xkb_state_update_mask(state, (p.masks.depressed & keep) | p.identity_shift, p.masks.latched & keep, p.masks.locked & keep, 0, 0, p.masks.group);
            return .{ .current = printable(symbol), .primary = primary, .shifted = printable(xkb.xkb_state_key_get_one_sym(state, code + 8)) };
        }

        fn resetKeyboard(p: *Self) void {
            p.revokeDataTrigger();
            p.keyboard_focus_sequence +|= 1;
            p.cancelRepeat();
            p.resetCompose();
            p.keyboard_focus = null;
            p.keys = .empty;
            p.emitted = .empty;
            p.masks = .{};
            p.applyMasks();
        }

        fn leaveKeyboard(p: *Self) !void {
            const focus = p.keyboard_focus;
            p.resetKeyboard();
            if (focus) |surface| try p.push(.{ .surface = surface, .value = .keyboard_leave });
        }

        fn ensureCompose(p: *Self) !void {
            if (p.compose != null or p.compose_locale[0] == 0) return;
            const context = xkb.xkb_context_new(xkb.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
            defer xkb.xkb_context_unref(context);
            const table = xkb.xkb_compose_table_new_from_locale(context, &p.compose_locale, xkb.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.ComposeUnavailable;
            defer xkb.xkb_compose_table_unref(table);
            p.compose = xkb.xkb_compose_state_new(table, xkb.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.ComposeState;
        }

        fn resetCompose(p: *Self) void {
            if (p.compose) |compose| xkb.xkb_compose_state_reset(compose);
        }

        fn acceptText(key: *Key, len: i32) !void {
            if (len <= 0) return;
            if (len >= key.text.len) return error.InputTextLimit;
            const bytes = key.text[0..@intCast(len)];
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.InputTextEncoding;
            if (bytes[0] >= 32 and bytes[0] != 127) key.text_len = @intCast(len);
        }

        fn translate(p: *Self, code: u32, serial: ?u32, time: ?u32, pressed: bool, repeated: bool) !Key {
            const state = p.state orelse return error.NoKeymap;
            var key: Key = .{
                .code = code,
                .serial = serial,
                .time = time,
                .pressed = pressed,
                .repeated = repeated,
                .symbol = xkb.xkb_state_key_get_one_sym(state, code + 8),
                .repeatable = xkb.xkb_keymap_key_repeats(p.map.?, code + 8) != 0,
                .modifiers = p.modifiers,
            };
            key.layout = p.layoutIdentity(code, key.symbol);
            if (p.text_input) |owner| if (owner.field) |field| {
                if (p.keyboard_focus) |focus| if (same(focus, field.focus.surface)) {
                    key.ime_field = field.occurrence;
                };
            };
            // A delivered keyboard event is still a real input fact. An
            // enabled text-input object does not prove a provider grab.
            if (!pressed) return key;
            if (key.modifiers.control or key.modifiers.alt or key.modifiers.logo) {
                if (!repeated) p.resetCompose();
                return key;
            }
            // Only real presses advance the compose machine. Ignored
            // keysyms do not consume a pending composition.
            if (!repeated) if (p.compose) |compose| {
                if (xkb.xkb_compose_state_feed(compose, key.symbol) == xkb.XKB_COMPOSE_FEED_ACCEPTED) {
                    switch (xkb.xkb_compose_state_get_status(compose)) {
                        xkb.XKB_COMPOSE_COMPOSING, xkb.XKB_COMPOSE_CANCELLED, xkb.XKB_COMPOSE_COMPOSED => {
                            const status = xkb.xkb_compose_state_get_status(compose);
                            key.compose_consumed = true;
                            key.repeatable = false;
                            p.cancelRepeat();
                            if (status == xkb.XKB_COMPOSE_COMPOSED)
                                try acceptText(&key, xkb.xkb_compose_state_get_utf8(compose, &key.text, key.text.len));
                            if (status != xkb.XKB_COMPOSE_COMPOSING) p.resetCompose();
                            return key;
                        },
                        else => {},
                    }
                }
            };
            try acceptText(&key, xkb.xkb_state_key_get_utf8(state, code + 8, &key.text, key.text.len));
            return key;
        }

        /// Retire both the current repeat and unconsumed press ticket.
        pub fn cancelRepeat(p: *Self) void {
            p.candidate = null;
            p.repeat = null;
        }

        /// Return the armed deadline only when real input does not block it.
        pub fn repeatDeadline(p: *const Self) ?u64 {
            // Do not busy-spin on an expired timer while actual input or
            // a partially received pointer frame still blocks delivery.
            if (p.count != 0 or p.pending_count != 0) return null;
            return if (p.repeat) |held| held.deadline else null;
        }

        /// The caller has consumed a real press and chosen its policy.
        /// One-use ticket, exact surface and current physical occurrence.
        /// Delay starts at the caller's admitted monotonic time; the
        /// maximum rate is explicit caller policy, not a picker rule.
        pub fn armRepeat(p: *Self, event: Event, now: u64, max_rate: u32) !bool {
            if (max_rate == 0) return error.InvalidRepeatLimit;
            const press = p.candidate orelse return false;
            if (event.value != .key) return false;
            const key = event.value.key;
            if (!key.pressed or key.repeated or !key.repeatable or key.compose_consumed or
                key.press_ticket != press.ticket or key.code != press.code or !same(event.surface, press.surface) or
                p.keyboard_focus == null or !same(p.keyboard_focus.?, press.surface) or
                !p.keys.isSet(press.code) or !p.emitted.isSet(press.code) or p.repeat_rate <= 0 or p.state == null)
                return false;
            const delay: u64 = @as(u64, @intCast(p.repeat_delay)) * std.time.ns_per_ms;
            const rate = @min(max_rate, @as(u32, @intCast(p.repeat_rate)));
            const next = std.math.add(u64, now, delay) catch return error.RepeatDeadlineOverflow;
            p.repeat = .{ .press = press, .deadline = next, .interval = @max(1, std.time.ns_per_s / rate) };
            p.candidate = null;
            return true;
        }

        /// Caller services real readiness and queued transitions first.
        /// At most one local repeat, current masks, no compositor serial
        /// or timestamp, no catch-up. Policy is re-evaluated on every tick.
        pub fn advanceRepeat(p: *Self, now: u64, comptime allow: fn (Key) bool) !bool {
            const held = p.repeat orelse return false;
            if (now < held.deadline or p.count != 0 or p.pending_count != 0) return false;
            const press = held.press;
            if (p.keyboard_focus == null or !same(p.keyboard_focus.?, press.surface) or
                !p.keys.isSet(press.code) or !p.emitted.isSet(press.code) or p.state == null)
            {
                p.cancelRepeat();
                return false;
            }
            const key = try p.translate(press.code, null, null, true, true);
            if (!key.repeatable or !allow(key)) {
                p.cancelRepeat();
                return false;
            }
            const next = std.math.add(u64, now, held.interval) catch return error.RepeatDeadlineOverflow;
            try p.push(.{ .surface = press.surface, .value = .{ .key = key } });
            p.repeat.?.deadline = next;
            return true;
        }

        fn onKeyboard(p: *Self, _: *client.Connection, object: wl.Keyboard, event: wl.Keyboard.Event) !void {
            if (p.keyboard == null or p.keyboard.?.stamp != object.stamp) {
                if (event == .keymap) resources.closeOwned(event.keymap.fd);
                return error.KeyboardOccurrence;
            }
            switch (event) {
                .keymap => |m| try p.loadMap(m.fd, m.size, m.format),
                .enter => |e| {
                    try p.leaveKeyboard();
                    if (!p.target(e.surface, true)) return;
                    if (e.keys.len % 4 != 0 or e.keys.len > max_keys * 4) return error.KeyArray;
                    try p.ensureCompose();
                    p.keyboard_focus = e.surface;
                    var i: usize = 0;
                    while (i < e.keys.len) : (i += 4) {
                        const code = std.mem.readInt(u32, e.keys[i..][0..4], @import("builtin").cpu.arch.endian());
                        if (code < max_keys) p.keys.set(code);
                    }
                    p.refreshInherited();
                    try p.push(.{ .surface = e.surface, .value = .{ .keyboard_enter = e.serial } });
                },
                .leave => |e| if (p.keyboard_focus) |surface| {
                    if (same(surface, e.surface)) try p.leaveKeyboard();
                },
                .modifiers => |e| {
                    p.masks = .{ .depressed = e.mods_depressed, .latched = e.mods_latched, .locked = e.mods_locked, .group = e.group };
                    p.applyMasks();
                    if (p.extended_keyboard) if (p.keyboard_focus) |surface| {
                        try p.push(.{ .surface = surface, .value = .{ .modifiers = p.modifiers } });
                    };
                },
                .repeat_info => |e| {
                    if (e.rate < 0 or e.delay < 0) return error.InvalidRepeatInfo;
                    p.cancelRepeat();
                    p.repeat_rate = e.rate;
                    p.repeat_delay = e.delay;
                },
                .key => |e| {
                    const surface = p.keyboard_focus orelse return;
                    if (e.key >= max_keys) return;
                    if (p.state == null) return error.NoKeymap;
                    switch (e.state) {
                        .pressed => {
                            if (p.keys.isSet(e.key)) return;
                            p.keys.set(e.key);
                            p.emitted.set(e.key);
                        },
                        .released => {
                            if (!p.keys.isSet(e.key)) return;
                            p.keys.unset(e.key);
                            if (p.candidate) |press| if (press.code == e.key) {
                                p.candidate = null;
                            };
                            if (p.repeat) |held| if (held.press.code == e.key) {
                                p.repeat = null;
                            };
                            if (!p.emitted.isSet(e.key)) {
                                // Inherited release changes provenance even
                                // when another key retains the aggregate mask.
                                p.refreshInherited();
                                if (p.extended_keyboard) try p.push(.{ .surface = surface, .value = .{ .inherited_release = p.modifiers } });
                                return;
                            }
                            p.emitted.unset(e.key);
                        },
                        else => return,
                    }
                    var key = try p.translate(e.key, e.serial, e.time, e.state == .pressed, false);
                    if (key.pressed and key.repeatable and !key.compose_consumed and p.repeat_rate > 0) {
                        p.press_sequence = std.math.add(u64, p.press_sequence, 1) catch return error.PressIdentityExhausted;
                        key.press_ticket = p.press_sequence;
                        p.candidate = .{ .surface = surface, .code = e.key, .ticket = key.press_ticket };
                    }
                    const ticket = try p.issueDataTicket(surface);
                    const fact: Event = .{ .surface = surface, .data_ticket = ticket, .value = .{ .key = key } };
                    try p.recordActivation(fact);
                    try p.push(fact);
                },
            }
        }

        /// Return the exact live pointer-enter authority.
        pub fn cursorFocus(p: *const Self) ?cursor.Focus {
            return .{ .surface = p.pointer_focus orelse return null, .pointer = p.pointer orelse return null, .serial = p.pointer_serial orelse return null, .occurrence = p.pointer_sequence };
        }

        /// Admit a cursor choice only for the current exact focus occurrence.
        pub fn setCursor(p: *Self, conn: *client.Connection, focus: cursor.Focus, choice: cursor.Choice) !void {
            const current = p.cursorFocus() orelse return error.StaleCursorFocus;
            if (!same(current.surface, focus.surface) or current.pointer.id != focus.pointer.id or
                current.pointer.stamp != focus.pointer.stamp or current.serial != focus.serial or
                current.occurrence != focus.occurrence) return error.StaleCursorFocus;
            try p.cursor.show(conn, current, choice);
        }

        fn resetPointer(p: *Self) void {
            p.revokeDataTrigger();
            p.cursor.forgetFocus();
            p.pointer_focus = null;
            p.pointer_serial = null;
            p.buttons = .empty;
            p.clicks = .{};
            p.grab = null;
            p.grab_blocked = false;
        }

        fn leavePointer(p: *Self) !void {
            const focus = p.pointer_focus;
            p.resetPointer();
            if (focus) |surface| try p.stagePointer(.{ .surface = surface, .value = .pointer_leave });
        }

        fn onPointer(p: *Self, conn: *client.Connection, object: wl.Pointer, event: wl.Pointer.Event) !void {
            if (p.pointer == null or p.pointer.?.stamp != object.stamp) return error.PointerOccurrence;
            switch (event) {
                .enter => |e| {
                    try p.leavePointer();
                    if (!p.target(e.surface, false)) return;
                    p.pointer_focus = e.surface;
                    p.pointer_serial = e.serial;
                    p.pointer_sequence = std.math.add(u64, p.pointer_sequence, 1) catch return error.PointerIdentityExhausted;
                    if (p.cursor.mode != .disabled) try p.cursor.show(conn, p.cursorFocus().?, .default);
                    p.point = .{ .x = e.surface_x, .y = e.surface_y };
                    try p.stagePointer(.{ .surface = e.surface, .value = .{ .pointer_enter = .{ .serial = e.serial, .at = p.point } } });
                },
                .leave => |e| if (p.pointer_focus) |surface| {
                    if (same(surface, e.surface)) try p.leavePointer();
                },
                .motion => |e| if (p.pointer_focus) |surface| {
                    p.point = .{ .x = e.surface_x, .y = e.surface_y };
                    p.clicks.motion(p.point);
                    try p.stagePointer(.{ .surface = surface, .value = .{ .motion = .{ .time = e.time, .at = p.point } } });
                },
                .button => |e| if (p.pointer_focus) |surface| {
                    if (e.button < 272 or e.button >= 272 + max_buttons) {
                        p.grab = null;
                        p.clicks = .{};
                        p.revokeActivation();
                        p.grab_blocked = true;
                        return;
                    }
                    const index = e.button - 272;
                    var grab_ticket: u64 = 0;
                    var drag_eligible = false;
                    var clicks: u8 = 0;
                    switch (e.state) {
                        .pressed => {
                            if (p.buttons.isSet(index)) return;
                            p.grab = null;
                            const binding = &p.selections.clipboard;
                            if (index == 0 and p.buttons.count() == 0 and !p.grab_blocked) {
                                p.trigger_sequence = std.math.add(u64, p.trigger_sequence, 1) catch return error.IdentityExhausted;
                                grab_ticket = p.trigger_sequence;
                                drag_eligible = binding.lease != 0 and !binding.removed;
                                p.grab = .{ .id = .{ .surface = surface, .ticket = grab_ticket }, .serial = e.serial, .drag_eligible = drag_eligible };
                            }
                            clicks = p.clicks.press(e.button, e.time, p.point, p.modifiers, p.buttons.count() == 0 and !p.grab_blocked);
                            p.buttons.set(index);
                        },
                        .released => {
                            if (!p.buttons.isSet(index)) return;
                            p.grab = null;
                            p.buttons.unset(index);
                        },
                        else => return,
                    }
                    const ticket = try p.issueDataTicket(surface);
                    const fact: Event = .{ .surface = surface, .data_ticket = ticket, .value = .{ .button = .{ .serial = e.serial, .time = e.time, .code = e.button, .pressed = e.state == .pressed, .at = p.point, .clicks = clicks, .grab_ticket = grab_ticket, .drag_eligible = drag_eligible } } };
                    try p.recordActivation(fact);
                    try p.stagePointer(fact);
                },
                .axis => |e| if (p.pointer_focus) |surface| {
                    p.clicks = .{};
                    try p.stagePointer(.{ .surface = surface, .value = .{ .axis = .{ .time = e.time, .axis = e.axis, .value = e.value } } });
                },
                .axis_source => |e| if (p.pointer_focus) |surface| try p.stagePointer(.{ .surface = surface, .value = .{ .axis_source = e.axis_source } }),
                .axis_stop => |e| if (p.pointer_focus) |surface| try p.stagePointer(.{ .surface = surface, .value = .{ .axis_stop = .{ .time = e.time, .axis = e.axis } } }),
                .axis_discrete => |e| if (p.pointer_focus) |surface| try p.stagePointer(.{ .surface = surface, .value = .{ .axis_discrete = .{ .axis = e.axis, .steps = e.discrete } } }),
                .axis_value120 => |e| if (p.pointer_focus) |surface| try p.stagePointer(.{ .surface = surface, .value = .{ .axis_value120 = .{ .axis = e.axis, .units = e.value120 } } }),
                .frame => try p.publishPointer(),
                else => {}, // versions beyond v8 are not negotiated.
            }
        }
    };
}
