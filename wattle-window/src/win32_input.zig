//! Ordered Win32 input facts, bounded per HWND. The OS owns translation and
//! repeat; applications own shortcuts, editing and gesture policy.
const std = @import("std");
const win32 = @import("win32-abi");
const ime = @import("win32_ime.zig");
const Handle = std.os.windows.HANDLE;

/// Maximum unread input events retained per surface.
pub const max_events: u16 = 128;

/// Overflow or malformed input invalidates the pending occurrence inventory.
pub const Error = ime.Error || error{
    InputOverflow,
    InputMessage,
    InputEncoding,
    KeyboardState,
    KeyboardTranslation,
    PointerTracking,
    PointerCaptureBusy,
    PointerCaptureUnavailable,
    PointerNotCaptured,
};

/// Client-local physical pixel coordinates, including captured negative positions.
pub const Point = struct { x: i32, y: i32 };

/// Win32's keyboard state snapshot, not a count of physical key transitions.
pub const Modifiers = packed struct(u16) {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    logo: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,
    left_shift: bool = false,
    right_shift: bool = false,
    left_control: bool = false,
    right_control: bool = false,
    left_alt: bool = false,
    right_alt: bool = false,
    left_super: bool = false,
    right_super: bool = false,
    reserved: u2 = 0,
};

/// Unlocked printable identities queried from the selected keyboard layout.
/// Null identifies a dead, non-printable or multi-scalar mapping.
pub const LayoutIdentity = struct { primary: ?u21, shifted: ?u21 };

/// The actual virtual key, scan code and status flags of one key message.
pub const Key = struct {
    virtual_key: u8,
    /// MapVirtualKeyW's unshifted virtual-key character, excluding dead keys.
    unshifted: ?u21,
    scan_code: u8,
    extended: bool,
    pressed: bool,
    previously_down: bool,
    system: bool,
    alt_context: bool,
    /// The native window action or Alt-number entry owns this occurrence.
    system_owned: bool = false,
    repeat_count: u16,
    modifiers: Modifiers,
    layout: ?LayoutIdentity = null,
    text: [64]u8 = undefined,
    text_len: u8 = 0,
    compose_consumed: bool = false,

    /// Borrow only this key's locally translated UTF-8.
    pub fn utf8(self: *const Key) []const u8 {
        std.debug.assert(self.text_len <= self.text.len);
        return self.text[0..self.text_len];
    }
};

/// Native source of a character fact. Managed compositions arrive as markers.
pub const TextSource = enum { character, system, ime, unichar };
/// One Unicode scalar and the repeat count of its character message.
pub const Text = struct { scalar: u21, repeat_count: u16, source: TextSource = .character };

/// The exact low-word MK_* facts delivered with Win32 mouse messages.
pub const PointerKeys = packed struct(u16) {
    left: bool = false,
    right: bool = false,
    shift: bool = false,
    control: bool = false,
    middle: bool = false,
    x1: bool = false,
    x2: bool = false,
    reserved: u9 = 0,
};

/// A position paired with the native message's button/modifier snapshot.
pub const Pointer = struct { position: Point, keys: PointerKeys };
/// Win32's five conventional mouse buttons.
pub const Button = enum { left, right, middle, x1, x2 };
/// A button transition; double-click messages report the second press.
pub const ButtonEvent = struct {
    pointer: Pointer,
    button: Button,
    pressed: bool,
    clicks: u8,
};
/// Raw signed Windows wheel delta, in WHEEL_DELTA units (120 per detent).
pub const Wheel = struct { pointer: Pointer, horizontal: bool, delta: i16 };

/// Ordered input messages. System characters are separate from committed text.
pub const Event = union(enum) {
    focus: bool,
    layout_changed,
    key: Key,
    text: Text,
    system_character: Text,
    pointer_move: Pointer,
    pointer_button: ButtonEvent,
    pointer_leave,
    wheel: Wheel,
    capture_lost,
    ime: ime.Marker,
};

/// Current thread focus/capture and keyboard state, used after invalidation.
pub const Snapshot = struct { focused: bool, captured: bool, modifiers: Modifiers };

const HighSurrogate = struct { unit: u16, repeat_count: u16, kind: TextSource };

/// Internal per-surface bounded input owner. No pointers into message storage
/// or heap allocation are retained by a callback.
pub const State = struct {
    events: [max_events]Event = undefined,
    head: u16 = 0,
    count: u16 = 0,
    failure: ?Error = null,
    high: ?HighSurrogate = null,
    tracking_leave: bool = false,

    /// Deliver an event or explicitly invalidate the whole unread queue.
    pub fn next(self: *State) Error!?Event {
        std.debug.assert(self.head < max_events);
        std.debug.assert(self.count <= max_events);
        if (self.failure) |failure| {
            self.head = 0;
            self.count = 0;
            self.high = null;
            self.failure = null;
            return failure;
        }
        if (self.count == 0) return null;
        const event = self.events[self.head];
        self.head = (self.head + 1) % max_events;
        self.count -= 1;
        return event;
    }

    /// Invalidate the unread queue with the first reported failure.
    pub fn fail(self: *State, failure: Error) void {
        if (self.failure == null) self.failure = failure;
    }

    /// Publish the composition marker in native message order.
    pub fn publishIme(self: *State, marker: ime.Marker) bool {
        self.push(.{ .ime = marker });
        return self.failure == null;
    }

    fn push(self: *State, event: Event) void {
        std.debug.assert(self.head < max_events);
        std.debug.assert(self.count <= max_events);
        if (self.failure != null) return;
        if (self.count == max_events) {
            self.fail(error.InputOverflow);
            return;
        }
        const index = (self.head + self.count) % max_events;
        self.events[index] = event;
        self.count += 1;
    }

    fn focus(self: *State, focused: bool) void {
        // A split surrogate is scoped to the keyboard focus occurrence.
        self.high = null;
        self.push(.{ .focus = focused });
    }

    fn character(self: *State, value: usize, repetitions: u16, kind: TextSource) void {
        if (self.failure != null) return;
        if (repetitions == 0) {
            self.fail(error.InputMessage);
            return;
        }
        if (kind == .unichar) {
            if (self.high != null or value > 0x10ffff or (value >= 0xd800 and value <= 0xdfff)) {
                self.fail(error.InputEncoding);
                return;
            }
            self.publishScalar(@intCast(value), repetitions, kind);
            return;
        }
        const unit = std.math.cast(u16, value) orelse {
            self.fail(error.InputEncoding);
            return;
        };
        if (self.high) |pending| {
            self.high = null;
            if (unit < 0xdc00 or unit > 0xdfff or pending.repeat_count != repetitions or pending.kind != kind) {
                self.fail(error.InputEncoding);
                return;
            }
            const scalar = 0x10000 + (@as(u21, pending.unit - 0xd800) << 10) + (unit - 0xdc00);
            self.publishScalar(scalar, repetitions, kind);
        } else if (unit >= 0xd800 and unit <= 0xdbff) {
            self.high = .{ .unit = unit, .repeat_count = repetitions, .kind = kind };
        } else if (unit >= 0xdc00 and unit <= 0xdfff) {
            self.fail(error.InputEncoding);
        } else {
            self.publishScalar(unit, repetitions, kind);
        }
    }

    fn publishScalar(self: *State, scalar: u21, repetitions: u16, source: TextSource) void {
        std.debug.assert(scalar <= 0x10ffff);
        std.debug.assert(scalar < 0xd800 or scalar > 0xdfff);
        std.debug.assert(repetitions != 0);
        const text: Text = .{ .scalar = scalar, .repeat_count = repetitions, .source = source };
        self.push(if (source == .system) .{ .system_character = text } else .{ .text = text });
    }

    /// Receive the exact window-procedure message. Null retains default Win32
    /// behavior, including Alt+F4, system menu and native IME processing.
    pub fn message(self: *State, hwnd: Handle, kind: u32, wparam: usize, lparam: isize, translation: ?*Translation, alt_number_active: bool) ?isize {
        const payload: u32 = @truncate(@as(usize, @bitCast(lparam)));
        switch (kind) {
            win32.WM_SETFOCUS, win32.WM_KILLFOCUS => self.focus(kind == win32.WM_SETFOCUS),
            win32.WM_INPUTLANGCHANGE => {
                self.high = null;
                self.push(.layout_changed);
            },
            win32.WM_KEYDOWN, win32.WM_KEYUP, win32.WM_SYSKEYDOWN, win32.WM_SYSKEYUP => {
                if (self.failure != null) return null;
                const state = keyboardState() catch |failure| {
                    self.fail(failure);
                    return null;
                };
                var key = decodeKey(kind, wparam, payload, decodeModifiers(&state)) catch |failure| {
                    self.fail(failure);
                    return null;
                };
                if (alt_number_active and !usesNativeTranslation(key.virtual_key)) key.system_owned = true;
                if (translation) |owner| {
                    owner.translate(hwnd, &key, &state) catch |failure| {
                        self.fail(failure);
                        return null;
                    };
                }
                self.push(.{ .key = key });
            },
            win32.WM_CHAR, win32.WM_SYSCHAR => {
                self.character(wparam, @truncate(payload), if (kind == win32.WM_SYSCHAR) .system else .character);
                if (kind == win32.WM_CHAR) return 0;
            },
            win32.WM_UNICHAR => {
                if (wparam == win32.UNICODE_NOCHAR) return 1;
                self.character(wparam, @truncate(payload), .unichar);
                return 0;
            },
            win32.WM_IME_CHAR => {
                // Unicode windows receive committed IME UTF-16 units here.
                // Consume once rather than asking the default procedure to translate again.
                self.character(wparam, @truncate(payload), .ime);
                return 0;
            },
            win32.WM_DEADCHAR, win32.WM_SYSDEADCHAR => {
                if (self.high != null) self.fail(error.InputEncoding);
            },
            win32.WM_MOUSEMOVE => {
                if (!self.tracking_leave) {
                    var track: win32.TRACKMOUSEEVENT = .{
                        .cbSize = @sizeOf(win32.TRACKMOUSEEVENT),
                        .dwFlags = win32.TME_LEAVE,
                        .hwndTrack = hwnd,
                        .dwHoverTime = 0,
                    };
                    if (win32.TrackMouseEvent(&track) == 0) {
                        self.fail(error.PointerTracking);
                    } else {
                        self.tracking_leave = true;
                    }
                }
                self.push(.{ .pointer_move = pointer(wparam, payload) });
                return 0;
            },
            win32.WM_MOUSELEAVE => {
                if (self.tracking_leave) {
                    self.tracking_leave = false;
                    self.push(.pointer_leave);
                }
                return 0;
            },
            win32.WM_LBUTTONDOWN,
            win32.WM_LBUTTONUP,
            win32.WM_LBUTTONDBLCLK,
            win32.WM_RBUTTONDOWN,
            win32.WM_RBUTTONUP,
            win32.WM_RBUTTONDBLCLK,
            win32.WM_MBUTTONDOWN,
            win32.WM_MBUTTONUP,
            win32.WM_MBUTTONDBLCLK,
            win32.WM_XBUTTONDOWN,
            win32.WM_XBUTTONUP,
            win32.WM_XBUTTONDBLCLK,
            => {
                const button = decodeButton(kind, wparam, payload) catch |failure| {
                    self.fail(failure);
                    return 0;
                };
                self.push(.{ .pointer_button = button });
                return if (button.button == .x1 or button.button == .x2) 1 else 0;
            },
            win32.WM_MOUSEWHEEL, win32.WM_MOUSEHWHEEL => {
                var wheel = decodeWheel(kind, wparam, payload);
                var position: win32.POINT = .{ .x = wheel.pointer.position.x, .y = wheel.pointer.position.y };
                if (win32.ScreenToClient(hwnd, &position) == 0) {
                    self.fail(error.InputMessage);
                    return 0;
                }
                wheel.pointer.position = .{ .x = position.x, .y = position.y };
                self.push(.{ .wheel = wheel });
                return 0;
            },
            win32.WM_CAPTURECHANGED => self.push(.capture_lost),
            else => {},
        }
        return null;
    }
};

comptime {
    std.debug.assert(max_events <= std.math.maxInt(u16) / 2);
    std.debug.assert(@sizeOf(State) <= 16 * 1024);
}

/// Observe actual thread focus, capture and queued modifier state.
pub fn snapshot(hwnd: Handle) Error!Snapshot {
    return .{ .focused = win32.GetFocus() == hwnd, .captured = win32.GetCapture() == hwnd, .modifiers = decodeModifiers(&(try keyboardState())) };
}

/// Capture only the foreground toplevel, refusing another HWND's capture on this thread.
pub fn capture(hwnd: Handle) Error!void {
    if (win32.GetCapture()) |current| {
        if (current == hwnd) return;
        return error.PointerCaptureBusy;
    }
    if (win32.GetForegroundWindow() != hwnd) return error.PointerCaptureUnavailable;
    // zig-audit: acknowledge discard
    // reason: SetCapture returns the previous capture; GetCapture verifies the exact admitted HWND.
    _ = win32.SetCapture(hwnd);
    if (win32.GetCapture() != hwnd) return error.PointerCaptureUnavailable;
}

/// Release exactly this HWND's capture, leaving another owner's capture alone.
pub fn release(hwnd: Handle) Error!void {
    if (win32.GetCapture() != hwnd) return error.PointerNotCaptured;
    if (win32.ReleaseCapture() == 0) return error.PointerCaptureUnavailable;
}

fn keyboardState() Error![256]u8 {
    var state: [256]u8 = undefined;
    if (win32.GetKeyboardState(&state) == 0) return error.KeyboardState;
    return state;
}

const translation_units = 16;
const no_state_change = 4;
const empty_keyboard: [256]u8 = @splat(0);

/// The display owns the thread's direct dead-key occurrence. Native IME and
/// reserved system messages retain TranslateMessage. Other queued Alt chords
/// use read-only translation so they cannot advance the native Alt-number state.
/// A sent key message cannot authorize translated text.
pub const Translation = struct {
    dead: ?struct { hwnd: Handle, layout: win32.HKL, retiring: bool = false } = null,

    /// Retire a locally pending dead key without emitting its spacing form.
    pub fn cancel(self: *Translation, hwnd: Handle) Error!void {
        const pending = self.dead orelse return;
        if (pending.hwnd != hwnd) return;
        self.dead.?.retiring = true;
        var units: [translation_units]u16 = undefined;
        for (0..4) |_| {
            if (win32.ToUnicodeEx(win32.VK_SPACE, 0x39, &empty_keyboard, &units, units.len, 0, pending.layout) > 0) {
                self.dead = null;
                return;
            }
        }
        return error.KeyboardTranslation;
    }

    fn translate(self: *Translation, hwnd: Handle, key: *Key, state: *const [256]u8) Error!void {
        std.debug.assert(key.pressed);
        std.debug.assert(!key.system_owned);
        if (key.system) try self.cancel(hwnd);
        const layout = win32.GetKeyboardLayout(0) orelse return error.KeyboardState;
        if (self.dead) |pending| {
            if (pending.hwnd != hwnd or pending.layout != layout or pending.retiring) try self.cancel(pending.hwnd);
        }
        const composing = self.dead != null;
        var units: [translation_units]u16 = undefined;
        const count = win32.ToUnicodeEx(key.virtual_key, key.scan_code, state, &units, units.len, if (key.system) no_state_change else 0, layout);
        if (count < 0) {
            if (key.system) return;
            self.dead = .{ .hwnd = hwnd, .layout = layout };
            key.compose_consumed = true;
            key.layout = null;
            return;
        }
        if (count > 0) {
            self.dead = null;
            if (count > units.len) return error.KeyboardTranslation;
            if (composing) key.compose_consumed = true;
            try acceptTranslation(key, units[0..@intCast(count)]);
        }
        // Query after the real translation has consumed any pending native
        // character. Never inspect layout identities inside a dead occurrence.
        if (!composing) {
            var shifted = empty_keyboard;
            shifted[win32.VK_SHIFT] = 0x80;
            shifted[win32.VK_LSHIFT] = 0x80;
            key.layout = .{
                .primary = try queryIdentity(key, layout, &empty_keyboard),
                .shifted = try queryIdentity(key, layout, &shifted),
            };
        }
    }
};

fn queryIdentity(key: *const Key, layout: win32.HKL, state: *const [256]u8) Error!?u21 {
    var units: [translation_units]u16 = undefined;
    const count = win32.ToUnicodeEx(key.virtual_key, key.scan_code, state, &units, units.len, no_state_change, layout);
    if (count <= 0) return null;
    if (count > units.len) return error.KeyboardTranslation;
    var iter = std.unicode.Utf16LeIterator.init(units[0..@intCast(count)]);
    const scalar = (iter.nextCodepoint() catch return error.InputEncoding) orelse return null;
    if ((iter.nextCodepoint() catch return error.InputEncoding) != null) return null;
    return if (printable(scalar)) scalar else null;
}

fn printable(scalar: u21) bool {
    return scalar >= 32 and !(scalar >= 127 and scalar <= 159);
}

fn acceptTranslation(key: *Key, units: []const u16) Error!void {
    std.debug.assert(units.len <= translation_units);
    std.debug.assert(key.text_len == 0);
    var iter = std.unicode.Utf16LeIterator.init(units);
    for (0..units.len) |_| {
        const scalar = (iter.nextCodepoint() catch return error.InputEncoding) orelse break;
        if (!printable(scalar)) continue;
        const size = std.unicode.utf8Encode(scalar, key.text[key.text_len..]) catch return error.InputEncoding;
        key.text_len += size;
    }
}

/// Native Alt-number entry starts at a nonextended digit position or
/// keypad Plus (Windows also supports optional hexadecimal Alt entry).
pub fn startsNativeAltNumber(virtual_key: usize, payload: u32) bool {
    if (payload & (1 << 29) == 0) return false;
    if (virtual_key >= win32.VK_NUMPAD0 and virtual_key <= win32.VK_NUMPAD9) return true;
    if (virtual_key == win32.VK_ADD) return true;
    if (payload & (1 << 24) != 0) return false;
    const scan: u8 = @truncate(payload >> 16);
    return switch (scan) {
        0x47...0x49, 0x4b...0x4d, 0x4f...0x53 => true,
        else => false,
    };
}

/// Windows owns these Alt system commands and native numeric entry.
pub fn systemOwned(virtual_key: usize, payload: u32) bool {
    if (payload & (1 << 29) == 0) return false;
    if (startsNativeAltNumber(virtual_key, payload)) return true;
    return switch (virtual_key) {
        win32.VK_F4, win32.VK_SPACE, win32.VK_TAB, win32.VK_ESCAPE, win32.VK_F6, win32.VK_SNAPSHOT => true,
        else => false,
    };
}

/// Keys that must retain native message translation even with a closed IME.
pub fn usesNativeTranslation(virtual_key: usize) bool {
    return switch (virtual_key) {
        win32.VK_SHIFT,
        win32.VK_LSHIFT,
        win32.VK_RSHIFT,
        win32.VK_CONTROL,
        win32.VK_LCONTROL,
        win32.VK_RCONTROL,
        win32.VK_MENU,
        win32.VK_LMENU,
        win32.VK_RMENU,
        win32.VK_LWIN,
        win32.VK_RWIN,
        win32.VK_CAPITAL,
        win32.VK_NUMLOCK,
        win32.VK_SCROLL,
        win32.VK_PROCESSKEY,
        win32.VK_PACKET,
        win32.VK_KANA,
        win32.VK_KANJI,
        win32.VK_CONVERT,
        win32.VK_NONCONVERT,
        win32.VK_MODECHANGE,
        => true,
        else => false,
    };
}

/// IMM reports keyboard layouts through the compatibility provider too.
/// The focused context's open state governs native translation ownership.
pub fn imeOpen(hwnd: Handle) Error!bool {
    const context = win32.ImmGetContext(hwnd) orelse return false;
    const open = win32.ImmGetOpenStatus(context) != 0;
    if (win32.ImmReleaseContext(hwnd, context) == 0) return error.KeyboardState;
    return open;
}

comptime {
    std.debug.assert(translation_units * 3 <= @sizeOf(@FieldType(Key, "text")));
}

fn decodeModifiers(state: *const [256]u8) Modifiers {
    return .{
        .shift = state[win32.VK_SHIFT] & 0x80 != 0,
        .control = state[win32.VK_CONTROL] & 0x80 != 0,
        .alt = state[win32.VK_MENU] & 0x80 != 0,
        .logo = (state[win32.VK_LWIN] | state[win32.VK_RWIN]) & 0x80 != 0,
        .caps_lock = state[win32.VK_CAPITAL] & 1 != 0,
        .num_lock = state[win32.VK_NUMLOCK] & 1 != 0,
        .left_shift = state[win32.VK_LSHIFT] & 0x80 != 0,
        .right_shift = state[win32.VK_RSHIFT] & 0x80 != 0,
        .left_control = state[win32.VK_LCONTROL] & 0x80 != 0,
        .right_control = state[win32.VK_RCONTROL] & 0x80 != 0,
        .left_alt = state[win32.VK_LMENU] & 0x80 != 0,
        .right_alt = state[win32.VK_RMENU] & 0x80 != 0,
        .left_super = state[win32.VK_LWIN] & 0x80 != 0,
        .right_super = state[win32.VK_RWIN] & 0x80 != 0,
    };
}

fn unshiftedCharacter(virtual_key: u8) ?u21 {
    const mapped = win32.MapVirtualKeyW(virtual_key, win32.MAPVK_VK_TO_CHAR);
    // The high bit marks a dead key; committed text arrives separately.
    if (mapped == 0 or mapped & 0x80000000 != 0) return null;
    const scalar = std.math.cast(u21, mapped) orelse return null;
    return if (std.unicode.utf8ValidCodepoint(scalar)) scalar else null;
}

fn decodeKey(kind: u32, wparam: usize, payload: u32, snapshot_value: Modifiers) Error!Key {
    const virtual_key = std.math.cast(u8, wparam) orelse return error.InputMessage;
    const pressed = kind == win32.WM_KEYDOWN or kind == win32.WM_SYSKEYDOWN;
    const previously_down = payload & (1 << 30) != 0;
    const transition_up = payload & (1 << 31) != 0;
    const repeats: u16 = @truncate(payload);
    // An IME-consumed press can produce a release with bit 30 clear.
    // Preserve the actual previous-state bit independently of the transition.
    if (pressed == transition_up or repeats == 0 or (!pressed and repeats != 1))
        return error.InputMessage;
    return .{
        .virtual_key = virtual_key,
        .unshifted = unshiftedCharacter(virtual_key),
        .scan_code = @truncate(payload >> 16),
        .extended = payload & (1 << 24) != 0,
        .pressed = pressed,
        .previously_down = previously_down,
        .system = kind == win32.WM_SYSKEYDOWN or kind == win32.WM_SYSKEYUP,
        .alt_context = payload & (1 << 29) != 0,
        .system_owned = (kind == win32.WM_SYSKEYDOWN or kind == win32.WM_SYSKEYUP) and systemOwned(virtual_key, payload),
        .repeat_count = repeats,
        .modifiers = snapshot_value,
    };
}

fn signedWord(value: u16) i16 {
    return @bitCast(value);
}

fn pointer(wparam: usize, payload: u32) Pointer {
    return .{
        .position = .{ .x = signedWord(@truncate(payload)), .y = signedWord(@truncate(payload >> 16)) },
        .keys = @bitCast(@as(u16, @truncate(wparam))),
    };
}

fn decodeButton(kind: u32, wparam: usize, payload: u32) Error!ButtonEvent {
    const button: Button = switch (kind) {
        win32.WM_LBUTTONDOWN, win32.WM_LBUTTONUP, win32.WM_LBUTTONDBLCLK => .left,
        win32.WM_RBUTTONDOWN, win32.WM_RBUTTONUP, win32.WM_RBUTTONDBLCLK => .right,
        win32.WM_MBUTTONDOWN, win32.WM_MBUTTONUP, win32.WM_MBUTTONDBLCLK => .middle,
        win32.WM_XBUTTONDOWN, win32.WM_XBUTTONUP, win32.WM_XBUTTONDBLCLK => switch (@as(u16, @truncate(wparam >> 16))) {
            win32.XBUTTON1 => .x1,
            win32.XBUTTON2 => .x2,
            else => return error.InputMessage,
        },
        else => return error.InputMessage,
    };
    const pressed = switch (kind) {
        win32.WM_LBUTTONUP, win32.WM_RBUTTONUP, win32.WM_MBUTTONUP, win32.WM_XBUTTONUP => false,
        else => true,
    };
    const clicks: u8 = switch (kind) {
        win32.WM_LBUTTONDBLCLK, win32.WM_RBUTTONDBLCLK, win32.WM_MBUTTONDBLCLK, win32.WM_XBUTTONDBLCLK => 2,
        else => 1,
    };
    return .{ .pointer = pointer(wparam, payload), .button = button, .pressed = pressed, .clicks = clicks };
}

fn decodeWheel(kind: u32, wparam: usize, payload: u32) Wheel {
    return .{
        .pointer = pointer(wparam, payload),
        .horizontal = kind == win32.WM_MOUSEHWHEEL,
        .delta = signedWord(@truncate(wparam >> 16)),
    };
}

test "bounded input queue wraps and reports invalidation before any partial delivery" {
    var input: State = .{};
    for (0..max_events) |i| input.publishScalar(@intCast(i), 1, .character);
    for (0..max_events / 2) |i| try std.testing.expectEqual(@as(u21, @intCast(i)), (try input.next()).?.text.scalar);
    for (0..max_events / 2) |i| input.publishScalar(@intCast(max_events + i), 1, .character);
    for (max_events / 2..max_events + max_events / 2) |i| try std.testing.expectEqual(@as(u21, @intCast(i)), (try input.next()).?.text.scalar);
    try std.testing.expect((try input.next()) == null);
    for (0..max_events + 1) |_| input.push(.pointer_leave);
    try std.testing.expectError(error.InputOverflow, input.next());
    try std.testing.expect((try input.next()) == null);
    input.focus(true);
    try std.testing.expect((try input.next()).?.focus);
}

test "UTF-16 and UTF-32 character facts retain order, pairing and repeat counts" {
    var input: State = .{};
    input.character('a', 3, .character);
    input.character(0xd83e, 2, .character);
    input.character(0xdd89, 2, .character);
    input.character(0x1f642, 1, .unichar);
    input.character('x', 1, .system);
    input.character(0x3042, 1, .ime);
    try std.testing.expectEqual(Text{ .scalar = 'a', .repeat_count = 3 }, (try input.next()).?.text);
    try std.testing.expectEqual(Text{ .scalar = 0x1f989, .repeat_count = 2 }, (try input.next()).?.text);
    try std.testing.expectEqual(Text{ .scalar = 0x1f642, .repeat_count = 1, .source = .unichar }, (try input.next()).?.text);
    try std.testing.expectEqual(Text{ .scalar = 'x', .repeat_count = 1, .source = .system }, (try input.next()).?.system_character);
    try std.testing.expectEqual(Text{ .scalar = 0x3042, .repeat_count = 1, .source = .ime }, (try input.next()).?.text);
    try std.testing.expect((try input.next()) == null);
}

test "invalid surrogate pairs and focus boundaries cannot invent committed text" {
    var input: State = .{};
    input.character(0xdc00, 1, .character);
    try std.testing.expectError(error.InputEncoding, input.next());
    input.character(0xd800, 1, .character);
    input.character('a', 1, .character);
    try std.testing.expectError(error.InputEncoding, input.next());
    input.character(0xd800, 1, .character);
    input.character(0xdc00, 2, .character);
    try std.testing.expectError(error.InputEncoding, input.next());
    input.character(0xd800, 1, .character);
    input.focus(false);
    try std.testing.expect(!(try input.next()).?.focus);
    try std.testing.expect((try input.next()) == null);
    input.character(0xd800, 1, .ime);
    input.character(0xdc00, 1, .character);
    try std.testing.expectError(error.InputEncoding, input.next());
    input.character(0xd83e, 1, .ime);
    input.character(0xdd89, 1, .ime);
    try std.testing.expectEqual(@as(u21, 0x1f989), (try input.next()).?.text.scalar);
    input.character(0x110000, 1, .unichar);
    try std.testing.expectError(error.InputEncoding, input.next());
    input.character('a', 0, .character);
    try std.testing.expectError(error.InputMessage, input.next());
}

test "Win32 key and pointer messages preserve signed positions and native identities" {
    const flags: Modifiers = .{ .alt = true, .caps_lock = true };
    const key = try decodeKey(win32.WM_SYSKEYDOWN, win32.VK_MENU, (1 << 30) | (1 << 29) | (1 << 24) | (0x38 << 16) | 3, flags);
    try std.testing.expect(key.system and key.alt_context and key.extended and key.previously_down and key.pressed);
    try std.testing.expectEqual(@as(u16, 3), key.repeat_count);
    try std.testing.expectEqual(@as(u8, 0x38), key.scan_code);
    try std.testing.expectEqual(flags, key.modifiers);
    try std.testing.expectError(error.InputMessage, decodeKey(win32.WM_KEYUP, 'A', 1, .{}));
    const ime_release = try decodeKey(win32.WM_KEYUP, win32.VK_SPACE, 0x80390001, .{});
    try std.testing.expect(!ime_release.pressed and !ime_release.previously_down);
    try std.testing.expectError(error.InputMessage, decodeKey(win32.WM_KEYDOWN, 256, 1, .{}));
    const position: u32 = 0xfffafff0;
    const button = try decodeButton(win32.WM_XBUTTONDBLCLK, (@as(usize, win32.XBUTTON2) << 16) | win32.MK_CONTROL, position);
    try std.testing.expectEqual(Button.x2, button.button);
    try std.testing.expectEqual(@as(u8, 2), button.clicks);
    try std.testing.expectEqual(Point{ .x = -16, .y = -6 }, button.pointer.position);
    try std.testing.expect(button.pointer.keys.control);
    try std.testing.expectError(error.InputMessage, decodeButton(win32.WM_XBUTTONDOWN, 0, position));
    const wheel = decodeWheel(win32.WM_MOUSEHWHEEL, 0xff880000, position);
    try std.testing.expect(wheel.horizontal);
    try std.testing.expectEqual(@as(i16, -120), wheel.delta);
}

test "keyboard snapshot distinguishes aggregate, side and toggle bits" {
    var state: [256]u8 = @splat(0);
    state[win32.VK_SHIFT] = 0x80;
    state[win32.VK_LSHIFT] = 0x80;
    state[win32.VK_RSHIFT] = 0x80;
    state[win32.VK_CONTROL] = 0x80;
    state[win32.VK_RCONTROL] = 0x80;
    state[win32.VK_CAPITAL] = 1;
    state[win32.VK_NUMLOCK] = 0x80;
    state[win32.VK_LWIN] = 0x80;
    try std.testing.expectEqual(Modifiers{
        .shift = true,
        .control = true,
        .logo = true,
        .caps_lock = true,
        .left_shift = true,
        .right_shift = true,
        .right_control = true,
        .left_super = true,
    }, decodeModifiers(&state));
    state[win32.VK_LSHIFT] = 1;
    const remaining = decodeModifiers(&state);
    try std.testing.expect(remaining.shift and remaining.right_shift and !remaining.left_shift);
}

test "direct translated text validates scalars and drops only control characters" {
    var key = try decodeKey(win32.WM_KEYDOWN, 0x41, 0x001e0001, .{});
    try acceptTranslation(&key, &.{ 0x01, 0x41, 0xd83e, 0xdd89, 0x7f, 0x00e9 });
    try std.testing.expectEqualStrings("A🦉é", key.utf8());
    key.text_len = 0;
    try std.testing.expectError(error.InputEncoding, acceptTranslation(&key, &.{0xd800}));
}

test "Win32 Alt system commands and number positions retain native ownership" {
    const alt_context: u32 = 1 << 29;
    try std.testing.expect(systemOwned(win32.VK_F4, alt_context));
    try std.testing.expect(systemOwned(win32.VK_SPACE, alt_context));
    try std.testing.expect(!systemOwned(win32.VK_F4, 0));
    try std.testing.expect(!systemOwned('A', alt_context | (0x1e << 16)));
    try std.testing.expect(startsNativeAltNumber(win32.VK_NUMPAD1, alt_context | (0x4f << 16)));
    try std.testing.expect(startsNativeAltNumber(win32.VK_END, alt_context | (0x4f << 16)));
    try std.testing.expect(!systemOwned(win32.VK_END, alt_context | (1 << 24) | (0x4f << 16)));
    try std.testing.expect(startsNativeAltNumber(win32.VK_ADD, alt_context | (0x4e << 16)));
    try std.testing.expect(!systemOwned(win32.VK_DIVIDE, alt_context | (1 << 24) | (0x35 << 16)));
}
