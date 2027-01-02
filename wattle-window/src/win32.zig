//! Win32 toplevels on one caller-owned UI thread.
//! CPU storage or an explicitly borrowed external presentation HWND.
const std = @import("std");
const win32 = @import("win32-abi");
const input = @import("win32_input.zig");
const ime = @import("win32_ime.zig");
/// Unique managed editable occurrence.
pub const ImeField = ime.Field;
/// Physical client-pixel caret rectangle.
pub const ImeCaret = ime.Caret;
/// Ordered composition transaction identity.
pub const ImeMarker = ime.Marker;
/// Caller-owned composition and committed text.
pub const ImeTransaction = ime.Transaction;
/// Exact Win32 keyboard, character, pointer and focus message facts.
pub const InputEvent = input.Event;
/// Current thread focus, capture and keyboard modifier snapshot.
pub const InputSnapshot = input.Snapshot;
/// Maximum unread input events per surface.
pub const input_capacity = input.max_events;
/// Shared checked physical geometry and storage bounds.
pub const geometry = @import("geometry.zig");
/// Positive physical client extent.
pub const Extent = geometry.Extent;
/// Borrowed typed Win32 window handle.
pub const Hwnd = std.os.windows.HWND;
const Handle = std.os.windows.HANDLE;

/// Exact admission, ownership, geometry and Win32 failures.
pub const Error = input.Error || geometry.Error || std.mem.Allocator.Error || error{
    InvalidLimits,
    InvalidTitle,
    WrongThread,
    WindowLimit,
    WindowsLive,
    WindowClosed,
    FrameActive,
    WrongOwner,
    StaleFrame,
    NotDrawable,
    IdentityExhausted,
    IdentityBusy,
    InvalidWait,
    WindowClass,
    DpiContext,
    WindowCreation,
    WindowGeometry,
    WindowRetirement,
    BitmapAllocation,
    PresentationFailed,
    PresentationMode,
    PresentationBorrowed,
    StalePresentation,
    MessageWait,
};

/// Caller-admitted live window count and DIB storage bounds.
pub const Limits = struct {
    windows: u16,
    max_side: u32,
    max_surface_bytes: usize,
    max_mapped_bytes: usize,
};

/// Current client geometry and redraw/close facts.
pub const Status = struct {
    extent: ?Extent,
    dpi: u32,
    close_requested: bool,
    needs_frame: bool,
};

/// Bounded dispatch receipt; quit remains caller policy.
pub const Pump = struct { messages: u16, quit: bool };
/// A selected caller handle is already consumed if it is auto-reset.
pub const Wait = union(enum) { messages, handle: usize, timeout };
/// Win32 reserves one wait slot for the thread message queue.
pub const wait_handle_limit = win32.MAXIMUM_WAIT_OBJECTS - 1;

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("Wattle.Win32");
var next_identity: std.atomic.Value(u64) = .init(1);

fn allocateIdentity() Error!u64 {
    var identity = next_identity.load(.monotonic);
    for (0..64) |_| {
        if (identity == std.math.maxInt(u64)) return error.IdentityExhausted;
        identity = next_identity.cmpxchgStrong(identity, identity + 1, .monotonic, .monotonic) orelse return identity;
    }
    return error.IdentityBusy;
}

/// Owns a registered window class and the exact UI thread's DPI context.
/// One display per process; all surfaces must retire before the display.
// zig-audit: acknowledge opaque_type
// reason: Enforce ownership and UI-thread admission through the public display methods.
pub const Display = opaque {
    /// Register the process-local class and borrow this thread's DPI context.
    pub fn create(allocator: std.mem.Allocator, limits: Limits) Error!*Display {
        if (limits.windows == 0 or limits.max_side == 0 or limits.max_surface_bytes < 4) return error.InvalidLimits;
        const owner = try allocator.create(DisplayState);
        errdefer allocator.destroy(owner);
        const identity = try allocateIdentity();
        const previous_dpi = win32.SetThreadDpiAwarenessContext(win32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.DpiContext;
        errdefer restoreDpi(previous_dpi);
        const instance = win32.GetModuleHandleW(null) orelse return error.WindowClass;
        var class: win32.WNDCLASSEXW = std.mem.zeroes(win32.WNDCLASSEXW);
        class.cbSize = @sizeOf(win32.WNDCLASSEXW);
        class.style = win32.CS_DBLCLKS;
        class.lpfnWndProc = windowProcedure;
        class.hInstance = instance;
        class.hCursor = win32.LoadCursorW(null, win32.wattle_arrow_cursor) orelse return error.WindowClass;
        class.lpszClassName = class_name;
        const class_atom = win32.RegisterClassExW(&class);
        if (class_atom == 0) return error.WindowClass;
        owner.* = .{
            .allocator = allocator,
            .identity = identity,
            .thread = win32.GetCurrentThreadId(),
            .instance = instance,
            .class_atom = class_atom,
            .previous_dpi = previous_dpi,
            .limits = limits,
        };
        // zig-audit: acknowledge ptr_cast
        // reason: Publish the opaque handle of the owner allocated above.
        return @ptrCast(owner);
    }

    /// Retire the class and restore DPI context after the last surface.
    pub fn destroy(self: *Display) Error!void {
        const owner = displayState(self);
        try owner.checkThread();
        if (owner.live != 0) return error.WindowsLive;
        std.debug.assert(owner.mapped == 0 and owner.active_frames == 0);
        std.debug.assert(owner.queued_key == null);
        if (owner.translation.dead) |pending| try owner.translation.cancel(pending.hwnd);
        if (win32.UnregisterClassW(class_name, owner.instance) == 0) return error.WindowRetirement;
        restoreDpi(owner.previous_dpi);
        owner.allocator.destroy(owner);
    }

    /// Actual window-owned mapped CPU backing bytes.
    pub fn mappedBytes(self: *Display) Error!usize {
        const owner = displayState(self);
        try owner.checkThread();
        return owner.mapped;
    }

    /// Dispatch at most the caller's budget of already queued thread messages.
    /// A borrowed frame excludes dispatch until presentation or cancellation.
    pub fn pump(self: *Display, budget: u16) Error!Pump {
        const owner = displayState(self);
        try owner.checkIdle();
        if (budget == 0) return error.InvalidWait;
        var count: u16 = 0;
        while (count < budget) : (count += 1) {
            var message: win32.MSG = undefined;
            if (win32.PeekMessageW(&message, null, 0, 0, win32.PM_REMOVE) == 0) break;
            if (message.message == win32.WM_QUIT) return .{ .messages = count + 1, .quit = true };
            std.debug.assert(owner.queued_key == null);
            if (message.hwnd) |hwnd| {
                if ((message.message == win32.WM_KEYUP or message.message == win32.WM_SYSKEYUP or
                    message.message == win32.WM_KEYDOWN or message.message == win32.WM_SYSKEYDOWN) and
                    owner.alt_number == hwnd and win32.GetKeyState(win32.VK_MENU) >= 0)
                {
                    owner.alt_number = null;
                }
                if ((message.message == win32.WM_KEYDOWN or message.message == win32.WM_SYSKEYDOWN) and
                    hwnd == win32.GetFocus() and win32.GetClassLongW(hwnd, win32.GCW_ATOM) == owner.class_atom)
                {
                    const payload: u32 = @truncate(@as(usize, @bitCast(message.lParam)));
                    const system = message.message == win32.WM_SYSKEYDOWN;
                    if (system and input.startsNativeAltNumber(message.wParam, payload)) owner.alt_number = hwnd;
                    const local = owner.alt_number != hwnd and (!system or (payload & (1 << 29) != 0 and !input.systemOwned(message.wParam, payload)));
                    if (local and !input.usesNativeTranslation(message.wParam) and !try input.imeOpen(hwnd)) {
                        owner.queued_key = .{ .hwnd = hwnd, .kind = message.message, .wparam = message.wParam, .lparam = message.lParam };
                    } else if (message.wParam != win32.VK_SHIFT and message.wParam != win32.VK_LSHIFT and message.wParam != win32.VK_RSHIFT) {
                        try owner.translation.cancel(hwnd);
                    }
                }
            }
            if (owner.queued_key == null) {
                // zig-audit: acknowledge discard
                // reason: Native system and IME messages retain their normal translation.
                _ = win32.TranslateMessage(&message);
            }
            // zig-audit: acknowledge discard
            // reason: DispatchMessage's result belongs to the dispatched message.
            _ = win32.DispatchMessageW(&message);
            if (owner.queued_key != null) {
                owner.queued_key = null;
                return error.InputMessage;
            }
        }
        return .{ .messages = count, .quit = false };
    }

    /// Wait without dispatching for queued messages or one borrowed caller handle.
    /// Borrow distinct event or process handles with SYNCHRONIZE access.
    /// Keep them valid until return. Null explicitly requests an indefinite wait.
    /// A finite timeout must fit Win32 milliseconds.
    pub fn wait(self: *Display, handles: []const Handle, timeout_ms: ?u32) Error!Wait {
        const owner = displayState(self);
        try owner.checkIdle();
        if (handles.len > wait_handle_limit or timeout_ms == std.math.maxInt(u32)) return error.InvalidWait;
        var abi_handles: [wait_handle_limit]win32.HANDLE = undefined;
        for (handles, 0..) |handle, index| {
            if (std.mem.indexOfScalar(Handle, handles[0..index], handle) != null) return error.InvalidWait;
            abi_handles[index] = handle;
        }
        const result = win32.MsgWaitForMultipleObjectsEx(@intCast(handles.len), &abi_handles, timeout_ms orelse win32.INFINITE, win32.QS_ALLINPUT, win32.MWMO_INPUTAVAILABLE);
        if (result < handles.len) return .{ .handle = result };
        if (result == handles.len) return .messages;
        if (result == win32.WAIT_TIMEOUT) return .timeout;
        return error.MessageWait;
    }
};

const PresentationMode = enum { cpu, external };

const DisplayState = struct {
    allocator: std.mem.Allocator,
    identity: u64,
    thread: u32,
    instance: Handle,
    class_atom: u16,
    queued_key: ?struct { hwnd: Handle, kind: u32, wparam: usize, lparam: isize } = null,
    // The native Alt-number sequence keeps keyboard translation until Alt retires.
    alt_number: ?Handle = null,
    translation: input.Translation = .{},
    previous_dpi: Handle,
    limits: Limits,
    live: u16 = 0,
    mapped: usize = 0,
    active_frames: u16 = 0,
    next_frame: u64 = 1,

    fn checkThread(self: *const DisplayState) Error!void {
        if (win32.GetCurrentThreadId() != self.thread) return error.WrongThread;
    }

    fn checkIdle(self: *const DisplayState) Error!void {
        try self.checkThread();
        if (self.active_frames != 0) return error.FrameActive;
    }
};

fn displayState(display: *Display) *DisplayState {
    // zig-audit: acknowledge ptr_cast
    // reason: Only Display.create publishes this opaque owner.
    // zig-audit: acknowledge align_cast
    // reason: Display.create allocated a DisplayState at its required alignment.
    return @ptrCast(@alignCast(display));
}

fn restoreDpi(previous: Handle) void {
    // zig-audit: acknowledge panic
    // reason: The exact previous thread context must remain restorable on the owning thread.
    if (win32.SetThreadDpiAwarenessContext(previous) == null) @panic("Win32 DPI context retirement failed");
}

/// One hidden-on-creation, independently owned Win32 toplevel.
// zig-audit: acknowledge opaque_type
// reason: Callers cannot mutate HWND, backing storage or the live lease outside the admitted methods.
pub const Surface = opaque {
    /// Create an independent initially hidden toplevel.
    pub fn create(display: *Display, extent: Extent, title: []const u8) Error!*Surface {
        return createWithMode(display, extent, title, .cpu);
    }

    /// Create a toplevel whose client is presented by an external owner.
    pub fn createExternal(display: *Display, extent: Extent, title: []const u8) Error!*Surface {
        return createWithMode(display, extent, title, .external);
    }

    fn createWithMode(display: *Display, extent: Extent, title: []const u8, mode: PresentationMode) Error!*Surface {
        const parent = displayState(display);
        try parent.checkIdle();
        if (parent.live == parent.limits.windows) return error.WindowLimit;
        // zig-audit: acknowledge discard
        // reason: Validate the requested extent before creating the HWND; actual geometry determines DIB admission.
        _ = try extent.layout(parent.limits.max_side, parent.limits.max_surface_bytes);
        // Title storage is temporary; Win32 copies it during window creation.
        if (title.len == 0 or title.len > 1024 or std.mem.indexOfScalar(u8, title, 0) != null) return error.InvalidTitle;
        var wide_title: [1025:0]u16 = undefined;
        const units = std.unicode.utf8ToUtf16Le(wide_title[0..1024], title) catch return error.InvalidTitle;
        wide_title[units] = 0;
        const window = try parent.allocator.create(SurfaceState);
        errdefer parent.allocator.destroy(window);
        window.* = .{ .display = parent, .mode = mode };
        const hwnd = win32.CreateWindowExW(0, class_name, wide_title[0..units :0], win32.WS_OVERLAPPEDWINDOW, win32.CW_USEDEFAULT, win32.CW_USEDEFAULT, @intCast(extent.width), @intCast(extent.height), null, null, parent.instance, window) orelse return error.WindowCreation;
        std.debug.assert(window.hwnd == hwnd);
        errdefer retireWindow(hwnd);
        try resizeClient(hwnd, extent);
        parent.live += 1;
        // zig-audit: acknowledge ptr_cast
        // reason: Publish the allocated surface only after HWND admission.
        return @ptrCast(window);
    }

    /// Retire the exact HWND and all mapped storage after frame retirement.
    pub fn destroy(self: *Surface) Error!void {
        const window = surfaceState(self);
        const parent = window.display;
        try parent.checkIdle();
        if (window.presentation != null) return error.PresentationBorrowed;
        if (window.hwnd) |hwnd| {
            if (win32.DestroyWindow(hwnd) == 0) return error.WindowRetirement;
        }
        if (window.ime_owner) |owner| parent.allocator.destroy(owner);
        window.retireDib();
        std.debug.assert(parent.live > 0);
        parent.live -= 1;
        parent.allocator.destroy(window);
    }

    /// Make an admitted window visible without taking focus.
    pub fn show(self: *Surface) Error!void {
        const window = surfaceState(self);
        try window.display.checkIdle();
        const hwnd = try window.handle();
        // zig-audit: acknowledge discard
        // reason: ShowWindow returns the previous visibility, not a success status.
        _ = win32.ShowWindow(hwnd, win32.SW_SHOWNOACTIVATE);
        if (win32.UpdateWindow(hwnd) == 0 or window.paint_failed) return error.PresentationFailed;
    }

    /// Request physical client dimensions; the operating system may constrain them.
    pub fn setExtent(self: *Surface, extent: Extent) Error!void {
        const window = surfaceState(self);
        try window.display.checkIdle();
        const limits = window.display.limits;
        // zig-audit: acknowledge discard
        // reason: Check requested geometry before asking Win32 to resize; the actual client extent is queried on begin.
        _ = try extent.layout(limits.max_side, limits.max_surface_bytes);
        try resizeClient(try window.handle(), extent);
    }

    /// Query the current physical client extent, DPI and close/redraw facts.
    pub fn status(self: *Surface) Error!Status {
        const window = surfaceState(self);
        try window.display.checkThread();
        const hwnd = try window.handle();
        const extent = try clientExtent(hwnd);
        const dpi = win32.GetDpiForWindow(hwnd);
        if (dpi == 0) return error.WindowGeometry;
        const current = if (window.mode == .external) window.presented_extent else if (window.dib) |dib| dib.layout.extent else null;
        return .{
            .extent = extent,
            .dpi = dpi,
            .close_requested = window.close_requested,
            .needs_frame = extent != null and (!window.committed or window.paint_failed or !std.meta.eql(extent, current)),
        };
    }

    /// Deliver the next ordered input fact. An input error invalidates the
    /// unread inventory; retire application-held routes before resuming.
    pub fn nextInput(self: *Surface) Error!?InputEvent {
        const window = surfaceState(self);
        try window.display.checkThread();
        // zig-audit: acknowledge discard
        // reason: No input is delivered after the HWND occurrence has retired.
        _ = try window.handle();
        if (window.ime_owner) |owner| {
            if (owner.delivered != null and window.input_state.failure == null) return error.ImePending;
        }
        const event = window.input_state.next() catch |failure| {
            if (window.ime_owner) |owner| owner.invalidate();
            try window.display.translation.cancel(try window.handle());
            return failure;
        };
        if (event) |fact| {
            if (fact == .ime) window.ime_owner.?.deliver(fact.ime);
        }
        return event;
    }

    /// Check queued native input, including synchronous callback deliveries.
    /// A caller can avoid entering a message wait with unread window facts.
    pub fn inputPending(self: *Surface) Error!bool {
        const window = surfaceState(self);
        try window.display.checkThread();
        return window.input_state.failure != null or window.input_state.count != 0;
    }

    /// Query the current UI thread's selected native input method.
    pub fn imeSelected(self: *Surface) Error!bool {
        const window = surfaceState(self);
        try window.display.checkThread();
        return ime.selected();
    }

    /// Cancel only this surface's locally pending keyboard composition.
    pub fn cancelKeyComposition(self: *Surface) Error!void {
        const window = surfaceState(self);
        try window.display.checkThread();
        try window.display.translation.cancel(try window.handle());
    }

    /// Begin one explicitly managed, focused editable occurrence.
    pub fn beginIme(self: *Surface, caret: ImeCaret) Error!ImeField {
        const window = surfaceState(self);
        try window.display.checkIdle();
        if (window.ime_owner != null) return error.ImePending;
        if (window.input_state.failure != null) return error.ImeInvalidated;
        const hwnd = try window.handle();
        const field: ImeField = .{ .identity = try allocateIdentity() };
        const owner = try window.display.allocator.create(ime.Owner);
        errdefer window.display.allocator.destroy(owner);
        owner.* = try ime.Owner.init(hwnd, field, caret);
        window.ime_owner = owner;
        return field;
    }

    /// Move the native composition and candidate placement for this field.
    pub fn updateImeCaret(self: *Surface, field: ImeField, caret: ImeCaret) Error!void {
        const window = surfaceState(self);
        try window.display.checkIdle();
        const owner = window.ime_owner orelse return error.ImeField;
        try owner.updateCaret(try window.handle(), field, caret);
    }

    /// Consume the composition associated with the last delivered input marker.
    pub fn takeIme(self: *Surface, marker: ImeMarker, destination: ?*ImeTransaction) Error!void {
        const window = surfaceState(self);
        try window.display.checkThread();
        const owner = window.ime_owner orelse return error.ImeField;
        if (window.input_state.failure != null) {
            owner.invalidate();
            return error.ImeInvalidated;
        }
        try owner.take(marker, destination);
    }

    /// Retire a managed field after all delivered transactions are consumed.
    pub fn endIme(self: *Surface, field: ImeField) Error!void {
        const window = surfaceState(self);
        try window.display.checkIdle();
        const owner = window.ime_owner orelse return error.ImeField;
        try owner.retire(try window.handle(), field);
        window.ime_owner = null;
        window.display.allocator.destroy(owner);
    }

    /// Query exact current thread focus and capture after input invalidation.
    pub fn inputSnapshot(self: *Surface) Error!InputSnapshot {
        const window = surfaceState(self);
        try window.display.checkThread();
        return input.snapshot(try window.handle());
    }

    /// Explicit caller-owned pointer capture for a foreground-window gesture.
    pub fn capturePointer(self: *Surface) Error!void {
        const window = surfaceState(self);
        try window.display.checkIdle();
        try input.capture(try window.handle());
    }

    /// Release only this HWND's capture. Loss is also an ordered input fact.
    pub fn releasePointer(self: *Surface) Error!void {
        const window = surfaceState(self);
        try window.display.checkIdle();
        try input.release(try window.handle());
    }

    /// Borrow the HWND on its UI thread, for caller-authorized platform integration.
    /// Destruction and changes to window-owned storage remain with Surface.
    pub fn windowHandle(self: *Surface) Error!Hwnd {
        const window = surfaceState(self);
        try window.display.checkThread();
        // zig-audit: acknowledge ptr_cast
        // reason: Re-expose the borrowed Win32 handle with the standard typed HWND.
        return @ptrCast(try window.handle());
    }

    /// Borrow the HWND for the lifetime of one external presentation owner.
    /// The lease excludes destruction and CPU backing, and permits dispatch,
    /// resize, focus and other ordinary window operations.
    pub fn borrowPresentation(self: *Surface) Error!PresentationLease {
        const window = surfaceState(self);
        try window.display.checkIdle();
        if (window.mode != .external) return error.PresentationMode;
        if (window.presentation != null) return error.PresentationBorrowed;
        // zig-audit: acknowledge discard
        // reason: Admit only the exact live HWND occurrence.
        _ = try window.handle();
        const serial = try allocateIdentity();
        window.presentation = serial;
        return .{ .surface = self, .display_identity = window.display.identity, .serial = serial };
    }

    /// Retire the external owner after it has released the native HWND.
    pub fn releasePresentation(self: *Surface, lease: PresentationLease) Error!void {
        const window = try verifyPresentation(self, lease);
        window.presentation = null;
        window.presented_extent = null;
        window.committed = false;
    }

    /// Borrow one complete physical XRGB8888 target. A new size retires the
    /// old mapping before allocation, with no simultaneous backing allocation.
    pub fn begin(self: *Surface) Error!Frame {
        const window = surfaceState(self);
        const parent = window.display;
        try parent.checkThread();
        if (window.mode != .cpu) return error.PresentationMode;
        if (window.active != null) return error.FrameActive;
        if (parent.next_frame == std.math.maxInt(u64)) return error.IdentityExhausted;
        const extent = (try clientExtent(try window.handle())) orelse return error.NotDrawable;
        const layout = try extent.layout(parent.limits.max_side, parent.limits.max_surface_bytes);
        if (window.dib == null or !std.meta.eql(window.dib.?.layout, layout)) {
            const old_bytes = if (window.dib) |dib| dib.layout.bytes else 0;
            std.debug.assert(parent.mapped >= old_bytes and parent.mapped <= parent.limits.max_mapped_bytes);
            if (layout.bytes > parent.limits.max_mapped_bytes - (parent.mapped - old_bytes)) return error.BufferBudget;
            window.retireDib();
            window.dib = try Dib.create(layout);
            parent.mapped += layout.bytes;
        }
        const serial = parent.next_frame;
        parent.next_frame += 1;
        parent.active_frames += 1;
        window.active = serial;
        window.committed = false;
        return .{ .surface = self, .display_identity = parent.identity, .serial = serial };
    }

    /// Retire the exact lease and request synchronous Win32 repaint.
    pub fn present(self: *Surface, frame: Frame) Error!void {
        const window = try verifyFrame(self, frame);
        finishFrame(window);
        const hwnd = try window.handle();
        window.committed = true;
        window.paint_failed = false;
        if (win32.InvalidateRect(hwnd, null, 0) == 0 or win32.UpdateWindow(hwnd) == 0 or window.paint_failed)
            return error.PresentationFailed;
    }

    /// Retire a failed draw without publishing its partially written pixels.
    pub fn cancel(self: *Surface, frame: Frame) Error!void {
        finishFrame(try verifyFrame(self, frame));
    }
};

/// Exact lifetime of an externally presented HWND. A successful native
/// presentation acknowledges the extent actually displayed by the owner.
pub const PresentationLease = struct {
    surface: *Surface,
    display_identity: u64,
    serial: u64,

    /// Borrow the native handle while this occurrence remains admitted.
    pub fn hwnd(self: PresentationLease, surface: *Surface) Error!Hwnd {
        const window = try verifyPresentation(surface, self);
        // zig-audit: acknowledge ptr_cast
        // reason: The live lease identifies the exact Win32 HWND.
        return @ptrCast(try window.handle());
    }

    /// Acknowledge a successful external presentation of this physical extent.
    pub fn presented(self: PresentationLease, surface: *Surface, extent: Extent) Error!void {
        const window = try verifyPresentation(surface, self);
        const native = try window.handle();
        const current = (try clientExtent(native)) orelse return error.NotDrawable;
        if (!std.meta.eql(current, extent)) return error.StalePresentation;
        if (win32.ValidateRect(native, null) == 0) return error.PresentationFailed;
        window.presented_extent = extent;
        window.committed = true;
        window.paint_failed = false;
    }
};

/// Borrowed complete physical XRGB8888 storage for this frame only.
pub const Buffer = struct { layout: geometry.Layout, pixels: []u8 };

/// Exact occurrence of a borrowed CPU target. Copies confer no extra lease.
pub const Frame = struct {
    surface: *Surface,
    display_identity: u64,
    serial: u64,

    /// Resolve this occurrence to its exact live drawing storage.
    pub fn buffer(self: Frame, surface: *Surface) Error!Buffer {
        const window = try verifyFrame(surface, self);
        const dib = window.dib.?;
        return .{ .layout = dib.layout, .pixels = dib.pixels };
    }
};

const SurfaceState = struct {
    display: *DisplayState,
    mode: PresentationMode,
    presentation: ?u64 = null,
    presented_extent: ?Extent = null,
    hwnd: ?Handle = null,
    dib: ?Dib = null,
    active: ?u64 = null,
    committed: bool = false,
    close_requested: bool = false,
    paint_failed: bool = false,
    input_state: input.State = .{},
    ime_owner: ?*ime.Owner = null,

    fn handle(self: *const SurfaceState) Error!Handle {
        return self.hwnd orelse error.WindowClosed;
    }

    fn retireDib(self: *SurfaceState) void {
        if (self.dib) |dib| {
            std.debug.assert(self.display.mapped >= dib.layout.bytes);
            dib.destroy();
            self.display.mapped -= dib.layout.bytes;
            self.dib = null;
        }
        self.committed = false;
    }
};

fn surfaceState(surface: *Surface) *SurfaceState {
    // zig-audit: acknowledge ptr_cast
    // reason: Only Surface.create publishes this opaque owner.
    // zig-audit: acknowledge align_cast
    // reason: Surface.create allocated a SurfaceState at its required alignment.
    return @ptrCast(@alignCast(surface));
}

fn verifyPresentation(surface: *Surface, lease: PresentationLease) Error!*SurfaceState {
    const window = surfaceState(surface);
    try window.display.checkThread();
    if (lease.surface != surface or lease.display_identity != window.display.identity) return error.WrongOwner;
    if (window.presentation != lease.serial) return error.StalePresentation;
    std.debug.assert(window.mode == .external and window.dib == null);
    return window;
}

fn verifyFrame(surface: *Surface, frame: Frame) Error!*SurfaceState {
    const window = surfaceState(surface);
    try window.display.checkThread();
    if (frame.surface != surface or frame.display_identity != window.display.identity) return error.WrongOwner;
    if (window.active != frame.serial) return error.StaleFrame;
    std.debug.assert(window.mode == .cpu);
    return window;
}

fn finishFrame(window: *SurfaceState) void {
    std.debug.assert(window.active != null and window.display.active_frames > 0);
    window.active = null;
    window.display.active_frames -= 1;
}

fn clientExtent(hwnd: Handle) Error!?Extent {
    var rect: win32.RECT = undefined;
    if (win32.GetClientRect(hwnd, &rect) == 0) return error.WindowGeometry;
    const width = std.math.cast(u32, @as(i64, rect.right) - rect.left) orelse return error.WindowGeometry;
    const height = std.math.cast(u32, @as(i64, rect.bottom) - rect.top) orelse return error.WindowGeometry;
    if (width == 0 or height == 0 or win32.IsIconic(hwnd) != 0) return null;
    return .{ .width = width, .height = height };
}

fn resizeClient(hwnd: Handle, extent: Extent) Error!void {
    const dpi = win32.GetDpiForWindow(hwnd);
    if (dpi == 0) return error.WindowGeometry;
    var rect: win32.RECT = .{ .left = 0, .top = 0, .right = @intCast(extent.width), .bottom = @intCast(extent.height) };
    if (win32.AdjustWindowRectExForDpi(&rect, win32.WS_OVERLAPPEDWINDOW, 0, 0, dpi) == 0) return error.WindowGeometry;
    const width = std.math.cast(i32, @as(i64, rect.right) - rect.left) orelse return error.WindowGeometry;
    const height = std.math.cast(i32, @as(i64, rect.bottom) - rect.top) orelse return error.WindowGeometry;
    if (width <= 0 or height <= 0 or win32.SetWindowPos(hwnd, null, 0, 0, width, height, win32.SWP_NOMOVE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE) == 0)
        return error.WindowGeometry;
}

fn retireWindow(hwnd: Handle) void {
    // zig-audit: acknowledge panic
    // reason: The newly admitted HWND belongs to this UI thread and must retire before freeing its procedure context.
    if (win32.DestroyWindow(hwnd) == 0) @panic("Win32 HWND retirement failed");
}

const Dib = struct {
    dc: Handle,
    bitmap: Handle,
    previous: Handle,
    pixels: []u8,
    layout: geometry.Layout,

    fn create(layout: geometry.Layout) Error!Dib {
        const dc = win32.CreateCompatibleDC(null) orelse return error.BitmapAllocation;
        errdefer retireDC(dc);
        var bitmap_info: win32.BITMAPINFO = std.mem.zeroes(win32.BITMAPINFO);
        bitmap_info.bmiHeader.biSize = @sizeOf(win32.BITMAPINFOHEADER);
        bitmap_info.bmiHeader.biWidth = @intCast(layout.extent.width);
        bitmap_info.bmiHeader.biHeight = -@as(i32, @intCast(layout.extent.height));
        bitmap_info.bmiHeader.biPlanes = 1;
        bitmap_info.bmiHeader.biBitCount = 32;
        bitmap_info.bmiHeader.biCompression = win32.BI_RGB;
        var bits: win32.LPVOID = null;
        const bitmap = win32.CreateDIBSection(dc, &bitmap_info, win32.DIB_RGB_COLORS, &bits, null, 0) orelse return error.BitmapAllocation;
        errdefer retireBitmap(bitmap);
        // zig-audit: acknowledge ptr_cast
        // reason: Win32 allocated layout.bytes of top-down 32-bit pixel storage for this exact DIB.
        const pixels: [*]u8 = @ptrCast(bits orelse return error.BitmapAllocation);
        const previous = win32.SelectObject(dc, bitmap) orelse return error.BitmapAllocation;
        if (@intFromPtr(previous) == std.math.maxInt(usize)) return error.BitmapAllocation;
        return .{ .dc = dc, .bitmap = bitmap, .previous = previous, .pixels = pixels[0..layout.bytes], .layout = layout };
    }

    fn destroy(self: Dib) void {
        const previous = win32.SelectObject(self.dc, self.previous);
        // zig-audit: acknowledge panic
        // reason: The selected bitmap must be deselected before deleting its backing storage.
        if (previous == null or @intFromPtr(previous.?) == std.math.maxInt(usize)) @panic("Win32 bitmap deselection failed");
        retireBitmap(self.bitmap);
        retireDC(self.dc);
    }
};

fn retireDC(dc: Handle) void {
    // zig-audit: acknowledge panic
    // reason: The owned memory device context is retired only after deselection.
    if (win32.DeleteDC(dc) == 0) @panic("Win32 memory DC retirement failed");
}

fn retireBitmap(bitmap: Handle) void {
    // zig-audit: acknowledge panic
    // reason: The exact unselected DIB and its storage are owned by this surface.
    if (win32.DeleteObject(bitmap) == 0) @panic("Win32 DIB retirement failed");
}

fn windowProcedure(window_handle: win32.HWND, message: u32, wparam: usize, lparam: isize) callconv(.c) isize {
    const hwnd = window_handle orelse return 0;
    if (message == win32.WM_NCCREATE) {
        // zig-audit: acknowledge ptr_from_int
        // reason: WM_NCCREATE supplies a CREATESTRUCTW pointer in LPARAM for the duration of the callback.
        const create: *const win32.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        // zig-audit: acknowledge ptr_cast
        // reason: CreateWindowExW passes the unpublished SurfaceState as its creation parameter.
        // zig-audit: acknowledge align_cast
        // reason: Surface.create passed the aligned allocated SurfaceState.
        const window: *SurfaceState = @ptrCast(@alignCast(create.lpCreateParams orelse return 0));
        win32.SetLastError(0);
        if (win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, @bitCast(@intFromPtr(window))) == 0 and win32.GetLastError() != 0) return 0;
        window.hwnd = hwnd;
        return 1;
    }
    const address: usize = @bitCast(win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA));
    if (address == 0) return win32.DefWindowProcW(hwnd, message, wparam, lparam);
    // zig-audit: acknowledge ptr_from_int
    // reason: WM_NCCREATE previously stored the exact live SurfaceState address in this HWND.
    const window: *SurfaceState = @ptrFromInt(address);
    if (message == win32.WM_KILLFOCUS or message == win32.WM_INPUTLANGCHANGE or message == win32.WM_NCDESTROY) {
        if (window.display.alt_number == hwnd) window.display.alt_number = null;
        window.display.translation.cancel(hwnd) catch |failure| window.input_state.fail(failure);
    }
    var translation: ?*input.Translation = null;
    if (window.display.queued_key) |queued| {
        if (message == queued.kind and queued.hwnd == hwnd and queued.wparam == wparam and queued.lparam == lparam) {
            window.display.queued_key = null;
            translation = &window.display.translation;
        }
    }
    switch (message) {
        win32.WM_CLOSE => {
            window.close_requested = true;
            return 0;
        },
        win32.WM_ERASEBKGND => return 1,
        win32.WM_PAINT => {
            if (window.mode == .external) {
                window.committed = false;
                if (win32.ValidateRect(hwnd, null) == 0) window.paint_failed = true;
                return 0;
            }
            var paint: win32.PAINTSTRUCT = undefined;
            const dc = win32.BeginPaint(hwnd, &paint) orelse {
                window.paint_failed = true;
                return 0;
            };
            paintClient(window, hwnd, dc);
            if (win32.EndPaint(hwnd, &paint) == 0) window.paint_failed = true;
            return 0;
        },
        win32.WM_PRINTCLIENT => {
            // zig-audit: acknowledge ptr_from_int
            // reason: WM_PRINTCLIENT supplies an opaque HDC value in WPARAM.
            if (window.mode == .cpu and wparam != 0) paintClient(window, hwnd, @ptrFromInt(wparam));
            return 0;
        },
        win32.WM_NCDESTROY => {
            // zig-audit: acknowledge discard
            // reason: Clear the procedure context before the owning surface can retire.
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
            window.hwnd = null;
        },
        else => {},
    }
    if (window.ime_owner) |owner| {
        switch (message) {
            win32.WM_IME_SETCONTEXT => {
                const flags = @as(usize, @bitCast(lparam)) & ~@as(usize, win32.ISC_SHOWUICOMPOSITIONWINDOW);
                return win32.DefWindowProcW(hwnd, message, wparam, @bitCast(flags));
            },
            win32.WM_IME_CHAR => return 0,
            win32.WM_IME_STARTCOMPOSITION, win32.WM_IME_COMPOSITION, win32.WM_IME_ENDCOMPOSITION, win32.WM_KILLFOCUS, win32.WM_INPUTLANGCHANGE => {
                const marker = if (message == win32.WM_KILLFOCUS or message == win32.WM_INPUTLANGCHANGE)
                    owner.retireOccurrence()
                else
                    owner.receive(hwnd, message, @truncate(@as(usize, @bitCast(lparam))));
                if (marker) |pending| {
                    if (pending) |fact| {
                        if (!window.input_state.publishIme(fact)) owner.invalidate();
                    }
                } else |failure| {
                    window.input_state.fail(failure);
                    owner.invalidate();
                }
                if (message != win32.WM_KILLFOCUS and message != win32.WM_INPUTLANGCHANGE) return 0;
            },
            else => {},
        }
    }
    if (window.input_state.message(hwnd, message, wparam, lparam, translation, window.display.alt_number == hwnd)) |result| return result;
    return win32.DefWindowProcW(hwnd, message, wparam, lparam);
}

fn paintClient(window: *SurfaceState, hwnd: Handle, dc: Handle) void {
    var rect: win32.RECT = undefined;
    if (win32.GetClientRect(hwnd, &rect) == 0) {
        window.paint_failed = true;
        return;
    }
    if (window.committed and window.dib != null) {
        const dib = window.dib.?;
        if (rect.right - rect.left == dib.layout.extent.width and rect.bottom - rect.top == dib.layout.extent.height) {
            const copied = win32.BitBlt(dc, 0, 0, rect.right, rect.bottom, dib.dc, 0, 0, win32.SRCCOPY) != 0;
            const flushed = win32.GdiFlush() != 0;
            if (!copied or !flushed) window.paint_failed = true;
            return;
        }
    }
    const brush = win32.GetStockObject(win32.BLACK_BRUSH) orelse {
        window.paint_failed = true;
        return;
    };
    // The stock black brush is borrowed; fill only while no committed size-compatible pixels exist.
    if (win32.FillRect(dc, &rect, brush) == 0) window.paint_failed = true;
}

test "DIB layout rejects unbounded extents and admits directly writable storage" {
    try std.testing.expectError(error.BufferBudget, (Extent{ .width = 640, .height = 360 }).layout(4096, 128));
    const layout = try (Extent{ .width = 37, .height = 23 }).layout(4096, 4096);
    const dib = try Dib.create(layout);
    defer dib.destroy();
    @memset(dib.pixels, 0x4d);
    try std.testing.expectEqual(@as(usize, 3404), dib.pixels.len);
    try std.testing.expectEqual(@as(u8, 0x4d), dib.pixels[dib.pixels.len - 1]);
}
