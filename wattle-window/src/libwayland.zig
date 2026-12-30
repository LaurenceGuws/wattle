//! Libwayland backend for the explicitly admitted role and input subset.
//! Libwayland proxies own the wire connection. Adapter slots are local handles,
//! not Wayland IDs. No second raw Session or encoder is constructed.
const std = @import("std");
const linux = std.os.linux;
const resources = @import("resources");
const protocol = @import("wire");
const zig_client = @import("zig-client");
const socket = zig_client.socket;
const claims = zig_client.claims;
/// Caller-owned poll and monotonic deadline helpers shared with the Zig wire transport.
pub const wait = zig_client.wait;
const c = @import("role-abi");
const wl = @import("protocols").wl;
const xdg = @import("protocols").xdg;
const zxdg = @import("protocols").zxdg;
const wp = @import("protocols").wp;
const zwp = @import("protocols").zwp;
const zwlr = @import("protocols").zwlr;
const Fd = protocol.Fd;
const Handle = protocol.Handle;
const Interface = protocol.Interface;
const RequestError = protocol.Session.RequestError;
const RequestArg = protocol.Session.RequestArg;
const Limits = protocol.Session.Limits;
const Proxy = *c.wl_proxy;

// Actual generated ABI metadata, restricted to the exercised role set.
fn abiInterface(iface: *const Interface) ?*const c.wl_interface {
    inline for (.{
        .{ wl.Display, &c.wl_display_interface },
        .{ wl.Registry, &c.wl_registry_interface },
        .{ wl.Callback, &c.wl_callback_interface },
        .{ wl.Compositor, &c.wl_compositor_interface },
        .{ wl.Surface, &c.wl_surface_interface },
        .{ wl.Region, &c.wl_region_interface },
        .{ wl.Shm, &c.wl_shm_interface },
        .{ wl.ShmPool, &c.wl_shm_pool_interface },
        .{ wl.Buffer, &c.wl_buffer_interface },
        .{ wl.Output, &c.wl_output_interface },
        .{ wl.Seat, &c.wl_seat_interface },
        .{ wl.Keyboard, &c.wl_keyboard_interface },
        .{ wl.Pointer, &c.wl_pointer_interface },
        .{ wl.DataDeviceManager, &c.wl_data_device_manager_interface },
        .{ wl.DataDevice, &c.wl_data_device_interface },
        .{ wl.DataOffer, &c.wl_data_offer_interface },
        .{ wl.DataSource, &c.wl_data_source_interface },
        .{ zwp.PrimarySelectionDeviceManagerV1, &c.zwp_primary_selection_device_manager_v1_interface },
        .{ zwp.PrimarySelectionDeviceV1, &c.zwp_primary_selection_device_v1_interface },
        .{ zwp.PrimarySelectionOfferV1, &c.zwp_primary_selection_offer_v1_interface },
        .{ zwp.PrimarySelectionSourceV1, &c.zwp_primary_selection_source_v1_interface },
        .{ wp.CursorShapeManagerV1, &c.wp_cursor_shape_manager_v1_interface },
        .{ wp.CursorShapeDeviceV1, &c.wp_cursor_shape_device_v1_interface },
        .{ zwp.TextInputManagerV3, &c.zwp_text_input_manager_v3_interface },
        .{ zwp.TextInputV3, &c.zwp_text_input_v3_interface },
        .{ xdg.WmBase, &c.xdg_wm_base_interface },
        .{ zxdg.OutputManagerV1, &c.zxdg_output_manager_v1_interface },
        .{ zxdg.OutputV1, &c.zxdg_output_v1_interface },
        .{ xdg.Positioner, &c.xdg_positioner_interface },
        .{ xdg.Popup, &c.xdg_popup_interface },
        .{ xdg.ActivationV1, &c.xdg_activation_v1_interface },
        .{ xdg.ActivationTokenV1, &c.xdg_activation_token_v1_interface },
        .{ xdg.Surface, &c.xdg_surface_interface },
        .{ xdg.Toplevel, &c.xdg_toplevel_interface },
        .{ zwlr.LayerShellV1, &c.zwlr_layer_shell_v1_interface },
        .{ zwlr.LayerSurfaceV1, &c.zwlr_layer_surface_v1_interface },
        .{ wp.Viewporter, &c.wp_viewporter_interface },
        .{ wp.Viewport, &c.wp_viewport_interface },
        .{ wp.FractionalScaleManagerV1, &c.wp_fractional_scale_manager_v1_interface },
        .{ wp.FractionalScaleV1, &c.wp_fractional_scale_v1_interface },
    }) |mapping| {
        if (iface == &mapping[0].interface) return mapping[1];
    }
    return null;
}

// The admitted independent server-child constructors share one shape.
fn offerInterface(parent: *const Interface) ?*const Interface {
    if (parent == &wl.DataDevice.interface) return &wl.DataOffer.interface;
    if (parent == &zwp.PrimarySelectionDeviceV1.interface) return &zwp.PrimarySelectionOfferV1.interface;
    return null;
}

fn metadataMatches(iface: *const Interface, abi: *const c.wl_interface) bool {
    if (!std.mem.eql(u8, iface.name, std.mem.span(abi.name)) or
        abi.version != iface.version or abi.method_count != iface.requests.len or
        abi.event_count != iface.events.len) return false;
    for ([_]bool{ false, true }) |events| {
        const list = if (events) iface.events else iface.requests;
        const abi_list = if (events) abi.events else abi.methods;
        for (list, 0..) |sig, opcode| {
            const msg = abi_list[opcode];
            if (!std.mem.eql(u8, sig.name, std.mem.span(msg.name))) return false;
            const signature = std.mem.span(msg.signature);
            var n: usize = 0;
            var version: u32 = 0;
            while (n < signature.len and std.ascii.isDigit(signature[n])) : (n += 1)
                version = version * 10 + signature[n] - '0';
            if (@max(version, 1) != sig.since) return false;
            for (sig.args, 0..) |arg, i| {
                const nullable = n < signature.len and signature[n] == '?';
                if (nullable) n += 1;
                if (nullable != arg.nullable or n == signature.len) return false;
                const kind: u8 = switch (arg.kind) {
                    .int => 'i',
                    .uint => 'u',
                    .fixed => 'f',
                    .string => 's',
                    .object => 'o',
                    .new_id => 'n',
                    .array => 'a',
                    .fd => 'h',
                };
                if (signature[n] != kind) return false;
                n += 1;
                if (arg.interface) |expected| {
                    if (msg.types == null or msg.types[i] == null or
                        !std.mem.eql(u8, expected.name, std.mem.span(msg.types[i].*.name))) return false;
                }
            }
            if (n != signature.len) return false;
        }
    }
    return true;
}

// zig-audit: acknowledge anyopaque
// reason: The callback trampoline restores exactly the stable typed context supplied at registration.
// zig-audit: acknowledge anyerror
// reason: Typed consumer callbacks may return application-specific errors; preserve the first actual cause.
const Listener = *const fn (?*anyopaque, *Connection, protocol.Message) anyerror!void;
const Entry = struct {
    stamp: u64 = 0,
    iface: ?*const Interface = null,
    version: u32 = 0,
    proxy: ?Proxy = null,
    server: bool = false,
    retired: bool = false,
    late_parent: u64 = 0,
    wsi_pin: ?u64 = null,
    // zig-audit: acknowledge anyopaque
    // reason: Per-entry context is an erased borrowed pointer, never a separately owned allocation.
    context: ?*anyopaque = null,
    listener: ?Listener = null,
};

// Exact retained proxy and ordered callback. The retired object is
// locally nonoperable; a data device also owns late independent offers.
const Retirement = struct { object: Handle, fence: Handle };

const State = struct {
    gpa: std.mem.Allocator,
    display: *c.wl_display,
    claim: claims.Claim,
    owner: *Owner,
    domain: *Domain,
    prefix: u64,
    serial: u32 = 1,
    limits: Limits,
    entries: std.ArrayList(Entry) = .empty,
    clients: usize = 2, // null slot and display
    servers: usize = 0,
    retirements: std.ArrayList(Retirement) = .empty,
    // Terminal dispatch-only rejected children use their otherwise
    // unused C user-data field as the next pointer. No allocation
    // is needed to retain them until the C closure batch has drained.
    rejected: ?Proxy = null,
    // zig-audit: acknowledge anyerror
    // reason: Record the first transport/protocol/application callback error without erasing its identity.
    failure: ?anyerror = null,
    lib_error: c_int = 0,
    dispatching: bool = false,
    foreign_epoch: u64 = 0,
    wsi_epoch: u64 = 0,
    foreign_turn: ?u64 = null,
    foreign_pending: bool = false,
    pending_bytes: usize = 0,
    pending_fds: usize = 0,
    lease_serial: u64 = 0,
    prepared: ?u64 = null,
    prepared_count: u64 = 0,
    completed_count: u64 = 0,
    cancelled_count: u64 = 0,
    blocked_count: u64 = 0,

    fn borrow(s: *State) *Connection {
        // zig-audit: acknowledge ptr_cast
        // reason: Opaque Connection is a borrowed view of this canonical State, not a second allocation.
        return @ptrCast(s);
    }

    fn lookup(s: *State, h: Handle, iface: ?*const Interface, live: bool) RequestError!*Entry {
        const i: usize = @backingInt(h.id);
        if (i == 0 or i >= s.entries.items.len) return error.InvalidObject;
        const entry = &s.entries.items[i];
        if (entry.iface == null or entry.stamp != h.stamp or
            (live and (entry.proxy == null or entry.retired))) return error.InvalidObject;
        if (iface) |expected| if (entry.iface != expected) return error.InvalidObject;
        return entry;
    }

    fn slotFor(s: *State, proxy: Proxy) ?usize {
        for (s.entries.items, 0..) |entry, i| if (entry.proxy == proxy) return i;
        return null;
    }

    fn admitInterface(iface: *const Interface, version: u32) RequestError!void {
        const abi = abiInterface(iface) orelse return error.UnsupportedVersion;
        if (version == 0 or version > iface.version or version > abi.version) return error.UnsupportedVersion;
        for (iface.events, 0..) |event, opcode| {
            if (event.since > version) continue;
            for (event.args) |arg| {
                // Only this pinned independent server child and these
                // two exact FD event shapes enter the adapter.
                if (arg.kind == .new_id and !(opcode == 0 and event.args.len == 1 and
                    offerInterface(iface) != null and arg.interface == offerInterface(iface))) return error.UnsupportedVersion;
                if (arg.kind == .fd and !(event.fdCount() == 1 and
                    ((iface == &wl.Keyboard.interface and opcode == 0) or
                        (iface == &wl.DataSource.interface and opcode == 1) or
                        (iface == &zwp.PrimarySelectionSourceV1.interface and opcode == 0)))) return error.UnsupportedVersion;
            }
        }
    }

    fn reserveSlot(s: *State, iface: *const Interface, version: u32, server: bool) RequestError!Handle {
        if (s.failure != null or s.prepared != null or s.foreign_turn != null) return error.SessionFailed;
        try admitInterface(iface, version);
        if (server) {
            if (s.servers >= s.limits.server_slots) return error.CapacityExceeded;
        } else if (s.clients >= s.limits.client_slots) return error.CapacityExceeded;
        if (s.serial == std.math.maxInt(u32)) return error.IdentityExhausted;
        var index: usize = 2;
        while (index < s.entries.items.len and s.entries.items[index].iface != null) : (index += 1) {}
        if (index == s.entries.items.len) {
            const limit = if (server) s.clients + s.limits.server_slots else s.limits.client_slots + s.servers;
            if (index >= limit) return error.CapacityExceeded;
            if (index == s.entries.capacity)
                try s.entries.ensureTotalCapacityPrecise(s.gpa, @min(limit, index + index / 2 + 8));
            s.entries.appendAssumeCapacity(.{});
        }
        s.serial += 1;
        const stamp = s.prefix | s.serial;
        s.entries.items[index] = .{ .stamp = stamp, .iface = iface, .version = version, .server = server };
        if (server) s.servers += 1 else s.clients += 1;
        return .{ .id = @fromBackingInt(@as(u32, @intCast(index))), .stamp = stamp };
    }

    fn reserve(s: *State, iface: *const Interface, version: u32) RequestError!Handle {
        return s.reserveSlot(iface, version, false);
    }

    fn discard(s: *State, index: usize) void {
        std.debug.assert(index >= 2 and s.entries.items[index].iface != null);
        if (s.entries.items[index].server) s.servers -= 1 else s.clients -= 1;
        s.entries.items[index] = .{};
    }

    fn adoptOffer(s: *State, unadmitted: *?Proxy, parent: Entry) !Handle {
        const proxy = unadmitted.* orelse return error.InvalidNewId;
        const iface = offerInterface(parent.iface.?) orelse return error.InvalidNewId;
        const raw = c.wl_proxy_get_id(proxy);
        if (raw < protocol.ObjectId.server_start or
            raw - protocol.ObjectId.server_start >= s.limits.server_slots or
            s.slotFor(proxy) != null or c.wl_proxy_get_display(proxy) != s.display or
            c.wl_proxy_get_interface(proxy) != (abiInterface(iface) orelse return error.InvalidNewId))
            return error.InvalidNewId;
        // C's server-created proxy inherits its parent's version. The
        // admitted protocol version is capped by the child interface.
        const version = @min(parent.version, iface.version);
        if (c.wl_proxy_get_version(proxy) != parent.version) return error.UnsupportedVersion;
        const h = try s.reserveSlot(iface, version, true);
        const index: usize = @backingInt(h.id);
        errdefer s.discard(index);
        if (c.wl_proxy_add_dispatcher(proxy, dispatcher, s, s) != 0) return error.DispatcherSetup;
        s.entries.items[index].proxy = proxy;
        unadmitted.* = null;
        return h;
    }

    fn assertLeaseBalance(s: *const State) void {
        std.debug.assert(s.completed_count <= s.prepared_count);
        std.debug.assert(s.cancelled_count <= s.prepared_count - s.completed_count);
        std.debug.assert(s.prepared_count - s.completed_count - s.cancelled_count == @intFromBool(s.prepared != null));
    }

    fn cancelPrepared(s: *State) void {
        s.assertLeaseBalance();
        std.debug.assert(s.prepared != null);
        c.wl_display_cancel_read(s.display);
        s.prepared = null;
        s.cancelled_count += 1;
        s.assertLeaseBalance();
    }

    // zig-audit: acknowledge anyerror
    // reason: Compound request and callback failures retain their original concrete cause.
    fn poison(s: *State, err: anyerror) void {
        if (s.prepared != null) s.cancelPrepared();
        if (s.failure == null) {
            s.failure = err;
            s.lib_error = c.wl_display_get_error(s.display);
        }
    }

    fn healthy(s: *State) !void {
        if (s.failure != null) return error.ConnectionFailed;
        if (c.wl_display_get_error(s.display) != 0) {
            s.poison(error.LibwaylandError);
            return error.LibwaylandError;
        }
    }

    const RequestResolver = struct {
        state: *State,
        /// Resolved adapter entry, valid only during synchronous request admission.
        pub const Ref = *Entry;
        /// C marshaling needs concrete proxy references after checked admission.
        pub const needs_refs = true;
        /// Resolve an exact live or reserved local occurrence before C marshaling.
        pub inline fn resolve(r: RequestResolver, object: Handle, reserved: bool) RequestError!Ref {
            const entry = try r.state.lookup(object, null, !reserved);
            if (reserved and entry.proxy != null) return error.InvalidObject;
            return entry;
        }
        /// Return the checked entry interface and negotiated version.
        pub inline fn metadata(_: RequestResolver, entry: Ref) protocol.request.Metadata {
            return .{ .interface = entry.iface.?, .version = entry.version };
        }
    };

    fn request(s: *State, object: Handle, comptime iface: *const Interface, comptime opcode: u16, args: []const RequestArg, comptime retain_destructor: bool) RequestError!void {
        if (s.failure != null or s.prepared != null or s.foreign_turn != null) return error.SessionFailed;
        const sig = comptime iface.requests[opcode];
        var checked: protocol.request.Checked(sig, RequestResolver) = undefined;
        try protocol.request.check(RequestResolver{ .state = s }, object, iface, opcode, args, &checked);
        const entry = checked.receiver.*;
        if (sig.destructor and entry.wsi_pin != null) return error.InvalidObject;
        const size = checked.size;
        std.debug.assert(s.pending_bytes <= s.limits.outgoing_bytes);
        std.debug.assert(s.pending_fds <= s.limits.outgoing_fds);
        if (size > s.limits.outgoing_bytes - s.pending_bytes or
            sig.fdCount() > s.limits.outgoing_fds - s.pending_fds) return error.CapacityExceeded;
        const child = checked.child_handle;
        const child_abi = if (checked.child) |reserved| abiInterface(reserved.iface.?) orelse return error.UnsupportedVersion else null;
        const child_version = if (checked.child) |reserved| reserved.version else entry.version;
        if (sig.fdCount() > 1) return error.DescriptorPolicy;
        const source: ?protocol.SendFd = if (comptime sig.fdCount() == 1) checked.sources[0] else null;
        if (source) |fd| {
            if (fd == .fixture) return error.DescriptorPolicy;
            if (s.domain.ownsNumber(fd.number())) return error.DescriptorAliased;
            try socket.fd_ops.validate(fd.number(), fd == .move);
        }
        var abi_args: [sig.args.len]c.wl_argument = undefined;
        var arrays: [sig.args.len]c.wl_array = undefined;
        inline for (sig.args, 0..) |spec, i| {
            const arg = checked.wire_args[i];
            abi_args[i] = switch (comptime spec.kind) {
                .int => .{ .i = arg.int },
                .uint => .{ .u = arg.uint },
                .fixed => .{ .f = @backingInt(arg.fixed) },
                .string => .{ .s = if (arg.string) |v| v.ptr else null },
                .array => blk: {
                    // zig-audit: acknowledge const_cast
                    // reason: wl_array uses a mutable C data field; synchronous wl_closure_marshal/send only reads these borrowed array bytes.
                    arrays[i] = .{ .size = arg.array.len, .alloc = 0, .data = @constCast(arg.array.ptr) };
                    break :blk .{ .a = &arrays[i] };
                },
                // zig-audit: acknowledge ptr_cast
                // reason: Pinned wl_proxy begins with wl_object; the shared request checker has resolved the exact live proxy and interface.
                .object => .{ .o = if (checked.refs[i]) |ref| @ptrCast(ref.proxy.?) else null },
                .new_id => .{ .o = null },
                .fd => .{ .h = source.?.number() },
            };
        }
        const flags: u32 = if (sig.destructor and !retain_destructor) c.WL_MARSHAL_FLAG_DESTROY else 0;
        const created = c.wl_proxy_marshal_array_flags(entry.proxy.?, opcode, child_abi, child_version, flags, &abi_args);
        // libwayland consumes a destructor proxy even on marshal failure.
        if (sig.destructor and !retain_destructor) s.discard(@backingInt(object.id));
        if (child) |h| {
            if (created) |p| {
                s.entries.items[@backingInt(h.id)].proxy = p;
                if (c.wl_proxy_add_dispatcher(p, dispatcher, s, s) != 0) {
                    s.poison(error.DispatcherSetup);
                    return error.SessionFailed;
                }
            } else {
                s.poison(error.ProxyCreation);
                return error.SessionFailed;
            }
        }
        if (c.wl_display_get_error(s.display) != 0) {
            s.poison(error.LibwaylandError);
            return error.SessionFailed;
        }
        // C marshal duplicates its descriptor synchronously. The move
        // source is consumed only after successful admission.
        if (source) |fd| if (fd == .move) {
            resources.closeOwned(fd.move.*);
            fd.move.* = -1;
        };
        s.pending_bytes += size;
        s.pending_fds += sig.fdCount();
    }

    /// wl_closure_dispatch clears its FD ownership after the dispatcher
    /// returns, regardless of its result. From entry we own all FD args.
    /// The actual C signature is authoritative even on a failed session.
    fn closeUndelivered(message: [*c]const c.wl_message, args: [*c]c.wl_argument) void {
        var index: usize = 0;
        for (std.mem.span(message.*.signature)) |ch| {
            if (std.ascii.isDigit(ch) or ch == '?') continue;
            if (ch == 'h' and args[index].h >= 0) {
                resources.closeOwned(args[index].h);
                args[index].h = -1;
            }
            index += 1;
        }
    }

    fn dispatcher(
        // zig-audit: acknowledge anyopaque
        // reason: The C dispatcher ABI returns the implementation cookie installed for this stable State.
        implementation: ?*const anyopaque,
        // zig-audit: acknowledge anyopaque
        // reason: The C dispatcher ABI supplies its receiving wl_object pointer; the admitted proxy is checked before delivery.
        target: ?*anyopaque,
        opcode: u32,
        message: [*c]const c.wl_message,
        args: [*c]c.wl_argument,
    ) callconv(.c) c_int {
        defer closeUndelivered(message, args);
        // C creates a proxy during demarshalling, before this callback.
        // Only the pinned data_offer event has a new_id in this adapter.
        // Keep exact local destruction responsibility even after poison.
        // Do not modify the C object argument: its closure owns a ref.
        // zig-audit: acknowledge ptr_cast
        // reason: The admitted single new_id C event carries its freshly created wl_proxy as wl_object.
        var unadmitted: ?Proxy = if (std.mem.eql(u8, std.mem.span(message.*.signature), "n") and args[0].o != null) @ptrCast(args[0].o) else null;
        // zig-audit: acknowledge ptr_cast
        // reason: wl_proxy_add_dispatcher installed exactly this State pointer as the C implementation cookie.
        // zig-audit: acknowledge align_cast
        // reason: The cookie originated as an aligned *State and has not changed address.
        // zig-audit: acknowledge const_cast
        // reason: C exposes the implementation cookie as const; the original State is mutable and owned by this reactor.
        const s: *State = @ptrCast(@alignCast(@constCast(implementation.?)));
        defer if (unadmitted) |child| {
            // C may have queued later object arguments referring to
            // this child. Preserve the exact proxy until the callback
            // batch ends, even when its admission allocation failed.
            // zig-audit: acknowledge ptr_cast
            // reason: The rejected proxy has no installed application context; its unused user_data holds only our exact next proxy.
            c.wl_proxy_set_user_data(child, if (s.rejected) |next| @ptrCast(next) else null);
            s.rejected = child;
        };
        if (s.failure != null) return 0;
        // WSI must use its own event queue. A foreign callback into our
        // registered default-queue owner is not an admitted dispatch.
        if (s.foreign_turn != null) {
            s.poison(error.ForeignDispatch);
            return 0;
        }
        // zig-audit: acknowledge ptr_cast
        // reason: Pinned dispatch_event supplies &proxy->object, the first member of wl_proxy. deliver checks the proxy slot before use.
        s.deliver(@ptrCast(target orelse {
            s.poison(error.InvalidObject);
            return 0;
        }), opcode, args, &unadmitted) catch |err| s.poison(err);
        return 0;
    }

    fn deliver(s: *State, proxy: Proxy, opcode: u32, abi_args: [*c]c.wl_argument, unadmitted: *?Proxy) !void {
        const index = s.slotFor(proxy) orelse return error.InvalidObject;
        const entry = s.entries.items[index];
        const iface = entry.iface.?;
        if (opcode >= iface.events.len) return error.InvalidOpcode;
        const sig = iface.events[opcode];
        if (sig.since > entry.version or sig.args.len > protocol.wire.max_args) return error.InvalidMessage;
        if (sig.fdCount() > s.limits.incoming_fds) return error.CapacityExceeded;
        if (entry.retired) {
            // Keep a late child proxy in C's map until the ordered
            // fence. Later in-flight selection/enter events can still
            // reference its wire ID. Immediate proxy destruction makes
            // C's demarshaller fail on those otherwise legal references.
            if (iface == &wl.Surface.interface or (entry.server and entry.late_parent != 0)) return;
            if (offerInterface(iface) == null) return error.InvalidObject;
            if (opcode == 0) {
                const h = try s.adoptOffer(unadmitted, entry);
                const child = &s.entries.items[@backingInt(h.id)];
                child.retired = true;
                child.late_parent = entry.stamp;
            }
            return;
        }
        var args: [protocol.wire.max_args]protocol.Arg = undefined;
        var stamps: [protocol.wire.max_args]u64 = @splat(0);
        for (sig.args, 0..) |spec, i| {
            const a = abi_args[i];
            args[i] = switch (spec.kind) {
                .int => .{ .int = a.i },
                .uint => .{ .uint = a.u },
                .fixed => .{ .fixed = @fromBackingInt(a.f) },
                .string => .{ .string = if (a.s != null) std.mem.span(a.s) else null },
                .array => blk: {
                    // C demarshalling provides a wl_array even for an empty
                    // value; never dereference an invalid positive extent.
                    const array = (a.a orelse return error.InvalidMessage).*;
                    if (array.size > s.limits.incoming_bytes) return error.CapacityExceeded;
                    if (array.size == 0) break :blk .{ .array = &.{} };
                    const data = array.data orelse return error.InvalidMessage;
                    // zig-audit: acknowledge ptr_cast
                    // reason: C owns the decoded array until callback return; extent and nonnull data were checked above.
                    break :blk .{ .array = @as([*]const u8, @ptrCast(data))[0..array.size] };
                },
                .object => blk: {
                    const retired_focus = (i == 1 and
                        ((iface == &wl.Keyboard.interface and (opcode == 1 or opcode == 2)) or
                            (iface == &wl.Pointer.interface and (opcode == 0 or opcode == 1)) or
                            (iface == &wl.DataDevice.interface and opcode == 1))) or
                        (i == 0 and iface == &zwp.TextInputV3.interface and (opcode == 0 or opcode == 1));
                    if (a.o == null) {
                        // A real null on a nonnullable argument was
                        // already rejected by C. Never invent a handle.
                        if (!spec.nullable and !retired_focus) return error.InvalidObject;
                        break :blk .{ .object = .null };
                    }
                    // zig-audit: acknowledge ptr_cast
                    // reason: C demarshalling supplies wl_object pointers; exact live proxy slot and interface are checked before exposing a handle.
                    const other = s.slotFor(@ptrCast(a.o)) orelse return error.InvalidObject;
                    const value = s.entries.items[other];
                    if (spec.interface) |expected| if (value.iface != expected) return error.InvalidObject;
                    if (value.retired) {
                        if (value.iface == &wl.Surface.interface and retired_focus) break :blk .{ .object = .null };
                        return error.InvalidObject;
                    }
                    stamps[i] = value.stamp;
                    break :blk .{ .object = @fromBackingInt(@as(u32, @intCast(other))) };
                },
                .fd => blk: {
                    try socket.fd_ops.validate(a.h, true);
                    break :blk .{ .fd = a.h };
                },
                .new_id => blk: {
                    if (offerInterface(iface) == null or opcode != 0 or i != 0) return error.UnsupportedVersion;
                    const h = try s.adoptOffer(unadmitted, entry);
                    stamps[i] = h.stamp;
                    break :blk .{ .new_id = h.id };
                },
            };
            if (spec.kind == .string and args[i].string == null and !spec.nullable) return error.InvalidMessage;
        }
        if (sig.destructor) {
            c.wl_proxy_destroy(proxy);
            s.discard(index);
        }
        if (entry.listener) |listener| {
            // The erased listener owns all delivered descriptors, even
            // if typed conversion or the handler subsequently fails.
            for (sig.args, 0..) |spec, i| if (spec.kind == .fd) {
                abi_args[i].h = -1;
            };
            try listener(entry.context, s.borrow(), .{
                .object = @fromBackingInt(@as(u32, @intCast(index))),
                .stamp = entry.stamp,
                .interface = iface,
                .opcode = @intCast(opcode),
                .args = args[0..sig.args.len],
                .arg_stamps = stamps[0..sig.args.len],
                .user_data = entry.context,
                .user_fn = null,
            });
        } else if (offerInterface(iface) != null and opcode == 0) {
            // No consumer accepted ownership. The child is locally
            // tracked; fail closed instead of guessing a later
            // selection/drag classification or destroying too early.
            return error.UnownedServerOffer;
        }
    }

    fn retireAtFence(s: *State, h: Handle, comptime iface: *const Interface, comptime opcode: u16) RequestError!void {
        if (s.failure != null or s.prepared != null or s.foreign_turn != null) return error.SessionFailed;
        const original = try s.lookup(h, iface, true);
        if (original.wsi_pin != null) return error.InvalidObject;
        if (s.retirements.items.len >= s.limits.client_slots) return error.CapacityExceeded;
        if (s.retirements.items.len == s.retirements.capacity)
            try s.retirements.ensureTotalCapacityPrecise(s.gpa, @min(s.limits.client_slots, s.retirements.capacity +| s.retirements.capacity / 2 +| 1));
        try s.request(h, iface, opcode, &.{}, true);
        const entry = try s.lookup(h, iface, true);
        entry.retired = true;
        entry.listener = null;
        entry.context = null;
        errdefer s.poison(error.ProxyRetirement);
        const conn = s.borrow();
        const req = conn.requests();
        const fence = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).sync(req);
        conn.setListener(fence, s, State.retirementFence) catch {
            s.poison(error.ProxyRetirement);
            return error.SessionFailed;
        };
        s.retirements.appendAssumeCapacity(.{ .object = h, .fence = protocol.handle(fence) });
    }

    fn retirementFence(s: *State, _: *Connection, callback: wl.Callback, _: wl.Callback.Event) !void {
        const fence = protocol.handle(callback);
        for (s.retirements.items, 0..) |policy, i| {
            if (!std.meta.eql(fence, policy.fence)) continue;
            const parent = try s.lookup(policy.object, null, false);
            if (!parent.retired or parent.proxy == null) return error.InvalidObject;
            if (offerInterface(parent.iface.?)) |expected| {
                for (s.entries.items, 0..) |*child, index| {
                    if (child.late_parent != policy.object.stamp) continue;
                    std.debug.assert(child.server and child.retired and child.iface == expected);
                    const h: Handle = .{ .id = @fromBackingInt(@as(u32, @intCast(index))), .stamp = child.stamp };
                    child.retired = false;
                    // No application authority is restored.
                    if (expected == &wl.DataOffer.interface)
                        try s.request(h, &wl.DataOffer.interface, 2, &.{}, false)
                    else
                        try s.request(h, &zwp.PrimarySelectionOfferV1.interface, 1, &.{}, false);
                }
            } else if (parent.iface != &wl.Surface.interface) return error.InvalidObject;
            c.wl_proxy_destroy(parent.proxy.?);
            s.discard(@backingInt(policy.object.id));
            // zig-audit: acknowledge discard
            // reason: The exact proxy and fence have retired; the removed value has no separate resources.
            _ = s.retirements.swapRemove(i);
            return;
        }
        return error.InvalidObject;
    }

    fn retireRejected(s: *State) void {
        while (s.rejected) |child| {
            // zig-audit: acknowledge ptr_cast
            // reason: Only the terminal dispatcher stores this exact linked proxy pointer in the rejected child's unused user_data.
            // zig-audit: acknowledge align_cast
            // reason: The original value came from a correctly aligned C proxy.
            s.rejected = if (c.wl_proxy_get_user_data(child)) |next| @ptrCast(@alignCast(next)) else null;
            c.wl_proxy_destroy(child);
        }
    }

    fn dispatch(s: *State) !usize {
        try s.healthy();
        if (s.dispatching or s.prepared != null or s.foreign_turn != null) return error.Reentrant;
        s.dispatching = true;
        defer s.dispatching = false;
        const result = c.wl_display_dispatch_pending(s.display);
        s.retireRejected();
        if (result < 0) s.poison(error.LibwaylandError);
        try s.healthy();
        return @intCast(result);
    }

    fn flush(s: *State) !Connection.Progress {
        try s.healthy();
        if (s.dispatching or s.foreign_turn != null) return error.Reentrant;
        const result = c.wl_display_flush(s.display);
        if (result >= 0) {
            s.pending_bytes = 0;
            s.pending_fds = 0;
            s.foreign_pending = false;
            return if (result == 0) .idle else .transferred;
        }
        switch (errno()) {
            c.EAGAIN => {
                s.blocked_count += 1;
                return .blocked;
            },
            c.EINTR => return .interrupted,
            else => {
                s.poison(error.LibwaylandError);
                return error.LibwaylandError;
            },
        }
    }

    fn destroy(s: *State) void {
        std.debug.assert(s.foreign_turn == null);
        if (s.prepared != null) s.cancelPrepared();
        s.assertLeaseBalance();
        // Retire C-created children already queued but not yet delivered.
        // A failed C parser may prevent dispatch entirely; its private
        // allocations are outside our observable adapter ownership.
        // No application callback can run during this terminal drain.
        s.poison(error.ConnectionClosed);
        if (c.wl_display_get_error(s.display) == 0) {
            // zig-audit: acknowledge discard
            // reason: Only local cleanup is needed; the connection is terminal and no dispatch result can restore authority.
            _ = c.wl_display_dispatch_pending(s.display);
        }
        s.retireRejected();
        for (s.entries.items[2..]) |entry| if (entry.proxy) |p| c.wl_proxy_destroy(p);
        c.wl_display_disconnect(s.display);
        s.retirements.deinit(s.gpa);
        s.entries.deinit(s.gpa);
        s.gpa.destroy(s);
    }
};

fn errno() c_int {
    return c.__errno_location().*;
}

/// Borrowed request facade; no ownership of the C display or local slots.
// zig-audit: acknowledge opaque_type
// reason: Borrowed request authority hides State layout and cannot be copied or destroyed by value.
pub const Requests = opaque {
    inline fn inner(r: *Requests) *State {
        // zig-audit: acknowledge ptr_cast
        // reason: Requests was borrowed from the same State allocation.
        // zig-audit: acknowledge align_cast
        // reason: The opaque pointer originated from a correctly aligned State.
        return @ptrCast(@alignCast(r));
    }
    /// Return the exact display occurrence in this owner domain.
    pub fn display(r: *Requests) Handle {
        return .{ .id = .display, .stamp = r.inner().prefix | 1 };
    }
    /// Reserve one bounded local handle for a qualified interface/version.
    pub fn reserve(r: *Requests, iface: *const Interface, version: u32) RequestError!Handle {
        return r.inner().reserve(iface, version);
    }
    /// Reserve a child at the negotiated parent/interface version.
    pub fn reserveChild(r: *Requests, parent: Handle, iface: *const Interface) RequestError!Handle {
        const s = r.inner();
        const entry = try s.lookup(parent, null, true);
        return s.reserve(iface, @min(entry.version, iface.version));
    }
    /// Discard only an unmaterialized reservation of the exact occurrence.
    pub fn abortReservation(r: *Requests, h: Handle) void {
        const s = r.inner();
        if (s.foreign_turn != null) return;
        const entry = s.lookup(h, null, false) catch return;
        if (entry.proxy == null) s.discard(@backingInt(h.id));
    }
    /// Validate and marshal one generated request using the shared admission contract.
    pub fn requestKnown(r: *Requests, h: Handle, comptime iface: *const Interface, comptime opcode: u16, args: []const RequestArg) RequestError!void {
        if (comptime iface == &wl.Surface.interface and opcode == 0) {
            if (args.len != 0) return error.InvalidArgument;
            return r.inner().retireAtFence(h, iface, opcode);
        }
        return r.inner().request(h, iface, opcode, args, false);
    }
    /// Return negotiated version only for a live exact handle.
    pub fn versionOf(r: *Requests, h: Handle) ?u32 {
        return (r.inner().lookup(h, null, true) catch return null).version;
    }
    /// Return metadata only for a live exact handle.
    pub fn interfaceOf(r: *Requests, h: Handle) ?*const Interface {
        return (r.inner().lookup(h, null, true) catch return null).iface;
    }
};

/// Borrowed opaque connection view; only its stable Owner may close it.
// zig-audit: acknowledge opaque_type
// reason: Only the stable Owner retires the canonical connection; an opaque borrow cannot duplicate ownership.
pub const Connection = opaque {
    inline fn inner(conn: *Connection) *State {
        // zig-audit: acknowledge ptr_cast
        // reason: Connection is the opaque view returned by State.borrow.
        // zig-audit: acknowledge align_cast
        // reason: The original allocation has State alignment.
        return @ptrCast(@alignCast(conn));
    }
    /// One bounded C flush attempt, without waiting on external readiness.
    pub const Progress = enum { idle, blocked, interrupted, transferred };
    /// Borrow the checked request facade of the same stable state.
    pub fn requests(conn: *Connection) *Requests {
        // zig-audit: acknowledge ptr_cast
        // reason: Requests and Connection are borrowed facades of the same stable State, with no layout fields of their own.
        return @ptrCast(conn);
    }
    /// Return the first terminal cause without replacing it with a generic failure.
    // zig-audit: acknowledge anyerror
    // reason: Expose the original terminal callback or protocol cause for diagnosis.
    pub fn failure(conn: *Connection) ?anyerror {
        return conn.inner().failure;
    }
    /// Poison a partially published transaction and retire any prepared read.
    // zig-audit: acknowledge anyerror
    // reason: The caller may have partially published a compound transaction with an application-specific failure.
    pub fn abandon(conn: *Connection, err: anyerror) void {
        conn.inner().poison(err);
    }
    /// Test-only view of the adapter's conservative admitted queue counters.
    pub fn testPendingCounts(conn: *Connection) struct { bytes: usize, fds: usize } {
        if (!@import("builtin").is_test) @compileError("pending counters are test-only");
        const s = conn.inner();
        return .{ .bytes = s.pending_bytes, .fds = s.pending_fds };
    }

    /// Perform one nonblocking C flush; preserve pending accounting on EAGAIN.
    pub fn flushSome(conn: *Connection) !Progress {
        return conn.inner().flush();
    }

    /// Dispatch already-decoded C events without preparing or reading a socket.
    /// Required after PendingEvents; no callbacks while a read lease is live.
    /// Count is the C dispatch count, including display-internal events.
    pub fn dispatchPending(conn: *Connection) !usize {
        return conn.inner().dispatch();
    }
    /// Diagnostic WSI ABI borrow of the actual connection and exact surface.
    pub const WsiHandles = struct {
        display: *c.wl_display,
        surface: *c.wl_surface,
    };

    /// Exact proxy-table pin. Copying the receipt does not extend its lifetime.
    pub const WsiLease = struct {
        handles: WsiHandles,
        surface_stamp: u64,
        serial: u64,
    };

    /// Pin the exact surface at the actual C proxy owner.
    pub fn pinWsi(conn: *Connection, surface: wl.Surface) !WsiLease {
        const s = conn.inner();
        try s.healthy();
        if (s.prepared != null or s.dispatching or s.foreign_turn != null) return error.Reentrant;
        const entry = try s.lookup(protocol.handle(surface), &wl.Surface.interface, true);
        if (entry.wsi_pin != null) return error.RoleUnavailable;
        if (s.wsi_epoch == std.math.maxInt(u64)) return error.IdentityExhausted;
        s.wsi_epoch += 1;
        entry.wsi_pin = s.wsi_epoch;
        return .{
            // zig-audit: acknowledge ptr_cast
            // reason: Exact live wl_surface proxy checked by the typed request table.
            .handles = .{ .display = s.display, .surface = @ptrCast(entry.proxy.?) },
            .surface_stamp = surface.stamp,
            .serial = s.wsi_epoch,
        };
    }

    /// Validate a live occurrence even after connection failure.
    pub fn checkWsi(conn: *Connection, surface: wl.Surface, lease: WsiLease) !void {
        const s = conn.inner();
        const entry = s.lookup(protocol.handle(surface), &wl.Surface.interface, true) catch return error.StaleWsiLease;
        if (lease.surface_stamp != surface.stamp or entry.wsi_pin != lease.serial) return error.StaleWsiLease;
    }

    /// The proxy table is the single lifetime authority.
    pub fn wsiPinned(conn: *Connection, surface: wl.Surface) bool {
        const entry = conn.inner().lookup(protocol.handle(surface), &wl.Surface.interface, true) catch return false;
        return entry.wsi_pin != null;
    }

    /// Consume the pin only after foreign objects have retired.
    pub fn unpinWsi(conn: *Connection, surface: wl.Surface, lease: WsiLease) !void {
        try conn.checkWsi(surface, lease);
        const s = conn.inner();
        if (s.prepared != null or s.dispatching or s.foreign_turn != null) return error.Reentrant;
        const entry = try s.lookup(protocol.handle(surface), &wl.Surface.interface, true);
        entry.wsi_pin = null;
    }

    /// Exact occurrence and serial of one exclusive foreign C API turn.
    pub const ForeignTurn = struct {
        occurrence: u64,
        serial: u64,
    };

    /// Query the actual transport owner, never a duplicate window flag.
    pub fn foreignActive(conn: *Connection) bool {
        return conn.inner().foreign_turn != null;
    }

    /// Admit one foreign WSI turn only after flushing our tracked requests
    /// and with no live prepared read or callback dispatch.
    pub fn beginForeign(conn: *Connection) !ForeignTurn {
        const s = conn.inner();
        try s.healthy();
        if (s.dispatching or s.prepared != null or s.foreign_turn != null) return error.Reentrant;
        if (s.foreign_epoch == std.math.maxInt(u64)) return error.IdentityExhausted;
        switch (try s.flush()) {
            .idle, .transferred => {},
            .blocked, .interrupted => return error.ForeignFlushPending,
        }
        return conn.admitForeign();
    }

    fn admitForeign(conn: *Connection) !ForeignTurn {
        const s = conn.inner();
        if (s.dispatching or s.prepared != null or s.foreign_turn != null) return error.Reentrant;
        if (s.foreign_epoch == std.math.maxInt(u64)) return error.IdentityExhausted;
        s.foreign_epoch += 1;
        s.foreign_turn = s.foreign_epoch;
        return .{ .occurrence = s.prefix | 1, .serial = s.foreign_epoch };
    }

    /// Exclusive teardown authority for a still-pinned foreign surface.
    /// Does not require a healthy socket or successful outbound flush.
    /// Caller may only recover or destroy its foreign objects in this turn.
    pub fn beginForeignRetirement(conn: *Connection, surface: wl.Surface, lease: WsiLease) !ForeignTurn {
        try conn.checkWsi(surface, lease);
        return conn.admitForeign();
    }

    /// Consume this exact turn even if the post-foreign flush fails.
    /// Driver-private queued bytes cannot be counted by the adapter:
    /// retain a writable interest until libwayland confirms their flush.
    pub fn endForeign(conn: *Connection, turn: ForeignTurn) !Progress {
        const s = conn.inner();
        if (turn.occurrence != s.prefix | 1 or s.foreign_turn != turn.serial) return error.StaleForeignTurn;
        s.foreign_turn = null;
        s.foreign_pending = true;
        return s.flush();
    }

    /// Register a concrete typed callback and stable context for an exact live handle.
    pub fn setListener(
        conn: *Connection,
        // zig-audit: acknowledge anytype
        // reason: The generated object type supplies the exact interface and typed event decoder.
        object: anytype,
        // zig-audit: acknowledge anytype
        // reason: A stable consumer-owned context retains its concrete type, or void for a stateless callback.
        context: anytype,
        // zig-audit: acknowledge anytype
        // reason: The instantiation checks the typed callback and its error set before erasing it.
        comptime handler: anytype,
    ) !void {
        const s = conn.inner();
        if (s.failure != null or s.prepared != null or s.foreign_turn != null) return error.InvalidObject;
        const T = @TypeOf(object);
        const Ctx = @TypeOf(context);
        const entry = try s.lookup(protocol.handle(object), &T.interface, true);
        const Trampoline = struct {
            // zig-audit: acknowledge anyopaque
            // reason: Erased callback cookie is restored to the concrete registration context below.
            // zig-audit: acknowledge anyerror
            // reason: The trampoline preserves generated decode and consumer callback errors.
            fn call(data: ?*anyopaque, connection: *Connection, message: protocol.Message) anyerror!void {
                // zig-audit: acknowledge ptr_cast
                // reason: This trampoline is instantiated for the exact type registered with the stored cookie.
                // zig-audit: acknowledge align_cast
                // reason: The cookie preserves the original concrete pointer alignment and lifetime.
                const ctx: Ctx = if (Ctx == void) {} else @ptrCast(@alignCast(data.?));
                const event = T.Event.decode(message) catch |err| {
                    for (message.args) |arg| switch (arg) {
                        .fd => |fd| resources.closeOwned(fd),
                        else => {},
                    };
                    return err;
                };
                const result = handler(ctx, connection, T{ .id = message.object, .stamp = message.stamp }, event);
                if (@typeInfo(@TypeOf(result)) == .error_union) try result;
            }
        };
        // zig-audit: acknowledge ptr_cast
        // reason: Only the paired typed trampoline reads the erased borrowed context.
        // zig-audit: acknowledge const_cast
        // reason: Shared Message cookie type is mutable; the typed trampoline restores the original const qualification.
        entry.context = if (Ctx == void) null else @ptrCast(@constCast(context));
        entry.listener = Trampoline.call;
    }
    /// Retire a data-device parent without retaining application context.
    /// Keep the C proxy until an ordered sync proves earlier events have
    /// dispatched. Its local handle is invalid immediately after release.
    // zig-audit: acknowledge anytype
    // reason: Match the Zig-wire typed late-child retirement contract for the admitted core tuple.
    pub fn retireWithLateChild(conn: *Connection, object: anytype, comptime release_opcode: u16, comptime event_opcode: u16, comptime child_destroy_opcode: u16) RequestError!void {
        const T = @TypeOf(object);
        if (comptime event_opcode != 0 or
            !((T == wl.DataDevice and release_opcode == 2 and child_destroy_opcode == 2) or
                (T == zwp.PrimarySelectionDeviceV1 and release_opcode == 1 and child_destroy_opcode == 1)))
            @compileError("unsupported C late-child retirement tuple");
        return conn.inner().retireAtFence(protocol.handle(object), &T.interface, release_opcode);
    }

    /// Same local-only callback retirement. libwayland owns the wire
    /// tombstone and delete_id processing after wl_proxy_destroy.
    // zig-audit: acknowledge anytype
    // reason: Generated handle extraction also permits a wrong-interface handle to be refused before local retirement.
    pub fn retireCallback(conn: *Connection, object: anytype) !void {
        const s = conn.inner();
        // Local proxy destruction is valid even after a poisoned connection.
        // No request is sent and no future dispatch may reach this listener.
        if (s.prepared != null or s.foreign_turn != null) return error.InvalidObject;
        const h = protocol.handle(object);
        const entry = try s.lookup(h, &wl.Callback.interface, true);
        c.wl_proxy_destroy(entry.proxy.?);
        s.discard(@backingInt(h.id));
    }

    /// Remove only the exact live callback authority.
    // zig-audit: acknowledge anytype
    // reason: Concrete generated object type supplies the interface for exact occurrence lookup.
    pub fn clearListener(conn: *Connection, object: anytype) !void {
        const s = conn.inner();
        if (s.failure != null or s.prepared != null or s.foreign_turn != null) return error.InvalidObject;
        const entry = try s.lookup(protocol.handle(object), &@TypeOf(object).interface, true);
        entry.listener = null;
        entry.context = null;
    }
};

/// The shared Zig/libwayland socket and descriptor ownership domain.
pub const Domain = claims.Domain;

/// Single-reactor owner, stable address. Same borrowed lifetime contract
/// as the internal transport. libwayland's private copies/queues remain
/// libwayland-owned, not an introspected Zig wire descriptor table.
pub const Owner = struct {
    anchor: ?*Owner = null,
    state: ?*State = null,

    fn check(o: *Owner) !void {
        try claims.checkOwner(o);
    }
    fn available(o: *Owner, d: *Domain) !void {
        try o.check();
        if (o.state != null) return error.OwnerBusy;
        try d.check();
    }
    fn live(o: *Owner) !*State {
        try o.check();
        return o.state orelse error.NoConnection;
    }
    /// Borrow a connection from its canonical live owner.
    pub fn borrow(o: *Owner) !*Connection {
        return (try o.live()).borrow();
    }

    /// Resolve and consume the caller environment endpoint, with no fallback.
    pub fn connect(o: *Owner, d: *Domain, gpa: std.mem.Allocator, env: *std.process.Environ.Map, limits: Limits) !*Connection {
        try o.available(d);
        return o.admit(d, gpa, try d.connect(env), limits);
    }
    /// Transfer exact connected socket authority into this owner/domain.
    pub fn adopt(o: *Owner, d: *Domain, gpa: std.mem.Allocator, source: *Fd, limits: Limits) !*Connection {
        try o.available(d);
        return o.admit(d, gpa, try d.adopt(source), limits);
    }
    fn admit(o: *Owner, d: *Domain, gpa: std.mem.Allocator, claim: claims.Claim, limits: Limits) !*Connection {
        const fd = claim.fd;
        var owns_fd = true;
        errdefer if (owns_fd) resources.closeOwned(fd);
        // C buffer limits round to a power of two, minimum 4096. Admit
        // exact equal power-of-two input/output limits for this subset.
        if (limits.client_slots < 2 or limits.client_slots > 4096 or limits.server_slots > 4096 or
            limits.incoming_bytes != limits.outgoing_bytes or
            limits.incoming_bytes < 4096 or limits.incoming_bytes > 1024 * 1024 or
            !std.math.isPowerOfTwo(limits.incoming_bytes) or limits.outgoing_fds > 256)
            return error.InvalidLimits;
        const prefix = try protocol.Session.allocateOwnerPrefix();
        const s = try gpa.create(State);
        errdefer gpa.destroy(s);
        // This ABI consumes fd even on constructor failure.
        owns_fd = false;
        const display = c.wl_display_connect_to_fd(fd) orelse return error.LibwaylandConnect;
        errdefer c.wl_display_disconnect(display);
        c.wl_display_set_max_buffer_size(display, limits.incoming_bytes);
        s.* = .{ .gpa = gpa, .display = display, .claim = claim, .owner = o, .domain = d, .prefix = prefix, .limits = limits };
        try s.entries.ensureTotalCapacityPrecise(gpa, 2);
        s.entries.appendAssumeCapacity(.{});
        // zig-audit: acknowledge ptr_cast
        // reason: Pinned wl_display begins with wl_proxy, and the display constructor returned this live owned object.
        s.entries.appendAssumeCapacity(.{ .stamp = prefix | 1, .iface = &wl.Display.interface, .version = 1, .proxy = @ptrCast(display) });
        d.link(&s.claim);
        o.state = s;
        return s.borrow();
    }

    /// Readiness record containing exact connection occurrence and unique C read lease.
    pub const Interest = claims.Interest;

    /// Prepare exactly one C read lease; PendingEvents requires caller dispatch first.
    pub fn interest(o: *Owner) !Interest {
        const s = try o.live();
        try s.healthy();
        if (s.dispatching or s.prepared != null or s.foreign_turn != null) return error.Reentrant;
        if (s.lease_serial == std.math.maxInt(u64)) return error.IdentityExhausted;
        if (c.wl_display_prepare_read(s.display) != 0) {
            if (errno() == c.EAGAIN) return error.PendingEvents;
            s.poison(error.LibwaylandError);
            return error.LibwaylandError;
        }
        s.assertLeaseBalance();
        s.lease_serial += 1;
        s.prepared = s.lease_serial;
        s.prepared_count += 1;
        s.assertLeaseBalance();
        return .{ .occurrence = s.prefix | 1, .lease = s.lease_serial, .poll = .{
            .fd = s.claim.fd,
            .events = linux.POLL.IN | (if (s.pending_bytes != 0 or s.foreign_pending) @as(i16, linux.POLL.OUT) else 0),
            .revents = 0,
        } };
    }
    fn checked(o: *Owner, ready: Interest) !*State {
        const s = try o.live();
        const prepared = s.prepared orelse return error.StaleInterest;
        if (s.prefix | 1 != ready.occurrence or s.claim.fd != ready.poll.fd or prepared != ready.lease)
            return error.StaleInterest;
        s.assertLeaseBalance();
        return s;
    }
    /// Consume the exact unused read lease, without reading or dispatching.
    pub fn cancel(o: *Owner, ready: Interest) !void {
        const s = try o.checked(ready);
        s.cancelPrepared();
    }
    /// Consume exact readiness, dispatch readable events and service writable requests.
    pub fn advance(o: *Owner, ready: Interest) !void {
        const s = try o.checked(ready);
        const events = ready.poll.revents;
        if (events & linux.POLL.NVAL != 0) {
            s.poison(error.ConnectionClosed);
            return error.ConnectionClosed;
        }
        if (events & (linux.POLL.IN | linux.POLL.ERR | linux.POLL.HUP) != 0) {
            try o.finishRead(ready);
            // zig-audit: acknowledge discard
            // reason: Callbacks deliver state synchronously; a reactor turn need not publish C's internal event count.
            _ = try s.dispatch();
        } else try o.cancel(ready);
        if (events & linux.POLL.OUT != 0) {
            // zig-audit: acknowledge discard
            // reason: Exact pending byte/FD and blocked counters belong to State.flush; next interest reports remaining writable work.
            _ = try s.flush();
        }
        s.assertLeaseBalance();
    }
    fn finishRead(o: *Owner, ready: Interest) !void {
        const s = try o.checked(ready);
        // read_events consumes preparation on both success and error.
        s.prepared = null;
        s.completed_count += 1;
        s.assertLeaseBalance();
        if (c.wl_display_read_events(s.display) != 0) {
            s.poison(error.LibwaylandError);
            return error.LibwaylandError;
        }
    }

    /// Monotonic counters for prepared, completed, cancelled and blocked turns.
    pub const LeaseStats = struct {
        prepared: u64,
        completed: u64,
        cancelled: u64,
        blocked: u64,
    };

    /// Snapshot read accounting for the exact live owner.
    pub fn leaseStats(o: *Owner) !LeaseStats {
        const s = try o.live();
        return .{ .prepared = s.prepared_count, .completed = s.completed_count, .cancelled = s.cancelled_count, .blocked = s.blocked_count };
    }

    /// Retire canonical owner, including outstanding read lease and all C proxies.
    pub fn close(o: *Owner) !void {
        try o.check();
        const s = o.state orelse return;
        if (s.owner != o) return error.InvalidOwner;
        if (s.dispatching or s.foreign_turn != null) return error.Reentrant;
        for (s.entries.items) |entry| if (entry.wsi_pin != null) return error.ForeignSurfacesLive;
        o.state = null;
        s.domain.unlink(&s.claim);
        s.destroy();
    }
};

const testing = std.testing;
const fixture = @import("socket-proof");
const pair = fixture.sockets;
const fdCount = @import("socket-proof").fdCount;

fn fixtureFlush(conn: *Connection) !void {
    const progress = try conn.flushSome();
    try testing.expect(progress == .idle or progress == .transferred);
    try testing.expectEqual(@as(usize, 0), conn.inner().pending_bytes);
    try testing.expectEqual(@as(usize, 0), conn.inner().pending_fds);
}

fn expectClosed(fd: Fd) !void {
    try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
}

fn readyFor(o: *Owner, events: i16) !Owner.Interest {
    var interest = try o.interest();
    interest.poll.revents = events;
    return interest;
}

fn sync(conn: *Connection) !wl.Callback {
    const req = conn.requests();
    return (wl.Display{ .id = .display, .stamp = req.display().stamp }).sync(req);
}

test "generated Zig and C metadata agree for all admitted role and input interfaces" {
    inline for (.{ wl.Display, wl.Registry, wl.Callback, wl.Compositor, wl.Surface, wl.Region, wl.Shm, wl.ShmPool, wl.Buffer, wl.Output, wl.Seat, wl.Keyboard, wl.Pointer, wl.DataDeviceManager, wl.DataDevice, wl.DataOffer, wl.DataSource, zwp.PrimarySelectionDeviceManagerV1, zwp.PrimarySelectionDeviceV1, zwp.PrimarySelectionOfferV1, zwp.PrimarySelectionSourceV1, wp.CursorShapeManagerV1, wp.CursorShapeDeviceV1, zwp.TextInputManagerV3, zwp.TextInputV3, xdg.WmBase, zxdg.OutputManagerV1, zxdg.OutputV1, xdg.ActivationV1, xdg.ActivationTokenV1, xdg.Surface, xdg.Toplevel, zwlr.LayerShellV1, zwlr.LayerSurfaceV1, wp.Viewporter, wp.Viewport, wp.FractionalScaleManagerV1, wp.FractionalScaleV1 }) |T| {
        try testing.expect(metadataMatches(&T.interface, abiInterface(&T.interface).?));
    }
}

test "real libwayland prepared read singular cancellation, pending events, dispatch and stale lease" {
    const baseline = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var source = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &source, .{});
        const initial = try owner.interest();
        try testing.expectError(error.Reentrant, owner.interest());
        try testing.expectError(error.Reentrant, conn.dispatchPending());
        try testing.expectError(error.SessionFailed, sync(conn));
        try owner.cancel(initial);
        try testing.expectError(error.StaleInterest, owner.cancel(initial));

        // Real timeout with no readable socket. Retire preparation before
        // handling another fd or attempting a new lease.
        const waiting = try owner.interest();
        var fds = [_]linux.pollfd{waiting.poll};
        try testing.expectEqual(wait.Result.timeout, try wait.until(&fds, (try wait.nowNs()) + 5 * std.time.ns_per_ms));
        try owner.cancel(waiting);
        const cb = try sync(conn);
        const Counter = struct {
            count: usize = 0,
            fn done(self: *@This(), _: *Connection, _: wl.Callback, _: wl.Callback.Event) void {
                self.count += 1;
            }
        };
        var counter: Counter = .{};
        try conn.setListener(cb, &counter, Counter.done);
        try fixtureFlush(conn);
        const actual_id = c.wl_proxy_get_id(owner.state.?.entries.items[@backingInt(cb.id)].proxy.?);
        const words = [_]u32{ actual_id, 12 << 16, 42, 1, 12 << 16 | 1, actual_id };
        try testing.expectEqual(@as(usize, @sizeOf(@TypeOf(words))), linux.write(sockets[1], std.mem.asBytes(&words), @sizeOf(@TypeOf(words))));
        const read = try readyFor(&owner, linux.POLL.IN);
        try owner.finishRead(read);
        try testing.expectError(error.StaleInterest, owner.advance(read));
        try testing.expectError(error.PendingEvents, owner.interest());
        try testing.expectEqual(@as(usize, 0), counter.count);
        try testing.expect((try conn.dispatchPending()) > 0);
        try testing.expectEqual(@as(usize, 1), counter.count);
        try testing.expectEqual(@as(usize, 0), try conn.dispatchPending());
        try testing.expectError(error.InvalidObject, conn.setListener(cb, &counter, Counter.done));
        const fresh_cb = try sync(conn);
        try testing.expectEqual(cb.id, fresh_cb.id);
        try testing.expect(cb.stamp != fresh_cb.stamp);
        try testing.expectError(error.InvalidObject, conn.clearListener(cb));
        const stats = try owner.leaseStats();
        try testing.expectEqual(stats.prepared, stats.completed + stats.cancelled);
        try testing.expectEqual(@as(u64, 3), stats.prepared);
        try testing.expectEqual(@as(u64, 1), stats.completed);
        try testing.expectEqual(@as(u64, 2), stats.cancelled);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "owner cancellation when another fd wakes, same cookie and stale readiness across reopen" {
    const baseline = try fdCount();
    {
        var domain = Domain.init(2);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var a: Owner = .{};
        defer a.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var b: Owner = .{};
        defer b.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        const first = try pair();
        defer fixture.close(first[1]);
        var source = first[0];
        const conn_a = try a.adopt(&domain, testing.allocator, &source, .{});
        try testing.expectEqual(conn_a, try a.borrow());
        try testing.expectEqual(@as(Fd, -1), source);
        var same = first[0];
        try testing.expectError(error.DuplicateSocket, b.adopt(&domain, testing.allocator, &same, .{}));
        try testing.expectEqual(@as(Fd, -1), same);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(first[0], linux.F.GETFD, 0)));
        const rc = linux.fcntl(first[0], linux.F.DUPFD_CLOEXEC, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        var alias: Fd = @intCast(rc);
        try testing.expectError(error.DuplicateSocket, b.adopt(&domain, testing.allocator, &alias, .{}));
        try expectClosed(@intCast(rc));
        const second = try pair();
        defer fixture.close(second[1]);
        var next = second[0];
        const conn_b = try b.adopt(&domain, testing.allocator, &next, .{});
        try testing.expectEqual(conn_b, try b.borrow());
        try testing.expectEqual(@as(Fd, -1), next);
        var copied = a;
        try testing.expectError(error.InvalidOwner, copied.close());
        try testing.expectError(error.DomainBusy, domain.deinit());
        const old = try a.interest();
        const other = try b.interest();
        try testing.expectError(error.StaleInterest, b.cancel(old));
        try testing.expectError(error.StaleInterest, a.advance(other));
        var pipes: [2]Fd = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipes, .{ .CLOEXEC = true })));
        defer fixture.close(pipes[0]);
        defer fixture.close(pipes[1]);
        try testing.expectEqual(@as(usize, 1), linux.write(pipes[1], "c", 1));
        var fds = [_]linux.pollfd{ old.poll, .{ .fd = pipes[0], .events = linux.POLL.IN, .revents = 0 } };
        try testing.expectEqual(wait.Result.ready, try wait.until(&fds, (try wait.nowNs()) + std.time.ns_per_s));
        try testing.expectEqual(@as(i16, 0), fds[0].revents);
        try a.advance(old); // zero revents: cancel exactly once.
        try b.cancel(other);
        try testing.expectEqual(@as(u64, 1), (try a.leaseStats()).cancelled);
        const outstanding = try a.interest();
        try a.close(); // cancel before disconnect.
        try testing.expectError(error.NoConnection, a.cancel(outstanding));
        const replacement = try pair();
        defer fixture.close(replacement[1]);
        var new_fd = replacement[0];
        try testing.expectEqual(old.poll.fd, new_fd);
        const reopened = try a.adopt(&domain, testing.allocator, &new_fd, .{});
        try testing.expectEqual(reopened, try a.borrow());
        try testing.expectEqual(@as(Fd, -1), new_fd);
        const fresh = try a.interest();
        try testing.expectError(error.StaleInterest, a.advance(outstanding));
        try a.cancel(fresh);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "actual libwayland EOF consumes prepared read and retains kernel failure" {
    const baseline = try fdCount();
    {
        const sockets = try pair();
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var source = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &source, .{});
        const interest = try readyFor(&owner, linux.POLL.HUP);
        fixture.close(sockets[1]);
        try testing.expectError(error.LibwaylandError, owner.advance(interest));
        try testing.expect((conn.failure() orelse return error.ExpectedFailure) == error.LibwaylandError);
        try testing.expectEqual(@as(c_int, c.EPIPE), owner.state.?.lib_error);
        try testing.expectError(error.StaleInterest, owner.cancel(interest));
        try testing.expectError(error.ConnectionFailed, owner.interest());
        const stats = try owner.leaseStats();
        try testing.expectEqual(stats.prepared, stats.completed + stats.cancelled);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "libwayland constructor refusal and stable owner rollback are bounded" {
    const baseline = try fdCount();
    {
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        for (0..2) |i| {
            const sockets = try pair();
            defer fixture.close(sockets[1]);
            var source = sockets[0];
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
            try testing.expectError(error.OutOfMemory, owner.adopt(&domain, failing.allocator(), &source, .{}));
            try testing.expectEqual(@as(Fd, -1), source);
            try expectClosed(sockets[0]);
            try testing.expectEqual(@as(usize, 0), domain.count);
        }
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var source = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &source, .{ .client_slots = 3 });
        const cb = try sync(conn);
        try testing.expectError(error.CapacityExceeded, sync(conn));
        try testing.expectEqual(@as(?u32, 1), conn.requests().versionOf(protocol.handle(cb)));
        try testing.expectEqual(@as(usize, 3), owner.state.?.entries.capacity);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "real libwayland flush EAGAIN retains lease and exact queued bytes" {
    const baseline = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var source = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &source, .{});
        const snd: c_int = 2048;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setsockopt(sockets[0], linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&snd).ptr, @sizeOf(c_int))));
        const req = conn.requests();
        const display: wl.Display = .{ .id = .display, .stamp = req.display().stamp };
        const registry = try display.getRegistry(req);
        const compositor = try registry.bind(req, 1, wl.Compositor, 4);
        const region = try compositor.createRegion(req);
        const region_id = c.wl_proxy_get_id(owner.state.?.entries.items[@backingInt(region.id)].proxy.?);
        for (0..1800) |i| try region.add(req, @intCast(i), 0, 64, 32);
        try region.destroy(req);
        const bytes = owner.state.?.pending_bytes;
        try testing.expectEqual(Connection.Progress.blocked, try conn.flushSome());
        const lease = try owner.interest();
        try testing.expect(lease.poll.events & linux.POLL.OUT != 0);
        try owner.cancel(lease);
        const words = try testing.allocator.alloc(u32, bytes / 4);
        const actual = std.mem.sliceAsBytes(words);
        defer testing.allocator.free(words);
        var pos: usize = 0;
        for (0..8192) |_| {
            if (pos < bytes) {
                const n = linux.recvfrom(sockets[1], actual[pos..].ptr, @min(bytes - pos, 257), linux.MSG.DONTWAIT, null, null);
                switch (linux.errno(n)) {
                    .SUCCESS => pos += n,
                    .AGAIN => {},
                    else => return error.ReadFailed,
                }
            }
            switch (try conn.flushSome()) {
                .idle, .transferred => try testing.expectEqual(@as(usize, 0), owner.state.?.pending_bytes),
                .blocked, .interrupted => try testing.expect(owner.state.?.pending_bytes != 0),
            }
            if (pos == bytes and owner.state.?.pending_bytes == 0) break;
        }
        try testing.expectEqual(bytes, pos);
        // registry, bind and region constructor precede the region.add batch.
        const header_words = (bytes - 1800 * 24 - 8) / 4;
        for (0..1800) |i| {
            const w = words[header_words + i * 6 ..][0..6];
            try testing.expectEqualSlices(u32, &.{ region_id, 24 << 16 | 1, @intCast(i), 0, 64, 32 }, w);
        }
        try testing.expectEqualSlices(u32, &.{ region_id, 8 << 16 }, words[words.len - 2 ..]);
        try testing.expect(owner.state.?.blocked_count > 0);
        try testing.expectEqual(@as(usize, 0), owner.state.?.pending_bytes);
        std.debug.print("libwayland backpressure: {d} bytes, {d} blocked flushes, exact region requests\n", .{ bytes, owner.state.?.blocked_count });
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "libwayland duplicate and move retain exact descriptor contents after numeric reuse" {
    const proof = @import("socket-proof");
    const baseline = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var source = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &source, .{ .outgoing_fds = 2 });
        const req = conn.requests();
        const registry = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).getRegistry(req);
        const shm = try registry.bind(req, 1, wl.Shm, 1);
        const original = try proof.marker(0);
        defer fixture.close(original);
        const replacement = try proof.marker(93);
        defer fixture.close(replacement);
        const duplicated_pool = try shm.createPool(req, .{ .duplicate = original }, 4096);
        try testing.expectEqual(@as(?u32, 1), req.versionOf(protocol.handle(duplicated_pool)));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.dup3(replacement, original, linux.SOCK.CLOEXEC)));
        try proof.expectMarker(original, 93);
        var moving = try proof.marker(1);
        defer if (moving >= 0) {
            fixture.close(moving);
        };
        const old_number = moving;
        const moved_pool = try shm.createPool(req, .{ .move = &moving }, 4096);
        try testing.expectEqual(@as(?u32, 1), req.versionOf(protocol.handle(moved_pool)));
        try testing.expect(duplicated_pool.stamp != moved_pool.stamp);
        try testing.expectEqual(@as(Fd, -1), moving);
        try expectClosed(old_number);
        var refused = try proof.marker(2);
        defer if (refused >= 0) {
            fixture.close(refused);
        };
        const refused_number = refused;
        const bytes = owner.state.?.pending_bytes;
        try testing.expectError(error.CapacityExceeded, shm.createPool(req, .{ .move = &refused }, 4096));
        try testing.expectEqual(refused_number, refused);
        try testing.expectEqual(bytes, owner.state.?.pending_bytes);
        try testing.expectEqual(@as(usize, 2), owner.state.?.pending_fds);
        try fixtureFlush(conn);
        var buffer: [4096]u8 = undefined;
        var pos: usize = 0;
        var index: usize = 0;
        for (0..64) |_| {
            if (pos == bytes) break;
            pos += try proof.drainPeer(sockets[1], buffer[pos..][0..@min(257, bytes - pos)], &index);
        }
        try testing.expectEqual(bytes, pos);
        try testing.expectEqual(@as(usize, 2), index);
        try proof.expectMarker(original, 93);
        try proof.expectMarker(refused, 2);
        // Retire while another C-owned descriptor is still queued.
        const final_pool = try shm.createPool(req, .{ .duplicate = refused }, 4096);
        try testing.expectEqual(@as(?u32, 1), req.versionOf(protocol.handle(final_pool)));
        try testing.expectEqual(@as(usize, 1), owner.state.?.pending_fds);
        try owner.close();
        try proof.expectMarker(refused, 2);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "libwayland actual EINTR cancels each lease against one absolute deadline" {
    const Signals = @import("socket-proof").Signals;
    const sockets = try pair();
    defer fixture.close(sockets[1]);
    var domain = Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
    var owner: Owner = .{};
    defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
    var source = sockets[0];
    const conn = try owner.adopt(&domain, testing.allocator, &source, .{});
    const action: linux.Sigaction = .{ .handler = .{ .handler = Signals.handler }, .mask = linux.sigemptyset(), .flags = 0 };
    var previous: linux.Sigaction = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.USR1, &action, &previous)));
    defer {
        const result = linux.errno(linux.sigaction(.USR1, &previous, null));
        if (result != .SUCCESS) std.debug.panic("fixture signal handler restoration: {t}", .{result});
    }
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, .USR1);
    var old_mask: linux.sigset_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigprocmask(linux.SIG.UNBLOCK, &mask, &old_mask)));
    defer {
        const result = linux.errno(linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null));
        if (result != .SUCCESS) std.debug.panic("fixture signal mask restoration: {t}", .{result});
    }
    @atomicStore(u32, &Signals.received, 0, .monotonic);
    const timer = try Signals.timer();
    defer Signals.stopTimer(timer);
    const start = try wait.nowNs();
    const deadline = start + 50 * std.time.ns_per_ms;
    var interrupts: usize = 0;
    while (true) {
        const lease = try owner.interest();
        var fds = [_]linux.pollfd{lease.poll};
        const result = try wait.until(&fds, deadline);
        try owner.cancel(lease);
        switch (result) {
            .timeout => break,
            .interrupted => interrupts += 1,
            .ready => return error.UnexpectedReadiness,
        }
    }
    const elapsed = (try wait.nowNs()) - start;
    try testing.expect(interrupts > 0 and elapsed >= 50 * std.time.ns_per_ms and elapsed < 500 * std.time.ns_per_ms);
    const stats = try owner.leaseStats();
    try testing.expectEqual(stats.prepared, stats.cancelled);
    try testing.expectEqual(@as(u64, 0), stats.completed);
    try testing.expect(conn.failure() == null);
    std.debug.print("libwayland EINTR: {d} actual interrupted waits, {d}us, all leases retired\n", .{ interrupts, elapsed / std.time.ns_per_us });
}

test "libwayland callback may queue requests but cannot close or prepare a nested read" {
    const sockets = try pair();
    defer fixture.close(sockets[1]);
    var domain = Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
    var owner: Owner = .{};
    defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
    var source = sockets[0];
    const conn = try owner.adopt(&domain, testing.allocator, &source, .{});
    const cb = try sync(conn);
    const Probe = struct {
        owner: *Owner,
        done: bool = false,
        fn handle(self: *@This(), connection: *Connection, _: wl.Callback, _: wl.Callback.Event) !void {
            try testing.expectError(error.Reentrant, self.owner.close());
            try testing.expectError(error.Reentrant, self.owner.interest());
            try testing.expectError(error.Reentrant, connection.flushSome());
            try testing.expectError(error.Reentrant, connection.dispatchPending());
            const queued = try sync(connection);
            try testing.expectEqual(@as(?u32, 1), connection.requests().versionOf(protocol.handle(queued)));
            self.done = true;
        }
    };
    var probe: Probe = .{ .owner = &owner };
    try conn.setListener(cb, &probe, Probe.handle);
    try fixtureFlush(conn);
    const id = c.wl_proxy_get_id(owner.state.?.entries.items[@backingInt(cb.id)].proxy.?);
    const words = [_]u32{ id, 12 << 16, 42, 1, 12 << 16 | 1, id };
    try testing.expectEqual(@as(usize, @sizeOf(@TypeOf(words))), linux.write(sockets[1], std.mem.asBytes(&words), @sizeOf(@TypeOf(words))));
    try owner.advance(try readyFor(&owner, linux.POLL.IN));
    try testing.expect(probe.done and conn.failure() == null);
    try testing.expectEqual(@as(usize, 12), owner.state.?.pending_bytes);
}

test "retire exact callback locally; delete_id without done and late done cannot reach retired owner" {
    const baseline = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const req = conn.requests();
        const display: wl.Display = .{ .id = .display, .stamp = req.display().stamp };
        try testing.expectError(error.InvalidObject, conn.retireCallback(display));
        const Probe = struct {
            count: usize = 0,
            fn done(self: *@This(), _: *Connection, _: wl.Callback, _: wl.Callback.Event) void {
                self.count += 1;
            }
        };
        var counter: Probe = .{};
        for ([_]bool{ false, true }) |late_done| {
            const cb = try sync(conn);
            try conn.setListener(cb, &counter, Probe.done);
            try fixtureFlush(conn);
            const id = c.wl_proxy_get_id(owner.state.?.entries.items[@backingInt(cb.id)].proxy.?);
            try conn.retireCallback(cb);
            try testing.expectError(error.InvalidObject, conn.retireCallback(cb));
            try testing.expectEqual(@as(?u32, null), req.versionOf(protocol.handle(cb)));
            if (late_done) {
                const words = [_]u32{ id, 12 << 16, 42 };
                try testing.expectEqual(@as(usize, 12), linux.write(sockets[1], std.mem.asBytes(&words), 12));
            }
            const words = [_]u32{ 1, 12 << 16 | 1, id };
            try testing.expectEqual(@as(usize, 12), linux.write(sockets[1], std.mem.asBytes(&words), 12));
            try owner.advance(try readyFor(&owner, linux.POLL.IN));
            try testing.expectEqual(@as(usize, 0), counter.count);
            try testing.expect(conn.failure() == null);
        }
        const fresh = try sync(conn);
        try conn.setListener(fresh, &counter, Probe.done);
        try fixtureFlush(conn);
        const id = c.wl_proxy_get_id(owner.state.?.entries.items[@backingInt(fresh.id)].proxy.?);
        const words = [_]u32{ id, 12 << 16, 1, 1, 12 << 16 | 1, id };
        try testing.expectEqual(@as(usize, 24), linux.write(sockets[1], std.mem.asBytes(&words), 24));
        try owner.advance(try readyFor(&owner, linux.POLL.IN));
        try testing.expectEqual(@as(usize, 1), counter.count);
    }
    try testing.expectEqual(baseline, try fdCount());
}

fn keyboardFixture(conn: *Connection) !wl.Keyboard {
    const req = conn.requests();
    const reg = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).getRegistry(req);
    const seat = try reg.bind(req, 1, wl.Seat, 7);
    return seat.getKeyboard(req);
}

fn sendKeymap(owner: *Owner, peer: Fd, keyboard: wl.Keyboard, fd: Fd) !void {
    const entry = try owner.state.?.lookup(protocol.handle(keyboard), &wl.Keyboard.interface, true);
    const id = c.wl_proxy_get_id(entry.proxy.?);
    const words = [_]u32{ id, 16 << 16, 1, 4096 };
    try @import("socket-proof").sendFragment(peer, std.mem.asBytes(&words), &.{fd});
}

test "actual libwayland keyboard FD delivered exactly once and discarded when listener absent" {
    const proof = @import("socket-proof");
    const before = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const keyboard = try keyboardFixture(conn);
        const source = try proof.marker(93);
        defer fixture.close(source);
        const Handler = struct {
            n: usize = 0,
            fn key(self: *@This(), _: *Connection, _: wl.Keyboard, event: wl.Keyboard.Event) !void {
                const map = event.keymap;
                defer fixture.close(map.fd);
                try proof.expectMarker(map.fd, 93);
                try testing.expectEqual(@as(u32, 4096), map.size);
                try testing.expectEqual(wl.Keyboard.KeymapFormat.xkb_v1, map.format);
                self.n += 1;
            }
        };
        var handler: Handler = .{};
        try conn.setListener(keyboard, &handler, Handler.key);
        try fixtureFlush(conn);
        const live = try fdCount();
        try sendKeymap(&owner, sockets[1], keyboard, source);
        try owner.advance(try readyFor(&owner, linux.POLL.IN));
        try testing.expectEqual(@as(usize, 1), handler.n);
        try testing.expectEqual(live, try fdCount());
        try conn.clearListener(keyboard);
        try sendKeymap(&owner, sockets[1], keyboard, source);
        try owner.advance(try readyFor(&owner, linux.POLL.IN));
        try testing.expectEqual(@as(usize, 1), handler.n);
        try testing.expectEqual(live, try fdCount());
        try proof.expectMarker(source, 93);
    }
    try testing.expectEqual(before, try fdCount());
}

test "libwayland keymap per-event admission failure closes received FD before handler" {
    const proof = @import("socket-proof");
    const before = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{ .incoming_fds = 0 });
        const keyboard = try keyboardFixture(conn);
        const Handler = struct {
            fn key(_: void, _: *Connection, _: wl.Keyboard, e: wl.Keyboard.Event) !void {
                fixture.close(e.keymap.fd);
                return error.UnexpectedDelivery;
            }
        };
        try conn.setListener(keyboard, {}, Handler.key);
        try fixtureFlush(conn);
        const source = try proof.marker(93);
        defer fixture.close(source);
        const live = try fdCount();
        try sendKeymap(&owner, sockets[1], keyboard, source);
        try testing.expectError(error.ConnectionFailed, owner.advance(try readyFor(&owner, linux.POLL.IN)));
        try testing.expect((conn.failure() orelse return error.ExpectedFailure) == error.CapacityExceeded);
        try testing.expectEqual(live, try fdCount());
    }
    try testing.expectEqual(before, try fdCount());
}

test "libwayland queued keymap after failing listener is retired without double close" {
    const proof = @import("socket-proof");
    const before = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const keyboard = try keyboardFixture(conn);
        const Handler = struct {
            count: usize = 0,
            replacement: Fd = -1,
            source: Fd,
            fn key(self: *@This(), _: *Connection, _: wl.Keyboard, event: wl.Keyboard.Event) !void {
                self.count += 1;
                const received = event.keymap.fd;
                {
                    defer fixture.close(received);
                    try proof.expectMarker(received, 93);
                }
                // Force exact numeric reuse. Dispatcher must not close
                // a delivered FD a second time when the handler errors.
                try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.dup3(self.source, received, linux.SOCK.CLOEXEC)));
                self.replacement = received;
                return error.HandlerFailed;
            }
        };
        const source = try proof.marker(93);
        defer fixture.close(source);
        const replacement_source = try proof.marker(42);
        defer fixture.close(replacement_source);
        var handler: Handler = .{ .source = replacement_source };
        defer if (handler.replacement >= 0) {
            fixture.close(handler.replacement);
        };
        try conn.setListener(keyboard, &handler, Handler.key);
        try fixtureFlush(conn);
        const live = try fdCount();
        // Two complete keymap messages with actual SCM_RIGHTS.
        const entry = try owner.state.?.lookup(protocol.handle(keyboard), &wl.Keyboard.interface, true);
        const id = c.wl_proxy_get_id(entry.proxy.?);
        const words = [_]u32{ id, 16 << 16, 1, 4096, id, 16 << 16, 1, 4096 };
        try proof.sendFragment(sockets[1], std.mem.asBytes(&words), &.{ source, source });
        try testing.expectError(error.ConnectionFailed, owner.advance(try readyFor(&owner, linux.POLL.IN)));
        try testing.expect((conn.failure() orelse return error.ExpectedFailure) == error.HandlerFailed);
        try testing.expectEqual(@as(usize, 1), handler.count);
        try proof.expectMarker(handler.replacement, 42);
        // Both events reached one dispatch batch; only the exact
        // replacement from the invoked handler remains open.
        try testing.expectEqual(live + 1, try fdCount());
        try owner.close();
        // Owner teardown has retired C private pending descriptors too.
        try testing.expectEqual(live, try fdCount());
        try proof.expectMarker(handler.replacement, 42);
    }
    try testing.expectEqual(before, try fdCount());
}

test "libwayland destroyed keyboard discards pending keymap without invoking old listener" {
    const proof = @import("socket-proof");
    const before = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const keyboard = try keyboardFixture(conn);
        const Handler = struct {
            fn key(_: void, _: *Connection, _: wl.Keyboard, event: wl.Keyboard.Event) !void {
                fixture.close(event.keymap.fd);
                return error.UnexpectedDelivery;
            }
        };
        try conn.setListener(keyboard, {}, Handler.key);
        try fixtureFlush(conn);
        const source = try proof.marker(93);
        defer fixture.close(source);
        const live = try fdCount();
        try sendKeymap(&owner, sockets[1], keyboard, source);
        const read = try readyFor(&owner, linux.POLL.IN);
        try owner.finishRead(read);
        // C owns queued closure until dispatch. Destroying proxy must
        // discard it with its descriptor, without a Zig callback.
        try keyboard.release(conn.requests());
        try testing.expect((try conn.dispatchPending()) > 0);
        try testing.expectEqual(live, try fdCount());
        try testing.expect(conn.failure() == null);
    }
    try testing.expectEqual(before, try fdCount());
}

test "actual retired surface references in input focus events remain nonoperable" {
    const proof = @import("socket-proof");
    const baseline = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const req = conn.requests();
        const reg = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).getRegistry(req);
        const comp = try reg.bind(req, 1, wl.Compositor, 4);
        const seat = try reg.bind(req, 2, wl.Seat, 7);
        const keyboard = try seat.getKeyboard(req);
        const pointer = try seat.getPointer(req);
        const surface = try comp.createSurface(req);
        const manager = try reg.bind(req, 3, zwp.TextInputManagerV3, 1);
        const text_input = try manager.getTextInput(req, seat);
        const Counter = struct {
            count: usize = 0,
            fn key(self: *@This(), _: *Connection, _: wl.Keyboard, e: wl.Keyboard.Event) !void {
                const focus = switch (e) {
                    .enter => |a| a.surface,
                    .leave => |a| a.surface,
                    else => return error.UnexpectedEvent,
                };
                try testing.expectEqual(protocol.ObjectId.null, focus.id);
                try testing.expectEqual(@as(u64, 0), focus.stamp);
                self.count += 1;
            }
            fn point(self: *@This(), _: *Connection, _: wl.Pointer, e: wl.Pointer.Event) !void {
                const focus = switch (e) {
                    .enter => |a| a.surface,
                    .leave => |a| a.surface,
                    else => return error.UnexpectedEvent,
                };
                try testing.expectEqual(protocol.ObjectId.null, focus.id);
                try testing.expectEqual(@as(u64, 0), focus.stamp);
                self.count += 1;
            }
            fn text(self: *@This(), _: *Connection, _: zwp.TextInputV3, e: zwp.TextInputV3.Event) !void {
                const focus = switch (e) {
                    .enter => |a| a.surface,
                    .leave => |a| a.surface,
                    else => return error.UnexpectedEvent,
                };
                try testing.expectEqual(protocol.ObjectId.null, focus.id);
                try testing.expectEqual(@as(u64, 0), focus.stamp);
                self.count += 1;
            }
        };
        var counter: Counter = .{};
        try conn.setListener(keyboard, &counter, Counter.key);
        try conn.setListener(pointer, &counter, Counter.point);
        try conn.setListener(text_input, &counter, Counter.text);
        try fixtureFlush(conn);
        const state = owner.state.?;
        const key_id = c.wl_proxy_get_id((try state.lookup(protocol.handle(keyboard), null, true)).proxy.?);
        const ptr_id = c.wl_proxy_get_id((try state.lookup(protocol.handle(pointer), null, true)).proxy.?);
        const surface_id = c.wl_proxy_get_id((try state.lookup(protocol.handle(surface), null, true)).proxy.?);
        const text_id = c.wl_proxy_get_id((try state.lookup(protocol.handle(text_input), null, true)).proxy.?);
        const enters = [_]u32{ key_id, 20 << 16 | 1, 1, surface_id, 0, ptr_id, 24 << 16, 2, surface_id, 0, 0, text_id, 12 << 16, surface_id };
        try proof.sendFragment(sockets[1], std.mem.asBytes(&enters), &.{});
        // Enter closures are parsed while the proxy still exists.
        try owner.finishRead(try readyFor(&owner, linux.POLL.IN));
        try surface.destroy(req);
        try testing.expect((try conn.dispatchPending()) > 0);
        try testing.expectEqual(@as(usize, 3), counter.count);
        // Later leaves are parsed after application retirement but
        // before the C proxy's ordered fence.
        const leaves = [_]u32{ key_id, 16 << 16 | 2, 3, surface_id, ptr_id, 16 << 16 | 1, 4, surface_id, text_id, 12 << 16 | 1, surface_id };
        try proof.sendFragment(sockets[1], std.mem.asBytes(&leaves), &.{});
        try owner.advance(try readyFor(&owner, linux.POLL.IN));
        try testing.expectEqual(@as(usize, 6), counter.count);
        try testing.expect(conn.failure() == null);
        try testing.expectEqual(@as(?u32, null), req.versionOf(protocol.handle(surface)));
        try testing.expectEqual(@as(usize, 1), state.retirements.items.len);
        const fence_id = try rawId(&owner, state.retirements.items[0].fence);
        try fixtureFlush(conn);
        const retired = [_]u32{ 1, 12 << 16 | 1, surface_id, fence_id, 12 << 16, 5, 1, 12 << 16 | 1, fence_id };
        try proof.sendFragment(sockets[1], std.mem.asBytes(&retired), &.{});
        try owner.advance(try readyFor(&owner, linux.POLL.IN));
        try testing.expectEqual(@as(usize, 0), state.retirements.items.len);
        // An actual null wire argument is still a protocol error.
        const malformed = [_]u32{ text_id, 12 << 16 | 1, 0 };
        try proof.sendFragment(sockets[1], std.mem.asBytes(&malformed), &.{});
        try testing.expectError(error.LibwaylandError, owner.advance(try readyFor(&owner, linux.POLL.IN)));
        try testing.expectEqual(@as(usize, 6), counter.count);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "abandon, poll invalid and actual flush failure retire exactly one C preparation" {
    const before = try fdCount();
    for ([_]enum { abandon, invalid_poll, flush_failure }{ .abandon, .invalid_poll, .flush_failure }) |scenario| {
        const sockets = try pair();
        var peer = sockets[1];
        defer if (peer >= 0) fixture.close(peer);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("lease test domain retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("lease test owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const cb = try sync(conn);
        try testing.expectEqual(@as(?u32, 1), conn.requests().versionOf(protocol.handle(cb)));
        const lease = try owner.interest();
        try testing.expectError(error.Reentrant, conn.dispatchPending());
        const active = try owner.leaseStats();
        try testing.expectEqual(@as(u64, 1), active.prepared);
        try testing.expectEqual(@as(u64, 0), active.cancelled + active.completed);
        var wrong = lease;
        wrong.lease = 0;
        try testing.expectError(error.StaleInterest, owner.cancel(wrong));
        switch (scenario) {
            .abandon => conn.abandon(error.TestCompoundFailure),
            .invalid_poll => {
                // Explicit invalid readiness fault, not a real kernel NVAL
                // from closing a still-owned C descriptor behind its back.
                var invalid = lease;
                invalid.poll.revents = linux.POLL.NVAL;
                try testing.expectError(error.ConnectionClosed, owner.advance(invalid));
            },
            .flush_failure => {
                fixture.close(peer);
                peer = -1;
                try testing.expectError(error.LibwaylandError, conn.flushSome());
            },
        }
        const expected = switch (scenario) {
            .abandon => error.TestCompoundFailure,
            .invalid_poll => error.ConnectionClosed,
            .flush_failure => error.LibwaylandError,
        };
        try testing.expect((conn.failure() orelse return error.ExpectedFailure) == expected);
        conn.abandon(error.LaterFailure);
        try testing.expect((conn.failure() orelse return error.ExpectedFailure) == expected);
        try testing.expectError(error.StaleInterest, owner.cancel(lease));
        try testing.expectError(error.StaleInterest, owner.advance(lease));
        try testing.expectError(error.ConnectionFailed, conn.dispatchPending());
        try testing.expectError(error.ConnectionFailed, owner.interest());
        const retired = try owner.leaseStats();
        try testing.expectEqual(@as(u64, 1), retired.prepared);
        try testing.expectEqual(@as(u64, 1), retired.cancelled);
        try testing.expectEqual(@as(u64, 0), retired.completed);
        try owner.close();
        try testing.expectEqual(@as(usize, 0), domain.count);
    }
    try testing.expectEqual(before, try fdCount());
}

test "foreign turns exclude prepared reads dispatch requests and exact owner retirement" {
    const sockets = try pair();
    defer fixture.close(sockets[1]);
    var domain = Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("foreign fixture retirement: {t}", .{err});
    var owner: Owner = .{};
    defer owner.close() catch |err| std.debug.panic("foreign fixture retirement: {t}", .{err});
    var fd = sockets[0];
    const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
    const read = try owner.interest();
    try testing.expectError(error.Reentrant, conn.beginForeign());
    try owner.cancel(read);
    // A real admitted request must be flushed before the foreign API turn.
    const callback = try sync(conn);
    try testing.expect(owner.state.?.pending_bytes != 0);
    const first = try conn.beginForeign();
    try testing.expectEqual(@as(usize, 0), owner.state.?.pending_bytes);
    try testing.expect(conn.foreignActive());
    try testing.expectError(error.Reentrant, conn.beginForeign());
    try testing.expectError(error.Reentrant, owner.interest());
    try testing.expectError(error.Reentrant, owner.close());
    try testing.expectError(error.Reentrant, conn.dispatchPending());
    try testing.expectError(error.Reentrant, conn.flushSome());
    try testing.expectError(error.SessionFailed, sync(conn));
    try testing.expectError(error.InvalidObject, conn.retireCallback(callback));
    const progress_first = try conn.endForeign(first);
    try testing.expect(progress_first == .idle or progress_first == .transferred);
    try testing.expect(!conn.foreignActive());
    try testing.expect(!owner.state.?.foreign_pending);
    try testing.expectError(error.StaleForeignTurn, conn.endForeign(first));
    const second = try conn.beginForeign();
    try testing.expectError(error.StaleForeignTurn, conn.endForeign(first));
    try testing.expect(conn.foreignActive());
    const progress_second = try conn.endForeign(second);
    try testing.expect(progress_second == .idle or progress_second == .transferred);
    try conn.retireCallback(callback);
    const stats = try owner.leaseStats();
    try testing.expectEqual(stats.prepared, stats.completed + stats.cancelled);
}

test "foreign queued bytes retain writable interest despite zero adapter accounting" {
    const sockets = try pair();
    defer fixture.close(sockets[1]);
    var domain = Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("foreign fixture retirement: {t}", .{err});
    var owner: Owner = .{};
    defer owner.close() catch |err| std.debug.panic("foreign fixture retirement: {t}", .{err});
    var fd = sockets[0];
    const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
    const snd: c_int = 2048;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setsockopt(sockets[0], linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&snd).ptr, @sizeOf(c_int))));
    const req = conn.requests();
    const display: wl.Display = .{ .id = .display, .stamp = req.display().stamp };
    const registry = try display.getRegistry(req);
    const compositor = try registry.bind(req, 1, wl.Compositor, 4);
    const region = try compositor.createRegion(req);
    const entry = try owner.state.?.lookup(protocol.handle(region), &wl.Region.interface, true);
    // zig-audit: acknowledge ptr_cast
    // reason: Exact wl_region proxy; simulate foreign bytes outside the adapter counter.
    const raw: *c.wl_region = @ptrCast(entry.proxy.?);
    const initial_bytes = owner.state.?.pending_bytes;
    const foreign = try conn.beginForeign();
    const request_count = 1800;
    for (0..request_count) |i| c.wl_region_add(raw, @intCast(i), 0, 64, 32);
    try testing.expectEqual(Connection.Progress.blocked, try conn.endForeign(foreign));
    try testing.expectEqual(@as(usize, 0), owner.state.?.pending_bytes);
    try testing.expect(owner.state.?.foreign_pending);
    const interest = try owner.interest();
    try testing.expect(interest.poll.events & linux.POLL.OUT != 0);
    try owner.cancel(interest);
    try testing.expectError(error.ForeignFlushPending, conn.beginForeign());
    var total: usize = 0;
    const expected = initial_bytes + request_count * 24;
    var bytes: [257]u8 = undefined;
    for (0..8192) |_| {
        const n = linux.recvfrom(sockets[1], &bytes, bytes.len, linux.MSG.DONTWAIT, null, null);
        switch (linux.errno(n)) {
            .SUCCESS => total += n,
            .AGAIN => {},
            else => return error.ReadFailed,
        }
        switch (try conn.flushSome()) {
            .idle, .transferred => try testing.expect(!owner.state.?.foreign_pending),
            .blocked, .interrupted => try testing.expect(owner.state.?.foreign_pending),
        }
        if (total == expected and !owner.state.?.foreign_pending) break;
    }
    try testing.expectEqual(expected, total);
    try testing.expect(!owner.state.?.foreign_pending);
    const next = try conn.beginForeign();
    const progress = try conn.endForeign(next);
    try testing.expect(progress == .idle or progress == .transferred);
    try region.destroy(req);
}

test "actual proxy pin survives poisoned connection and admits exclusive retirement" {
    const baseline = try fdCount();
    {
        const sockets = try pair();
        var peer_open = true;
        defer if (peer_open) fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("pin fixture retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("pin fixture retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const req = conn.requests();
        const display: wl.Display = .{ .id = .display, .stamp = req.display().stamp };
        const registry = try display.getRegistry(req);
        const compositor = try registry.bind(req, 1, wl.Compositor, 4);
        const surface = try compositor.createSurface(req);
        const cb = try surface.frame(req);
        const first = try conn.pinWsi(surface);
        try testing.expectError(error.RoleUnavailable, conn.pinWsi(surface));
        try testing.expectError(error.InvalidObject, surface.destroy(req));
        try testing.expectError(error.ForeignSurfacesLive, owner.close());
        try conn.unpinWsi(surface, first);
        const pin = try conn.pinWsi(surface);
        try testing.expectError(error.StaleWsiLease, conn.unpinWsi(surface, first));
        const read = try owner.interest();
        try testing.expectError(error.Reentrant, conn.beginForeignRetirement(surface, pin));
        try testing.expectError(error.Reentrant, conn.unpinWsi(surface, pin));
        try owner.cancel(read);
        const turn = try conn.beginForeign();
        // A real foreign request is queued outside the adapter counter.
        c.wl_surface_damage(pin.handles.surface, 0, 0, 1, 1);
        fixture.close(sockets[1]);
        peer_open = false;
        try testing.expectError(error.LibwaylandError, conn.endForeign(turn));
        try testing.expect(!conn.foreignActive());
        try testing.expectError(error.ConnectionFailed, conn.beginForeign());
        try testing.expectError(error.ForeignSurfacesLive, owner.close());
        try testing.expectError(error.ConnectionFailed, owner.interest());
        try conn.checkWsi(surface, pin);
        const retirement = try conn.beginForeignRetirement(surface, pin);
        try testing.expectError(error.Reentrant, conn.unpinWsi(surface, pin));
        try testing.expectError(error.Reentrant, owner.close());
        try testing.expectError(error.SessionFailed, sync(conn));
        try testing.expectError(error.ConnectionFailed, conn.endForeign(retirement));
        try testing.expect(!conn.foreignActive());
        try testing.expectError(error.StaleForeignTurn, conn.endForeign(retirement));
        try conn.retireCallback(cb);
        try testing.expectError(error.InvalidObject, conn.retireCallback(cb));
        try conn.unpinWsi(surface, pin);
        try testing.expect(!conn.wsiPinned(surface));
        try owner.close();
        try testing.expectEqual(@as(usize, 0), domain.count);
    }
    try testing.expectEqual(baseline, try fdCount());
}

fn clipboardFixture(conn: *Connection) !struct { device: wl.DataDevice, manager: wl.DataDeviceManager } {
    const req = conn.requests();
    const reg = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).getRegistry(req);
    const seat = try reg.bind(req, 1, wl.Seat, 7);
    const manager = try reg.bind(req, 2, wl.DataDeviceManager, 3);
    return .{ .device = try manager.getDataDevice(req, seat), .manager = manager };
}

fn rawId(owner: *Owner, h: Handle) !u32 {
    const entry = try owner.state.?.lookup(h, null, false);
    return c.wl_proxy_get_id(entry.proxy orelse return error.InvalidObject);
}

fn emitOffer(owner: *Owner, peer: Fd, device: wl.DataDevice, child: u32) !void {
    const words = [_]u32{ try rawId(owner, protocol.handle(device)), 12 << 16, child };
    try fixture.sendFragment(peer, std.mem.asBytes(&words), &.{});
}

test "server-created C offers are bounded exact occurrences, with actual independent wire destruction" {
    const baseline = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{ .client_slots = 6, .server_slots = 1 });
        const clip = try clipboardFixture(conn);
        const Handler = struct {
            offer: ?wl.DataOffer = null,
            selected: bool = false,
            mime_count: usize = 0,
            fn onOffer(self: *@This(), _: *Connection, _: wl.DataOffer, event: wl.DataOffer.Event) !void {
                try testing.expectEqualStrings("text/plain", event.offer.mime_type);
                self.mime_count += 1;
            }
            fn device(self: *@This(), connection: *Connection, _: wl.DataDevice, event: wl.DataDevice.Event) !void {
                switch (event) {
                    .data_offer => |e| {
                        self.offer = e.id;
                        try testing.expectEqual(@as(?u32, 3), connection.requests().versionOf(protocol.handle(e.id)));
                        try connection.setListener(e.id, self, onOffer);
                    },
                    .selection => |e| {
                        try testing.expectEqual(self.offer, e.id);
                        self.selected = true;
                    },
                    else => return error.UnexpectedEvent,
                }
            }
        };
        var handler: Handler = .{};
        try conn.setListener(clip.device, &handler, Handler.device);
        try fixtureFlush(conn);
        var bytes: [4096]u8 = undefined;
        var fds: usize = 0;
        const startup = try fixture.drainPeer(sockets[1], &bytes, &fds);
        try testing.expect(startup > 0 and fds == 0);
        const server = protocol.ObjectId.server_start;
        const device_id = try rawId(&owner, protocol.handle(clip.device));
        // All three events are already queued by C before the new-id
        // callback installs the typed listener on the independent child.
        var events: [64]u8 = undefined;
        const a = [_]protocol.Arg{.{ .new_id = @fromBackingInt(server) }};
        const b = [_]protocol.Arg{.{ .string = "text/plain" }};
        const d = [_]protocol.Arg{.{ .object = @fromBackingInt(server) }};
        const n1 = try protocol.wire.encodedSize(wl.DataDevice.interface.events[0].args, &a);
        protocol.wire.encode(events[0..n1], @fromBackingInt(device_id), 0, &a);
        const n2 = try protocol.wire.encodedSize(wl.DataOffer.interface.events[0].args, &b);
        protocol.wire.encode(events[n1..][0..n2], @fromBackingInt(server), 0, &b);
        const n3 = try protocol.wire.encodedSize(wl.DataDevice.interface.events[5].args, &d);
        protocol.wire.encode(events[n1 + n2 ..][0..n3], @fromBackingInt(device_id), 5, &d);
        try fixture.sendFragment(sockets[1], events[0 .. n1 + n2 + n3], &.{});
        try owner.advance(try readyFor(&owner, linux.POLL.IN));
        try testing.expect(handler.selected and handler.mime_count == 1);
        const old = handler.offer.?;
        try testing.expectEqual(@as(usize, 1), owner.state.?.servers);
        try testing.expectEqual(server, try rawId(&owner, protocol.handle(old)));
        try old.destroy(conn.requests());
        try testing.expectEqual(@as(usize, 0), owner.state.?.servers);
        try testing.expectEqual(@as(?u32, null), conn.requests().versionOf(protocol.handle(old)));
        try fixtureFlush(conn);
        const destroyed = try fixture.drainPeer(sockets[1], &bytes, &fds);
        try testing.expectEqual(@as(usize, 8), destroyed);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&[_]u32{ server, 8 << 16 | 2 }), bytes[0..destroyed]);
        // Server wire ID and adapter local slot can both be reused,
        // but the occurrence identity cannot.
        try emitOffer(&owner, sockets[1], clip.device, server);
        try owner.advance(try readyFor(&owner, linux.POLL.IN));
        const fresh = handler.offer.?;
        try testing.expectEqual(old.id, fresh.id);
        try testing.expect(old.stamp != fresh.stamp);
        try testing.expectError(error.InvalidObject, old.destroy(conn.requests()));
        try fresh.destroy(conn.requests());
        try conn.clearListener(clip.device);
        // No consumer: track the exact independent child, then fail
        // closed. Terminal cleanup owns the proxy.
        try emitOffer(&owner, sockets[1], clip.device, server);
        try testing.expectError(error.ConnectionFailed, owner.advance(try readyFor(&owner, linux.POLL.IN)));
        try testing.expectEqual(error.UnownedServerOffer, conn.failure().?);
        try testing.expectEqual(@as(usize, 1), owner.state.?.servers);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "C server offer admission refuses bounds and retires unadmitted proxy" {
    const baseline = try fdCount();
    for ([_]usize{ 0, 1 }) |limit| {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{ .server_slots = limit });
        const clip = try clipboardFixture(conn);
        try fixtureFlush(conn);
        if (limit != 0) {
            // Introduce the first server ID legally before extending
            // the C library's dense server map beyond our admitted range.
            const Dispose = struct {
                fn event(_: void, connection: *Connection, _: wl.DataDevice, e: wl.DataDevice.Event) !void {
                    try e.data_offer.id.destroy(connection.requests());
                }
            };
            try conn.setListener(clip.device, {}, Dispose.event);
            try emitOffer(&owner, sockets[1], clip.device, protocol.ObjectId.server_start);
            try owner.advance(try readyFor(&owner, linux.POLL.IN));
            try testing.expectEqual(@as(usize, 0), owner.state.?.servers);
            try fixtureFlush(conn);
        }
        try emitOffer(&owner, sockets[1], clip.device, protocol.ObjectId.server_start + @as(u32, @intCast(limit)));
        try testing.expectError(error.ConnectionFailed, owner.advance(try readyFor(&owner, linux.POLL.IN)));
        try testing.expectEqual(error.InvalidNewId, conn.failure().?);
        try testing.expectEqual(@as(usize, 0), owner.state.?.servers);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "C late child retirement uses ordered sync and never calls retired application" {
    const baseline = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const clip = try clipboardFixture(conn);
        const Handler = struct {
            fn event(_: void, _: *Connection, _: wl.DataDevice, _: wl.DataDevice.Event) !void {
                return error.RetiredCallback;
            }
        };
        try conn.setListener(clip.device, {}, Handler.event);
        try fixtureFlush(conn);
        var bytes: [4096]u8 = undefined;
        var fds: usize = 0;
        try testing.expect((try fixture.drainPeer(sockets[1], &bytes, &fds)) > 0);
        const device_id = try rawId(&owner, protocol.handle(clip.device));
        // Queue an in-flight child before retirement, then prepare
        // another late event after release but before ordered fence.
        try emitOffer(&owner, sockets[1], clip.device, protocol.ObjectId.server_start);
        try owner.finishRead(try readyFor(&owner, linux.POLL.IN));
        try conn.retireWithLateChild(clip.device, 2, 0, 2);
        try testing.expectEqual(@as(?u32, null), conn.requests().versionOf(protocol.handle(clip.device)));
        try testing.expectError(error.InvalidObject, clip.device.release(conn.requests()));
        try testing.expectEqual(@as(usize, 1), owner.state.?.retirements.items.len);
        const fence = owner.state.?.retirements.items[0].fence;
        const fence_id = try rawId(&owner, fence);
        try fixtureFlush(conn);
        const release = try fixture.drainPeer(sockets[1], &bytes, &fds);
        try testing.expectEqual(@as(usize, 20), release);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&[_]u32{ device_id, 8 << 16 | 2, 1, 12 << 16, fence_id }), bytes[0..release]);
        try testing.expect((try conn.dispatchPending()) > 0);
        try testing.expectEqual(@as(usize, 1), owner.state.?.servers);
        try testing.expectEqual(@as(usize, 0), owner.state.?.pending_bytes);
        try emitOffer(&owner, sockets[1], clip.device, protocol.ObjectId.server_start + 1);
        const select = [_]u32{ device_id, 12 << 16 | 5, protocol.ObjectId.server_start + 1 };
        try fixture.sendFragment(sockets[1], std.mem.asBytes(&select), &.{});
        // libwayland processes display-internal delete_id ahead of
        // ordinary queued callbacks; the retained C parent is still
        // valid until the ordinary sync done reaches our dispatcher.
        const done = [_]u32{ 1, 12 << 16 | 1, device_id, fence_id, 12 << 16, 77, 1, 12 << 16 | 1, fence_id };
        try fixture.sendFragment(sockets[1], std.mem.asBytes(&done), &.{});
        try owner.advance(try readyFor(&owner, linux.POLL.IN));
        try testing.expect(conn.failure() == null);
        try testing.expectEqual(@as(usize, 0), owner.state.?.retirements.items.len);
        try testing.expectEqual(@as(usize, 0), owner.state.?.servers);
        try testing.expectError(error.InvalidObject, rawId(&owner, protocol.handle(clip.device)));
        try fixtureFlush(conn);
        const child_destroys = try fixture.drainPeer(sockets[1], &bytes, &fds);
        try testing.expectEqual(@as(usize, 16), child_destroys);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&[_]u32{ protocol.ObjectId.server_start, 8 << 16 | 2, protocol.ObjectId.server_start + 1, 8 << 16 | 2 }), bytes[0..child_destroys]);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "C data-source send transfers exact FD once and closes refused or queued remainder" {
    const baseline = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{});
        const clip = try clipboardFixture(conn);
        const source = try clip.manager.createDataSource(conn.requests());
        const marker = try fixture.marker(93);
        defer fixture.close(marker);
        const replacement = try fixture.marker(42);
        defer fixture.close(replacement);
        const Handler = struct {
            count: usize = 0,
            replacement: Fd,
            reused: Fd = -1,
            fn event(self: *@This(), _: *Connection, _: wl.DataSource, e: wl.DataSource.Event) !void {
                try testing.expectEqualStrings("text/plain", e.send.mime_type);
                const received = e.send.fd;
                {
                    defer fixture.close(received);
                    try fixture.expectMarker(received, 93);
                }
                try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.dup3(self.replacement, received, linux.SOCK.CLOEXEC)));
                self.reused = received;
                self.count += 1;
                return error.HandlerFailed;
            }
        };
        var handler: Handler = .{ .replacement = replacement };
        defer if (handler.reused >= 0) fixture.close(handler.reused);
        try conn.setListener(source, &handler, Handler.event);
        try fixtureFlush(conn);
        const before = try fdCount();
        var bytes: [64]u8 = undefined;
        const args = [_]protocol.Arg{ .{ .string = "text/plain" }, .{ .fd = marker } };
        const size = try protocol.wire.encodedSize(wl.DataSource.interface.events[1].args, &args);
        protocol.wire.encode(bytes[0..size], @fromBackingInt(try rawId(&owner, protocol.handle(source))), 1, &args);
        @memcpy(bytes[size..][0..size], bytes[0..size]);
        try fixture.sendFragment(sockets[1], bytes[0 .. size * 2], &.{ marker, marker });
        try testing.expectError(error.ConnectionFailed, owner.advance(try readyFor(&owner, linux.POLL.IN)));
        try testing.expectEqual(error.HandlerFailed, conn.failure().?);
        try testing.expectEqual(@as(usize, 1), handler.count);
        try fixture.expectMarker(handler.reused, 42);
        try testing.expectEqual(before + 1, try fdCount());
        try owner.close();
        try fixture.expectMarker(handler.reused, 42);
    }
    try testing.expectEqual(baseline, try fdCount());
}

test "C rejected server children survive the remaining closure batch without application authority" {
    const before = try fdCount();
    {
        const sockets = try pair();
        defer fixture.close(sockets[1]);
        var domain = Domain.init(1);
        defer domain.deinit() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var owner: Owner = .{};
        defer owner.close() catch |err| std.debug.panic("C fixture owner retirement: {t}", .{err});
        var fd = sockets[0];
        const conn = try owner.adopt(&domain, testing.allocator, &fd, .{ .server_slots = 0 });
        const clip = try clipboardFixture(conn);
        try fixtureFlush(conn);
        const device = try rawId(&owner, protocol.handle(clip.device));
        const id = protocol.ObjectId.server_start;
        // C creates both independent proxies while decoding. Our first
        // refusal poisons the adapter, but neither child can be destroyed
        // before the remaining queued reference closures retire.
        const words = [_]u32{
            device, 12 << 16,     id,
            device, 12 << 16 | 5, id,
            device, 12 << 16,     id + 1,
            device, 12 << 16 | 5, id + 1,
        };
        try fixture.sendFragment(sockets[1], std.mem.asBytes(&words), &.{});
        try testing.expectError(error.ConnectionFailed, owner.advance(try readyFor(&owner, linux.POLL.IN)));
        try testing.expectEqual(error.InvalidNewId, conn.failure().?);
        try testing.expect(owner.state.?.rejected == null);
        try testing.expectEqual(@as(usize, 0), owner.state.?.servers);
    }
    try testing.expectEqual(before, try fdCount());
}
