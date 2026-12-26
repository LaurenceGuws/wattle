//! Wayland CPU role owner. No product policy, renderer,
//! background thread, blocking dispatch or implicit repaint scheduling.
const std = @import("std");
const linux = std.os.linux;
const resources = @import("resources");
const protocol = @import("wire");
const protocols = @import("protocols");
const wl = protocols.wl;
const xdg = protocols.xdg;
const zxdg = protocols.zxdg;
const zwlr = protocols.zwlr;
const wp = protocols.wp;
const geometry = @import("geometry.zig");
const direct = @import("dmabuf.zig");
const capture = @import("output_capture.zig");
/// CPU surface model with no input owner or XKB dependency.
pub fn Model(comptime client: type) type {
    return model(client, void);
}

/// CPU surface model with a selected-seat input owner.
pub fn InputModel(comptime client: type, comptime xkb: type) type {
    return model(client, @import("input.zig").SeatInput(client, xkb));
}

fn model(comptime client: type, comptime Input: type) type {
    const LayerSurface = @import("layer_surface.zig").LayerSurface(client);
    const StaticBuffer = @import("static_buffer.zig").StaticBuffer(client);
    const has_dmabuf = @hasDecl(protocols.zwp, "LinuxDmabufV1") and !@hasDecl(client.Connection, "WsiHandles");
    const Dma = if (has_dmabuf) direct.Model(client) else struct {
        const Role = void;
    };
    const Capture = capture.OutputCapture(client);
    const has_capture = !@hasDecl(client.Connection, "WsiHandles");
    return struct {
        /// Explicit export device and import bounds, independent of Vulkan.
        pub const DmaBufConfig = direct.Config;
        /// Exact selected physical-device node identity.
        pub const DmaBufDevice = direct.PhysicalDevice;
        /// Exact foreign GPU storage occurrence.
        pub const DmaBufSource = direct.Source;
        /// Exact producer write identity.
        pub const DmaBufWrite = direct.Write;
        /// Owned compositor release sync-file receipt.
        pub const DmaBufRelease = direct.Release;
        /// Exact surface import occurrence.
        pub const DmaBufId = direct.Id;
        /// Borrowed notification of one exact compositor release.
        pub const DmaBufInterest = direct.Interest;
        /// Borrowed external image descriptor.
        pub const DmaBufPlane = direct.Plane;
        /// Atomic feedback generation receipt.
        pub const DmaBufOffer = direct.Offer;
        /// Asynchronous import creation status.
        pub const DmaBufStatus = direct.Status;
        /// Checked shared logical/physical extent representation.
        pub const Extent = geometry.Extent;
        /// Concrete input owner type, or void for CPU-only selection.
        pub const InputOwner = Input;
        /// Exact optional data-device borrow, never a second connection.
        /// Retain it until the attached protocol owner has retired.
        pub const SelectionChannel = @import("input.zig").SelectionChannel;

        /// A typed channel lease cannot be substituted for its sibling.
        pub fn SelectionLease(comptime channel: SelectionChannel) type {
            return struct {
                connection: u64,
                serial: u64,
                manager: @import("input.zig").SelectionManager(channel),
                seat: wl.Seat,
            };
        }

        /// Current keyboard focus occurrence, not a serial granting publication.
        pub const DataFocus = struct { surface: wl.Surface, sequence: u64 };
        /// Exact delivered physical key/button occurrence for selection publication.
        pub const DataTrigger = @import("input.zig").DataTrigger;
        /// Exact delivered physical first left-button press.
        pub const DragTrigger = @import("input.zig").DragTrigger;
        /// Exact delivered pointer press for one interactive chrome action.
        pub const ToplevelTrigger = @import("input.zig").ToplevelTrigger;
        /// XDG interactive resize edge; none is not an admitted action.
        pub const ResizeEdge = xdg.Toplevel.ResizeEdge;
        /// Largest title payload that fits the common transport message.
        pub const max_title_bytes = protocol.wire.max_message_size - 13;

        /// Independently consumable, exact delivered physical press.
        pub const ActivationTrigger = @import("input.zig").ActivationTrigger;
        /// Attention deliberately has no input serial or requesting surface.
        pub const ActivationIntent = enum { attention, activate };
        /// Terminal queued-to-compositor is not a focus/urgency acknowledgement.
        pub const ActivationPhase = enum { pending, submitted, suppressed, refused_token, expired, cancelled, stale_origin, connection_failed };
        /// Exact request occurrence on the selected Display.
        pub const ActivationId = struct { display: u64, sequence: u64 };
        /// Latest bounded request receipt, independent of observed focus.
        pub const ActivationView = struct {
            id: ActivationId,
            target: wl.Surface,
            intent: ActivationIntent,
            phase: ActivationPhase,
        };

        const ActivationOrigin = struct {
            surface: wl.Surface,
            seat: wl.Seat,
            serial: u32,
            focus: u64,
        };
        const ActivationState = struct {
            manager: ?xdg.ActivationV1 = null,
            global: ?u32 = null,
            removed: bool = false,
            sequence: u64 = 0,
            view: ?ActivationView = null,
            token: ?xdg.ActivationTokenV1 = null,
            origin: ?ActivationOrigin = null,
            deadline: u64 = 0,
        };

        const Layout = geometry.Layout;
        const scale_unit = geometry.scale_unit;

        /// Maximum independently addressable outputs on a connection.
        pub const output_capacity = 32;
        const max_surfaces = @import("input.zig").target_capacity;
        const max_buffers = 4;

        /// Representation limits; caller chooses the actual admitted scope.
        pub const Limits = struct {
            surfaces: usize,
            buffers_per_surface: usize,
            max_side: u32,
            max_buffer_bytes: usize,
            mapped_bytes: usize,
            dmabuf: ?DmaBufConfig = null,
            // Independent optional selection protocols. Platform owns
            // actual offers, sources and transfers above this seam.
            clipboard: bool = false,
            primary_selection: bool = false,
            // Optional XDG activation protocol; no implicit requests.
            activation: bool = false,
            // Opt in to the monitor capture managers; no capture starts here.
            output_capture: bool = false,
            // Additional XKB layout identities and ordered mask updates.
            extended_keyboard: bool = false,
            // Explicit bounds forwarded to the owning transport.
            transport: protocol.Session.Limits = .{},
            seat_name: if (Input == void) void else ?[]const u8 = if (Input == void) {} else null,
            compose_locale: if (Input == void) void else ?[]const u8 = if (Input == void) {} else null,
            cursor_mode: if (Input == void) void else @import("cursor.zig").Mode = if (Input == void) {} else .disabled,
            ime: if (Input == void) void else bool = if (Input == void) {} else false,

            fn validate(l: Limits) !void {
                if ((l.dmabuf != null and !has_dmabuf) or (l.output_capture and !has_capture)) return error.BackendUnavailable;
                if ((l.clipboard or l.primary_selection or l.activation or l.extended_keyboard) and Input == void) return error.BackendUnavailable;
                if (l.surfaces == 0 or l.surfaces > max_surfaces or
                    l.buffers_per_surface == 0 or l.buffers_per_surface > max_buffers or
                    l.max_side == 0 or l.max_side > 16384 or
                    l.max_buffer_bytes == 0 or l.max_buffer_bytes > std.math.maxInt(i32) or
                    l.mapped_bytes < l.max_buffer_bytes)
                    return error.InvalidLimits;
            }
        };

        /// One live output occurrence, never a reusable registry name.
        pub const OutputId = enum(u64) { _ };

        /// Authoritative desktop coordinates and dimensions in logical units.
        pub const LogicalOutput = struct { x: i32, y: i32, width: u32, height: u32 };

        /// Committed output identity, logical geometry, pixels and scale. Name borrows the
        /// display only until its next dispatch or retirement.
        pub const OutputInfo = struct {
            id: OutputId,
            pixels: ?Extent,
            logical: ?LogicalOutput = null,
            scale: u32,
            name: []const u8,
        };

        const Output = struct {
            global: u32,
            object: wl.Output,
            scale: u32 = scale_unit,
            pending_scale: u32 = scale_unit,
            ready: bool = false,
            mode: ?Extent = null,
            transform: ?wl.Output.Transform = null,
            pixels: ?Extent = null,
            logical_object: ?zxdg.OutputV1 = null,
            logical_position: ?struct { x: i32, y: i32 } = null,
            logical_extent: ?Extent = null,
            logical: ?LogicalOutput = null,
            name: [96]u8 = undefined,
            name_len: usize = 0,
        };

        /// Desired popup placement in the parent's logical coordinate space.
        pub const PopupPlacement = struct {
            x: i32,
            y: i32,
            width: u32,
            height: u32,
            anchor: xdg.Positioner.Anchor = .bottom,
            gravity: xdg.Positioner.Gravity = .bottom,
            /// Signed logical offset after resolving the anchor and gravity.
            offset: struct { x: i32 = 0, y: i32 = 0 } = .{},
            constraints: xdg.Positioner.ConstraintAdjustment = .{ .slide_x = true, .flip_y = true, .slide_y = true },

            fn validate(p: PopupPlacement, parent: Extent) !void {
                if (p.x < 0 or p.y < 0 or p.width == 0 or p.height == 0 or
                    @as(u64, @intCast(p.x)) + p.width > parent.width or
                    @as(u64, @intCast(p.y)) + p.height > parent.height)
                    return error.InvalidPopupAnchor;
            }
        };

        /// Explicit upstream role and placement policy for a new surface.
        pub const Role = union(enum) {
            toplevel: struct { title: [:0]const u8, app_id: [:0]const u8 },
            layer: struct {
                /// Explicit CPU viewport backing, independent of compositor density hints.
                raster_extent: ?Extent = null,
                output: ?wl.Output = null,
                namespace: [:0]const u8,
                level: zwlr.LayerShellV1.Layer,
                anchor: zwlr.LayerSurfaceV1.Anchor,
                exclusive_zone: i32,
                keyboard: zwlr.LayerSurfaceV1.KeyboardInteractivity,
                margin: [4]i32,
                // Opposing anchors let the compositor configure this axis.
                fill_width: bool = false,
                fill_height: bool = false,
                // CPU layers can submit premultiplied ARGB instead of opaque XRGB.
                alpha: bool = false,
                // Opt in to caller-controlled changes after configuration.
                keyboard_mutable: bool = false,
            },
            /// One non-grabbing child of a mapped layer on this display.
            /// Pointer events target the child unless passthrough is requested.
            /// With .parent, the mutable parent
            /// may keep its own explicit keyboard lease while the child is live.
            layer_popup: struct {
                parent: *Surface,
                placement: PopupPlacement,
                keyboard: enum { pointer_only, parent } = .pointer_only,
                pointer_passthrough: bool = false,
                alpha: bool = false,
            },
            /// One non-grabbing child of a mapped popup. No new keyboard lease.
            nested_popup: struct {
                parent: *Surface,
                placement: PopupPlacement,
                alpha: bool = false,
            },
        };

        /// Stable connection, discovery state, optional input and bounded surface owner.
        pub const Display = struct {
            allocator: std.mem.Allocator,
            owner: client.Owner = .{},
            conn: *client.Connection = undefined,
            limits: Limits,
            phase: enum { registry, properties, ready } = .registry,
            sync: ?wl.Callback = null,
            syncs: u64 = 0,
            compositor: ?wl.Compositor = null,
            shm: ?wl.Shm = null,
            wm: ?xdg.WmBase = null,
            layers: ?zwlr.LayerShellV1 = null,
            viewporter: ?wp.Viewporter = null,
            fractional_manager: ?wp.FractionalScaleManagerV1 = null,
            manager_names: [6]?u32 = @splat(null),
            logical_manager: ?zxdg.OutputManagerV1 = null,
            logical_manager_name: ?u32 = null,
            activation: ?*ActivationState = null,
            capture_owner: ?*Capture = null,
            outputs: [output_capacity]?Output = @splat(null),
            surfaces: [max_surfaces]?*Surface = @splat(null),
            xrgb: bool = false,
            argb: bool = false,
            mapped_bytes: usize = 0,
            peak_mapped_bytes: usize = 0,
            input: Input = if (Input == void) {} else .{},
            dma: if (has_dmabuf) ?*Dma.Display else void = if (has_dmabuf) null else {},
            driving: bool = false,
            painting: bool = false,

            /// Create a display from caller environment authority; discovery remains asynchronous.
            pub fn open(gpa: std.mem.Allocator, domain: *client.Domain, env: *std.process.Environ.Map, limits: Limits) !*Display {
                try limits.validate();
                const d = try gpa.create(Display);
                errdefer gpa.destroy(d);
                d.* = .{ .allocator = gpa, .limits = limits };
                if (has_dmabuf) if (limits.dmabuf) |config| {
                    d.dma = try Dma.Display.open(gpa, config);
                    d.limits.dmabuf = null;
                };
                errdefer if (has_dmabuf) if (d.dma) |dma| dma.close(gpa);
                if (comptime Input != void) {
                    try d.input.init(gpa, limits.seat_name orelse return error.SeatRequired, limits.compose_locale);
                    // Name copied into the input owner; retain no caller slice.
                    d.limits.seat_name = null;
                    d.limits.compose_locale = null;
                    d.input.cursor.mode = limits.cursor_mode;
                    d.input.ime_requested = limits.ime;
                    d.input.extended_keyboard = limits.extended_keyboard;
                    d.input.selections.clipboard.requested = limits.clipboard;
                    d.input.selections.primary.requested = limits.primary_selection;
                }
                errdefer if (comptime Input != void) d.input.deinit();
                d.conn = try d.owner.connect(domain, gpa, env, limits.transport);
                errdefer d.owner.close() catch |err| std.debug.panic("display constructor rollback: {t}", .{err});
                errdefer if (d.activation) |state| gpa.destroy(state);
                try d.start();
                return d;
            }

            /// Same mechanism for a transferred connected socket.
            pub fn adopt(gpa: std.mem.Allocator, domain: *client.Domain, fd: *protocol.Fd, limits: Limits) !*Display {
                try limits.validate();
                const d = try gpa.create(Display);
                errdefer gpa.destroy(d);
                d.* = .{ .allocator = gpa, .limits = limits };
                if (has_dmabuf) if (limits.dmabuf) |config| {
                    d.dma = try Dma.Display.open(gpa, config);
                    d.limits.dmabuf = null;
                };
                errdefer if (has_dmabuf) if (d.dma) |dma| dma.close(gpa);
                if (comptime Input != void) {
                    try d.input.init(gpa, limits.seat_name orelse return error.SeatRequired, limits.compose_locale);
                    // Name copied into the input owner; retain no caller slice.
                    d.limits.seat_name = null;
                    d.limits.compose_locale = null;
                    d.input.cursor.mode = limits.cursor_mode;
                    d.input.ime_requested = limits.ime;
                    d.input.extended_keyboard = limits.extended_keyboard;
                    d.input.selections.clipboard.requested = limits.clipboard;
                    d.input.selections.primary.requested = limits.primary_selection;
                }
                errdefer if (comptime Input != void) d.input.deinit();
                d.conn = try d.owner.adopt(domain, gpa, fd, limits.transport);
                errdefer d.owner.close() catch |err| std.debug.panic("display constructor rollback: {t}", .{err});
                errdefer if (d.activation) |state| gpa.destroy(state);
                try d.start();
                return d;
            }

            fn start(d: *Display) !void {
                if (d.limits.output_capture) {
                    const owner = try d.allocator.create(Capture);
                    owner.* = .{};
                    d.capture_owner = owner;
                }
                errdefer if (d.capture_owner) |owner| d.allocator.destroy(owner);
                if (d.limits.activation) {
                    const state = try d.allocator.create(ActivationState);
                    state.* = .{};
                    d.activation = state;
                }
                if (has_dmabuf) if (d.dma) |dma| {
                    dma.transport_fd = (try d.conn.pollInterest()).fd;
                };
                const req = d.conn.requests();
                const registry = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).getRegistry(req);
                try d.conn.setListener(registry, d, onRegistry);
                try d.queueSync();
            }

            fn queueSync(d: *Display) !void {
                const req = d.conn.requests();
                const cb = try (wl.Display{ .id = .display, .stamp = req.display().stamp }).sync(req);
                try d.conn.setListener(cb, d, onSync);
                d.sync = cb;
            }

            /// Queue one display sync on a ready connection; caller drives completion.
            pub fn barrier(d: *Display) !void {
                try d.available();
                if (d.phase != .ready) return error.NotReady;
                if (d.sync != null) return error.SyncPending;
                d.queueSync() catch |err| {
                    d.conn.abandon(err);
                    return err;
                };
            }

            fn onSync(d: *Display, _: *client.Connection, cb: wl.Callback, _: wl.Callback.Event) !void {
                if (d.sync == null or d.sync.?.stamp != cb.stamp) return error.InvalidSync;
                d.sync = null;
                d.syncs += 1;
                switch (d.phase) {
                    .registry => {
                        d.phase = .properties;
                        try d.queueSync();
                    },
                    .properties => {
                        if (d.compositor == null or d.shm == null or !d.xrgb) return error.RequiredGlobals;
                        if (has_dmabuf) if (d.dma) |dma| if (!dma.ready()) return error.RequiredGlobals;
                        if (comptime Input != void) {
                            d.input.cursor.compositor = d.compositor;
                            d.input.cursor.shm = d.shm;
                        }
                        d.phase = .ready;
                    },
                    .ready => {},
                }
            }

            /// True only after discovery/property fences on a healthy connection.
            pub fn ready(d: *const Display) bool {
                return d.phase == .ready and d.conn.failure() == null;
            }

            fn available(d: *Display) !void {
                if (d.driving or d.painting) return error.Reentrant;
                if (comptime @hasDecl(client.Connection, "foreignActive")) {
                    if (d.conn.foreignActive()) return error.Reentrant;
                }
                if (d.conn.failure() != null) return error.ConnectionFailed;
            }

            /// Optional protocol availability, not a compositor policy promise.
            pub fn activationAvailable(d: *const Display) bool {
                const state = d.activation orelse return false;
                return d.ready() and !state.removed and state.manager != null;
            }

            fn activationTarget(d: *const Display, target: wl.Surface) bool {
                for (d.surfaces) |slot| {
                    const surface = slot orelse continue;
                    if (std.meta.eql(surface.surface, target)) return !surface.closed and surface.toplevel != null;
                }
                return false;
            }

            fn activationFocused(d: *const Display, target: wl.Surface) bool {
                if (comptime Input == void) return false;
                return if (d.input.keyboard_focus) |focus| std.meta.eql(focus, target) else false;
            }

            fn activationOriginLive(d: *const Display, origin: ActivationOrigin) bool {
                if (comptime Input == void) return false;
                return d.dataTargetLive(origin.surface) and d.activationFocused(origin.surface) and
                    d.input.keyboard_focus_sequence == origin.focus and
                    d.input.selected != null and std.meta.eql(d.input.selected.?, origin.seat);
            }

            fn beginActivation(d: *Display, target: wl.Surface, intent: ActivationIntent, origin: ?ActivationOrigin, deadline: u64) !ActivationId {
                try d.available();
                if (!d.ready()) return error.NotReady;
                if (!d.activationAvailable()) return error.ActivationUnavailable;
                if (!d.activationTarget(target)) return error.InvalidActivationTarget;
                const state = d.activation.?;
                if (state.token != null) {
                    const view = state.view.?;
                    if (intent == .attention and view.intent == .attention and std.meta.eql(view.target, target)) return view.id;
                    return error.ActivationPending;
                }
                const sequence = try std.math.add(u64, state.sequence, 1);
                const id: ActivationId = .{ .display = d.conn.requests().display().stamp, .sequence = sequence };
                if (intent == .attention and d.activationFocused(target)) {
                    state.sequence = sequence;
                    state.view = .{ .id = id, .target = target, .intent = intent, .phase = .suppressed };
                    return id;
                }
                const req = d.conn.requests();
                const token = try state.manager.?.getActivationToken(req);
                // A partially issued token cannot be reused or abandoned
                // without accounting for its listener lifetime.
                errdefer d.conn.abandon(error.ActivationInterrupted);
                try d.conn.setListener(token, d, onActivationDone);
                if (origin) |value| {
                    try token.setSerial(req, value.serial, value.seat);
                    try token.setSurface(req, value.surface);
                }
                try token.commit(req);
                state.sequence = sequence;
                state.token = token;
                state.origin = origin;
                state.deadline = deadline;
                state.view = .{ .id = id, .target = target, .intent = intent, .phase = .pending };
                return id;
            }

            /// Best-effort serial-free attention hint. Compositor policy
            /// may ignore it or activate the window; no focus guarantee.
            /// Focused targets suppress it. Same pending target coalesces.
            pub fn requestAttention(d: *Display, target: wl.Surface) !ActivationId {
                if (comptime Input == void) return error.BackendUnavailable;
                const now = try client.wait.nowNs();
                return d.beginActivation(target, .attention, null, now +| 5 * std.time.ns_per_s);
            }

            /// Request activation from one recent delivered focused press.
            /// Only the compositor can authorize the actual focus change.
            pub fn requestActivation(d: *Display, target: wl.Surface, trigger: ActivationTrigger) !ActivationId {
                if (comptime Input == void) return error.BackendUnavailable;
                try d.available();
                if (!d.activationAvailable()) return error.ActivationUnavailable;
                if (!d.activationTarget(trigger.surface)) return error.StaleActivationTrigger;
                const press = try d.input.checkActivation(trigger, try client.wait.nowNs());
                const id = try d.beginActivation(target, .activate, .{
                    .surface = trigger.surface,
                    .seat = d.input.selected.?,
                    .serial = press.serial,
                    .focus = d.input.keyboard_focus_sequence,
                }, press.received_ns +| 5 * std.time.ns_per_s);
                d.input.revokeActivation();
                return id;
            }

            /// Copy the latest local receipt. No token string escapes.
            pub fn activationStatus(d: *const Display) ?ActivationView {
                const state = d.activation orelse return null;
                var view = state.view orelse return null;
                if (view.phase == .pending and d.conn.failure() != null) view.phase = .connection_failed;
                return view;
            }

            /// Caller includes this deadline in its existing poll wait.
            pub fn activationDeadline(d: *const Display) ?u64 {
                const state = d.activation orelse return null;
                if (state.token == null or d.conn.failure() != null) return null;
                return state.deadline;
            }

            fn retireActivation(d: *Display, phase: ActivationPhase) !void {
                const state = d.activation orelse return;
                const token = state.token orelse return;
                if (d.conn.failure() == null) try token.destroy(d.conn.requests());
                state.token = null;
                state.origin = null;
                state.view.?.phase = phase;
            }

            /// Retire an expired or invalidated request without a hidden timer.
            pub fn serviceActivation(d: *Display) !void {
                try d.available();
                const state = d.activation orelse return;
                if (state.token == null) return;
                if (try client.wait.nowNs() >= state.deadline) {
                    try d.retireActivation(.expired);
                } else if (!d.activationTarget(state.view.?.target)) {
                    try d.retireActivation(.cancelled);
                } else if (state.origin) |origin| {
                    if (!d.activationOriginLive(origin)) try d.retireActivation(.stale_origin);
                } else if (d.activationFocused(state.view.?.target)) {
                    try d.retireActivation(.suppressed);
                }
            }

            /// Withdraw only this exact still-pending request.
            pub fn cancelActivation(d: *Display, id: ActivationId) !void {
                try d.available();
                const state = d.activation orelse return error.StaleActivation;
                if (state.token == null or !std.meta.eql(state.view.?.id, id)) return error.StaleActivation;
                try d.retireActivation(.cancelled);
            }

            fn onActivationDone(d: *Display, c: *client.Connection, token: xdg.ActivationTokenV1, event: xdg.ActivationTokenV1.Event) !void {
                const state = d.activation orelse return error.ActivationOccurrence;
                if (state.token == null or !std.meta.eql(state.token.?, token)) return error.ActivationOccurrence;
                const view = state.view.?;
                var phase: ActivationPhase = .submitted;
                if (try client.wait.nowNs() >= state.deadline) {
                    phase = .expired;
                } else if (state.removed or !d.activationTarget(view.target)) {
                    phase = .cancelled;
                } else if (state.origin) |origin| {
                    if (!d.activationOriginLive(origin)) phase = .stale_origin;
                } else if (d.activationFocused(view.target)) {
                    phase = .suppressed;
                }
                const value = event.done.token;
                if (phase == .submitted) {
                    if (value.len == 0 or value.len > 512 or std.mem.indexOfScalar(u8, value, 0) != null) {
                        phase = .refused_token;
                    } else {
                        // Consume the opaque token directly in the callback.
                        // No logging, retained string or caller token export.
                        try state.manager.?.activate(c.requests(), value, view.target);
                    }
                }
                try d.retireActivation(phase);
            }

            /// Claim the exact selected seat and manager for one channel.
            /// The borrower owns the device and its child objects.
            pub fn claimDataDevice(d: *Display, comptime channel: SelectionChannel) !SelectionLease(channel) {
                if (comptime Input == void) return error.BackendUnavailable;
                try d.available();
                if (!d.ready()) return error.NotReady;
                const binding = &@field(d.input.selections, @tagName(channel));
                const unavailable = if (channel == .clipboard) error.ClipboardUnavailable else error.PrimarySelectionUnavailable;
                if (!binding.requested or binding.removed) return unavailable;
                const manager = binding.manager orelse return unavailable;
                const seat = d.input.selected orelse return error.SeatRequired;
                if (binding.lease != 0) return error.DataDeviceBorrowed;
                binding.serial = std.math.add(u64, binding.serial, 1) catch return error.IdentityExhausted;
                binding.revoke(d.input.trigger_sequence);
                if (channel == .clipboard) d.input.revokeDrag();
                binding.lease = binding.serial;
                binding.seat = seat;
                return .{ .connection = d.conn.requests().display().stamp, .serial = binding.lease, .manager = manager, .seat = seat };
            }

            /// Borrow exact connection for local progress and retirement
            /// even after manager or seat loss. No new device use.
            pub fn dataDeviceRetirementConnection(d: *Display, comptime channel: SelectionChannel, lease: SelectionLease(channel)) !*client.Connection {
                if (comptime Input == void) return error.BackendUnavailable;
                if (d.driving or d.painting) return error.Reentrant;
                if (comptime @hasDecl(client.Connection, "foreignActive")) {
                    if (d.conn.foreignActive()) return error.Reentrant;
                }
                const binding = &@field(d.input.selections, @tagName(channel));
                if (lease.connection != d.conn.requests().display().stamp or lease.serial == 0 or lease.serial != binding.lease or
                    binding.manager == null or !std.meta.eql(binding.manager.?, lease.manager) or
                    binding.seat == null or !std.meta.eql(binding.seat.?, lease.seat)) return error.StaleDataDevice;
                return d.conn;
            }

            /// Borrow live connection only for the exact attached channel.
            pub fn borrowDataDevice(d: *Display, comptime channel: SelectionChannel, lease: SelectionLease(channel)) !*client.Connection {
                if (comptime Input == void) return error.BackendUnavailable;
                const conn = try d.dataDeviceRetirementConnection(channel, lease);
                try d.available();
                const binding = &@field(d.input.selections, @tagName(channel));
                if (binding.removed or d.input.selected == null or
                    !std.meta.eql(d.input.selected.?, lease.seat)) return error.StaleDataDevice;
                return conn;
            }

            /// Current eligible keyboard focus, not publication authority.
            pub fn dataDeviceFocus(d: *Display, comptime channel: SelectionChannel, lease: SelectionLease(channel)) !?DataFocus {
                if (comptime Input == void) return error.BackendUnavailable;
                // zig-audit: acknowledge discard
                // reason: Only the exact live authority check is needed for the focus snapshot.
                _ = try d.borrowDataDevice(channel, lease);
                const surface = d.input.keyboard_focus orelse return null;
                if (d.input.keyboard_focus_sequence == std.math.maxInt(u64)) return error.IdentityExhausted;
                return .{ .surface = surface, .sequence = d.input.keyboard_focus_sequence };
            }

            /// Read-only exact surface membership, usable while dispatching
            /// a data-device enter/drop event. No borrowed Surface pointer
            /// or keyboard-focus authorization is created.
            pub fn dataTargetLive(d: *const Display, object: wl.Surface) bool {
                for (d.surfaces) |slot| {
                    const surface = slot orelse continue;
                    if (!surface.closed and std.meta.eql(surface.surface, object)) return true;
                }
                return false;
            }

            /// Check exact trigger authority before preparing a publication.
            pub fn checkDataDeviceTrigger(d: *Display, comptime channel: SelectionChannel, lease: SelectionLease(channel), trigger: DataTrigger) !void {
                if (comptime Input == void) return error.BackendUnavailable;
                // zig-audit: acknowledge discard
                // reason: Verify the selected healthy lease before checking its input authority.
                _ = try d.borrowDataDevice(channel, lease);
                try d.input.checkDataTrigger(channel, trigger);
            }

            /// Consume one genuine delivered trigger for the exact live channel.
            pub fn takeDataDeviceSerial(d: *Display, comptime channel: SelectionChannel, lease: SelectionLease(channel), trigger: DataTrigger) !u32 {
                if (comptime Input == void) return error.BackendUnavailable;
                // zig-audit: acknowledge discard
                // reason: The exact healthy borrowed seat is the authority for this input occurrence.
                _ = try d.borrowDataDevice(channel, lease);
                return d.input.takeDataSerial(channel, trigger);
            }

            /// Check the exact ordinary lease and active delivered grab.
            pub fn checkDragTrigger(d: *Display, lease: SelectionLease(.clipboard), trigger: DragTrigger) !void {
                if (comptime Input == void) return error.BackendUnavailable;
                // zig-audit: acknowledge discard
                // reason: Exact healthy ordinary lease must remain attached.
                _ = try d.borrowDataDevice(.clipboard, lease);
                if (!d.dataTargetLive(trigger.surface)) return error.StaleDragTrigger;
                try d.input.checkDrag(trigger);
            }

            /// Consume genuine active press authority before start_drag.
            pub fn takeDragSerial(d: *Display, lease: SelectionLease(.clipboard), trigger: DragTrigger) !u32 {
                if (comptime Input == void) return error.BackendUnavailable;
                try d.checkDragTrigger(lease, trigger);
                return d.input.takeDragSerial(trigger);
            }

            /// Retire this borrow after the device no longer owns callbacks.
            pub fn releaseDataDevice(d: *Display, comptime channel: SelectionChannel, lease: SelectionLease(channel)) !void {
                if (comptime Input == void) return error.BackendUnavailable;
                // zig-audit: acknowledge discard
                // reason: Check exact live borrow independently of seat or connection health.
                _ = try d.dataDeviceRetirementConnection(channel, lease);
                const binding = &@field(d.input.selections, @tagName(channel));
                binding.revoke(d.input.trigger_sequence);
                if (channel == .clipboard) d.input.revokeDrag();
                binding.lease = 0;
                binding.seat = null;
            }

            /// Return the selected input owner's admissible repeat deadline.
            pub fn repeatDeadline(d: *const Display) ?u64 {
                if (comptime Input == void) return null;
                if (d.conn.failure() != null) return null;
                return d.input.repeatDeadline();
            }

            /// Arm one repeat using the exact consumed press ticket and caller rate ceiling.
            pub fn armRepeat(d: *Display, event: @import("input.zig").Event, now: u64, max_rate: u32) !bool {
                if (comptime Input == void) @compileError("input is disabled");
                try d.available();
                return d.input.armRepeat(event, now, max_rate);
            }

            /// Admit at most one due repeat using current key policy and state.
            pub fn advanceRepeat(d: *Display, now: u64, comptime allow: fn (@import("input.zig").Key) bool) !bool {
                if (comptime Input == void) @compileError("input is disabled");
                try d.available();
                return d.input.advanceRepeat(now, allow);
            }

            /// Apply a cursor choice using the exact pointer focus authority.
            pub fn setCursor(d: *Display, focus: @import("cursor.zig").Focus, choice: @import("cursor.zig").Choice) !void {
                if (comptime Input == void) @compileError("input is disabled");
                try d.available();
                try d.input.setCursor(d.conn, focus, choice);
            }

            /// Retire cursor resources only after pointer focus has left.
            pub fn retireCursor(d: *Display) !void {
                if (comptime Input == void) @compileError("input is disabled");
                try d.available();
                if (d.input.pointer_focus != null) return error.CursorFocusLive;
                d.input.cursor.retire(d.conn) catch |err| {
                    d.conn.abandon(err);
                    return err;
                };
                d.input.cursor.mode = .disabled;
            }

            /// Enable a fresh exact field with complete context.
            pub fn enableIme(d: *Display, focus: @import("ime.zig").Focus, state: @import("ime.zig").Context) !@import("ime.zig").Field {
                if (comptime Input == void) @compileError("input is disabled");
                try d.available();
                return d.input.enableIme(d.conn, focus, state);
            }

            /// Publish the latest context if the exact field permits it.
            pub fn updateIme(d: *Display, field: @import("ime.zig").Field, state: @import("ime.zig").Context) !bool {
                if (comptime Input == void) @compileError("input is disabled");
                try d.available();
                return d.input.updateIme(d.conn, field, state);
            }

            /// Begin exact field retirement without waiting synchronously.
            pub fn disableIme(d: *Display, field: @import("ime.zig").Field) !void {
                if (comptime Input == void) @compileError("input is disabled");
                try d.available();
                try d.input.disableIme(d.conn, field);
            }

            /// Prepare one transport-specific readiness interest.
            pub fn interest(d: *Display) !client.Owner.Interest {
                try d.available();
                return d.owner.interest();
            }

            /// Consume exact readiness and dispatch the resulting bounded transport turn.
            pub fn advance(d: *Display, ready_: client.Owner.Interest) !void {
                try d.available();
                d.driving = true;
                defer d.driving = false;
                // zig-audit: acknowledge discard
                // reason: Transport progress is accounted by the owner; the display consumes delivered state, not its backend-specific count.
                _ = try d.owner.advance(ready_);
                if (comptime Input != void) if (d.capture_owner) |owner| try owner.checkPointer(d.conn, d.input.pointer);
            }

            /// Retire an unused readiness interest, including C prepared reads.
            pub fn cancel(d: *Display, ready_: client.Owner.Interest) !void {
                try d.owner.cancel(ready_);
            }

            /// Attempt bounded request publication without a synchronous wait.
            pub fn flushSome(d: *Display) !client.Connection.Progress {
                try d.available();
                return d.conn.flushSome();
            }

            /// Exact caller-selected DRM render node.
            pub fn dmabufNode(d: *const Display) !struct { major: u32, minor: u32, number: u64 } {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const dma = d.dma orelse return error.BackendUnavailable;
                return .{ .major = dma.node.major, .minor = dma.node.minor, .number = dma.node.number() };
            }

            /// Current bounded descriptor extent commitments, not VRAM.
            pub fn dmabufImportedBytes(d: *const Display) u64 {
                if (comptime !has_dmabuf) return 0;
                return if (d.dma) |dma| dma.imported_bytes else 0;
            }

            /// Terminal direct-presentation connection retirement. Stop
            /// wire traffic but retain all local timeline ownership.
            pub fn terminateDmaBuf(d: *Display) !void {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                if (d.driving or d.painting) return error.Reentrant;
                const dma = d.dma orelse return error.BackendUnavailable;
                try dma.terminate(d.conn);
            }

            /// Retire a display after all surface owners have been consumed.
            pub fn destroy(d: *Display) !void {
                if (d.driving or d.painting) return error.Reentrant;
                if (comptime Input != void) {
                    if (d.input.selections.clipboard.lease != 0 or d.input.selections.primary.lease != 0) return error.DataDeviceBorrowed;
                }
                for (d.surfaces) |slot| if (slot != null) return error.SurfacesLive;
                std.debug.assert(d.mapped_bytes == 0);
                try d.owner.close();
                if (d.capture_owner) |owner| {
                    owner.freeLocal();
                    d.allocator.destroy(owner);
                }
                if (d.activation) |state| d.allocator.destroy(state);
                if (has_dmabuf) if (d.dma) |dma| dma.close(d.allocator);
                if (comptime Input != void) d.input.deinit();
                d.allocator.destroy(d);
            }

            /// Capture progress without crossing the selected output lifetime.
            pub fn captureStatus(d: *const Display) capture.Status {
                const owner = d.capture_owner orelse return .idle;
                return if (owner.live) |live| live.status else .idle;
            }

            /// Begin only on a currently live output occurrence.
            pub fn beginCapture(d: *Display, id: OutputId, paint_cursor: bool) !void {
                try d.available();
                if (!d.ready()) return error.NotReady;
                const owner = d.capture_owner orelse return error.CaptureUnavailable;
                const output = d.outputObject(id) orelse return error.InvalidOutput;
                try owner.begin(d.conn, output, paint_cursor);
            }

            /// Metadata capture requires the exact selected seat's current
            /// pointer and both output-capture managers on this connection.
            pub fn cursorCaptureAvailable(d: *const Display) bool {
                if (comptime Input == void) return false;
                const owner = d.capture_owner orelse return false;
                return d.ready() and d.input.pointer != null and owner.cursorAvailable();
            }

            /// Capture the clean output plus the real independent cursor.
            pub fn beginCaptureWithCursor(d: *Display, id: OutputId) !void {
                if (comptime Input == void) return error.CaptureUnavailable;
                try d.available();
                if (!d.cursorCaptureAvailable()) return error.CaptureUnavailable;
                const output = d.outputObject(id) orelse return error.InvalidOutput;
                try d.capture_owner.?.beginWithCursor(d.conn, output, d.input.pointer.?, d.allocator);
            }

            /// Progress of the independent cursor image session, not the output copy.
            pub fn cursorCaptureStatus(d: *const Display) capture.Status {
                const owner = d.capture_owner orelse return .idle;
                return owner.cursorStatus();
            }

            /// Request independent cursor pixels; outside the captured area
            /// this is a no-op. One outstanding request is permitted.
            pub fn requestCursorCapture(d: *Display) !void {
                try d.available();
                const owner = d.capture_owner orelse return error.CaptureUnavailable;
                try owner.requestCursor(d.conn, d.shm orelse return error.RequiredGlobals, d.limits.max_side, d.limits.max_buffer_bytes);
            }

            /// Borrow the exact cursor observation until dispatch/retirement.
            /// Its bitmap remains stable during a subsequent pending copy.
            pub fn capturedCursor(d: *const Display) ?capture.CursorSnapshot {
                if (d.conn.failure() != null) return null;
                const owner = d.capture_owner orelse return null;
                return owner.cursorSnapshot();
            }

            /// Request one frame. The caller decides when to ask for another.
            pub fn requestCapture(d: *Display) !void {
                try d.available();
                const owner = d.capture_owner orelse return error.CaptureUnavailable;
                try owner.request(d.conn, d.shm orelse return error.RequiredGlobals, d.limits.max_side, d.limits.max_buffer_bytes);
            }

            /// Borrow a completed copy until the next request or dispatch.
            pub fn capturedPixels(d: *const Display) ?capture.Pixels {
                const owner = d.capture_owner orelse return null;
                if (d.conn.failure() != null) return null;
                return owner.pixels();
            }

            /// End one active capture without shutting down the display.
            pub fn endCapture(d: *Display) !void {
                if (d.driving or d.painting) return error.Reentrant;
                if (d.capture_owner) |owner| try owner.end(d.conn);
            }

            /// Snapshot each live output's current committed facts, in slot order.
            pub fn outputSnapshot(d: *const Display) [output_capacity]?OutputInfo {
                var result: [output_capacity]?OutputInfo = @splat(null);
                for (&d.outputs, &result) |*slot, *entry| {
                    const output = if (slot.*) |*live| live else continue;
                    if (!output.ready) continue;
                    entry.* = .{ .id = @fromBackingInt(output.object.stamp), .pixels = output.pixels, .logical = output.logical, .scale = output.scale, .name = output.name[0..output.name_len] };
                }
                return result;
            }

            /// Create a noninteractive full-output layer in caller-owned stable storage.
            pub fn createLayerSurface(d: *Display, layer: *LayerSurface, id: OutputId, placement: LayerSurface.Placement, namespace: [:0]const u8) !void {
                try d.available();
                if (!d.ready()) return error.NotConfigured;
                for (d.outputs) |slot| {
                    const output = slot orelse continue;
                    if (output.object.stamp != @backingInt(id)) continue;
                    layer.* = try LayerSurface.create(d.conn, d.compositor.?, d.layers orelse return error.RequiredGlobals, d.viewporter orelse return error.RequiredGlobals, output.object, placement, namespace);
                    try layer.listen(d.conn);
                    return;
                }
                return error.InvalidOutput;
            }

            /// Prepare XRGB pixels without touching any displayed layer.
            pub fn prepareStaticBuffer(d: *Display, io: std.Io, extent: Extent, max_bytes: usize, bytes: []const u8) !StaticBuffer {
                try d.available();
                if (!d.ready()) return error.NotConfigured;
                return StaticBuffer.prepare(d.conn, d.shm.?, io, extent, max_bytes, bytes);
            }

            fn outputIndex(d: *const Display, object: wl.Output) ?usize {
                for (d.outputs, 0..) |slot, i| {
                    if (slot) |output| if (output.object.stamp == object.stamp) return i;
                }
                return null;
            }

            /// Resolve a live occurrence for layer creation without exposing the registry.
            pub fn outputObject(d: *const Display, id: OutputId) ?wl.Output {
                for (d.outputs) |slot| {
                    if (slot) |output| if (output.object.stamp == @backingInt(id)) return output.object;
                }
                return null;
            }

            /// Find a live output occurrence by its exact advertised name.
            pub fn outputNamed(d: *const Display, name: []const u8) ?wl.Output {
                for (d.outputs) |slot| {
                    if (slot) |output| if (std.mem.eql(u8, output.name[0..output.name_len], name)) return output.object;
                }
                return null;
            }

            fn refresh(d: *Display) !void {
                for (d.surfaces) |slot| if (slot) |surface| try surface.refreshScale();
            }

            fn onRegistry(d: *Display, c: *client.Connection, registry: wl.Registry, event: wl.Registry.Event) !void {
                if (comptime Input != void) {
                    if (try d.input.registry(c, registry, event)) return;
                }
                if (d.capture_owner) |owner| if (try owner.registry(c, registry, event)) return;
                const g = switch (event) {
                    .global => |g| g,
                    .global_remove => |r| {
                        if (d.activation) |state| {
                            if (state.global == r.name) {
                                state.removed = true;
                                state.global = null;
                                if (comptime Input != void) {
                                    d.input.activation_enabled = false;
                                    d.input.revokeActivation();
                                }
                                try d.retireActivation(.cancelled);
                                try state.manager.?.destroy(c.requests());
                                state.manager = null;
                                return;
                            }
                        }
                        if (d.logical_manager_name == r.name) {
                            if (d.logical_manager) |manager| try manager.destroy(c.requests());
                            d.logical_manager = null;
                            d.logical_manager_name = null;
                            return;
                        }
                        for (d.manager_names) |name| if (name == r.name) return error.RequiredGlobalRemoved;
                        if (has_dmabuf) if (d.dma) |dma| if (dma.removed(r.name)) return error.RequiredGlobalRemoved;
                        for (&d.outputs, 0..) |*slot, i| {
                            const out = slot.* orelse continue;
                            if (out.global != r.name) continue;
                            if (d.capture_owner) |owner| try owner.removed(c, out.object);
                            if (out.logical_object) |logical| {
                                try c.clearListener(logical);
                                try logical.destroy(c.requests());
                            }
                            try c.clearListener(out.object);
                            try out.object.release(c.requests());
                            slot.* = null;
                            for (d.surfaces) |s| if (s) |surface| {
                                surface.entered.unset(i);
                            };
                            try d.refresh();
                            break;
                        }
                        return;
                    },
                };
                const req = c.requests();
                if (has_dmabuf) if (d.dma) |dma| try dma.registry(c, registry, g.name, g.interface, g.version);
                if (d.activation) |state| {
                    if (std.mem.eql(u8, g.interface, xdg.ActivationV1.interface.name)) {
                        if (!state.removed and state.manager == null and g.version >= 1) {
                            state.manager = try registry.bind(req, g.name, xdg.ActivationV1, 1);
                            state.global = g.name;
                            if (comptime Input != void) d.input.activation_enabled = true;
                        }
                        return;
                    }
                }
                if (std.mem.eql(u8, g.interface, "wl_compositor") and d.compositor == null) {
                    if (g.version < 4) return error.RequiredVersion;
                    d.compositor = try registry.bind(req, g.name, wl.Compositor, @min(g.version, 6));
                    d.manager_names[0] = g.name;
                } else if (std.mem.eql(u8, g.interface, "wl_shm") and d.shm == null) {
                    d.shm = try registry.bind(req, g.name, wl.Shm, 1);
                    try c.setListener(d.shm.?, d, onShm);
                    d.manager_names[1] = g.name;
                } else if (std.mem.eql(u8, g.interface, "xdg_wm_base") and d.wm == null) {
                    d.wm = try registry.bind(req, g.name, xdg.WmBase, @min(g.version, 3));
                    try c.setListener(d.wm.?, {}, onWm);
                    d.manager_names[2] = g.name;
                } else if (std.mem.eql(u8, g.interface, "zwlr_layer_shell_v1") and d.layers == null) {
                    d.layers = try registry.bind(req, g.name, zwlr.LayerShellV1, 1);
                    d.manager_names[3] = g.name;
                } else if (std.mem.eql(u8, g.interface, "wp_viewporter") and d.viewporter == null) {
                    d.viewporter = try registry.bind(req, g.name, wp.Viewporter, 1);
                    d.manager_names[4] = g.name;
                } else if (std.mem.eql(u8, g.interface, "wp_fractional_scale_manager_v1") and d.fractional_manager == null) {
                    d.fractional_manager = try registry.bind(req, g.name, wp.FractionalScaleManagerV1, 1);
                    d.manager_names[5] = g.name;
                } else if (std.mem.eql(u8, g.interface, zxdg.OutputManagerV1.interface.name) and d.logical_manager == null and g.version >= 3) {
                    d.logical_manager = try registry.bind(req, g.name, zxdg.OutputManagerV1, 3);
                    d.logical_manager_name = g.name;
                    for (&d.outputs) |*slot| if (slot.*) |*output| try d.attachLogicalOutput(output);
                } else if (std.mem.eql(u8, g.interface, "wl_output") and g.version >= 3) {
                    for (d.outputs) |slot| if (slot) |out| {
                        if (out.global == g.name) return error.DuplicateOutput;
                    };
                    for (&d.outputs) |*slot| {
                        if (slot.* != null) continue;
                        const object = try registry.bind(req, g.name, wl.Output, @min(g.version, 4));
                        slot.* = .{ .global = g.name, .object = object };
                        try c.setListener(object, d, onOutput);
                        try d.attachLogicalOutput(&slot.*.?);
                        return;
                    }
                    return error.OutputLimit;
                }
            }

            fn onShm(d: *Display, _: *client.Connection, _: wl.Shm, e: wl.Shm.Event) void {
                if (e.format.format == .xrgb8888) d.xrgb = true;
                if (e.format.format == .argb8888) d.argb = true;
                if (comptime Input != void) {
                    if (e.format.format == .argb8888) d.input.cursor.argb = true;
                }
            }

            fn onWm(_: void, c: *client.Connection, wm: xdg.WmBase, e: xdg.WmBase.Event) !void {
                try wm.pong(c.requests(), e.ping.serial);
            }

            fn attachLogicalOutput(d: *Display, output: *Output) !void {
                if (output.logical_object != null) return;
                const manager = d.logical_manager orelse return;
                const logical = try manager.getXdgOutput(d.conn.requests(), output.object);
                try d.conn.setListener(logical, d, onLogicalOutput);
                output.logical_object = logical;
            }

            fn onLogicalOutput(d: *Display, _: *client.Connection, object: zxdg.OutputV1, event: zxdg.OutputV1.Event) !void {
                for (&d.outputs) |*slot| {
                    const output = if (slot.*) |*live| live else continue;
                    const logical = output.logical_object orelse continue;
                    if (logical.stamp != object.stamp) continue;
                    switch (event) {
                        .logical_position => |position| output.logical_position = .{ .x = position.x, .y = position.y },
                        .logical_size => |size| {
                            output.logical_extent = if (size.width > 0 and size.height > 0)
                                .{ .width = @intCast(size.width), .height = @intCast(size.height) }
                            else
                                null;
                        },
                        else => {},
                    }
                    return;
                }
                return error.InvalidOutput;
            }

            fn onOutput(d: *Display, _: *client.Connection, object: wl.Output, event: wl.Output.Event) !void {
                const i = d.outputIndex(object) orelse return error.InvalidOutput;
                const output = &d.outputs[i].?;
                switch (event) {
                    .geometry => |hint| output.transform = hint.transform,
                    .mode => |hint| {
                        if (hint.flags.current and hint.width > 0 and hint.height > 0)
                            output.mode = .{ .width = @intCast(hint.width), .height = @intCast(hint.height) };
                    },
                    .scale => |hint| output.pending_scale = try geometry.integerScale(hint.factor),
                    .name => |hint| {
                        if (hint.name.len > output.name.len) return error.OutputNameLimit;
                        @memcpy(output.name[0..hint.name.len], hint.name);
                        output.name_len = hint.name.len;
                    },
                    .done => {
                        output.ready = true;
                        // xdg-output v3 batches its logical changes with this done fence.
                        output.logical = if (output.logical_position) |position| blk: {
                            const extent = output.logical_extent orelse break :blk null;
                            break :blk .{ .x = position.x, .y = position.y, .width = extent.width, .height = extent.height };
                        } else null;
                        if (output.mode) |mode| if (output.transform) |transform| {
                            output.pixels = switch (transform) {
                                .@"90", .@"270", .flipped_90, .flipped_270 => .{ .width = mode.height, .height = mode.width },
                                else => mode,
                            };
                        };
                        if (output.scale != output.pending_scale) {
                            output.scale = output.pending_scale;
                            try d.refresh();
                        }
                    },
                    else => {},
                }
            }
        };

        /// Scoped writable native-endian pixels in the surface’s CPU buffer format.
        pub const Frame = struct {
            logical: Extent,
            scale: u32,
            layout: Layout,
            pixels: []u32,
        };
        /// Outcome of one draw attempt, including independent pacing/storage fences.
        pub const Draw = enum { not_configured, clean, frame_pending, buffers_busy, budget_busy, presented, closed };

        const Buffer = struct {
            owner: ?*Surface = null,
            object: ?wl.Buffer = null,
            layout: Layout = undefined,
            memory: ?[]align(std.heap.page_size_min) u8 = null,
            busy: bool = false,

            fn released(b: *Buffer, _: *client.Connection, object: wl.Buffer, _: wl.Buffer.Event) !void {
                if (!b.busy or b.object == null or b.object.?.stamp != object.stamp) return error.InvalidRelease;
                b.busy = false;
                b.owner.?.releases += 1;
            }

            fn freeLocal(b: *Buffer, d: *Display) void {
                if (b.memory) |memory| {
                    // zig-audit: acknowledge panic
                    // reason: The owner increments this budget on successful mmap and decrements once per retained mapping.
                    if (memory.len > d.mapped_bytes) @panic("mapping budget ownership corrupted");
                    const result = linux.munmap(memory.ptr, memory.len);
                    // zig-audit: acknowledge panic
                    // reason: An owned page-aligned nonempty mapping must retire; never account a failed unmap as free.
                    if (linux.errno(result) != .SUCCESS) @panic("owned surface mapping retirement failed");
                    d.mapped_bytes -= memory.len;
                }
                b.* = .{};
            }

            fn retire(b: *Buffer, d: *Display) !void {
                if (b.object) |object| {
                    try d.conn.clearListener(object);
                    try object.destroy(d.conn.requests());
                }
                b.freeLocal(d);
            }

            fn create(b: *Buffer, s: *Surface, layout: Layout) !void {
                const d = s.display;
                std.debug.assert(b.memory == null and b.object == null);
                std.debug.assert(layout.bytes <= d.limits.mapped_bytes - d.mapped_bytes);
                const rc = linux.memfd_create("wattle-cpu-buffer", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
                if (linux.errno(rc) != .SUCCESS) return error.Memfd;
                var fd: protocol.Fd = @intCast(rc);
                defer if (fd >= 0) {
                    resources.closeOwned(fd);
                };
                if (linux.errno(linux.ftruncate(fd, @intCast(layout.bytes))) != .SUCCESS) return error.Truncate;
                if (linux.errno(linux.fcntl(fd, linux.F.ADD_SEALS, linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL)) != .SUCCESS)
                    return error.Seal;
                const mapped = linux.mmap(null, layout.bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
                if (linux.errno(mapped) != .SUCCESS) return error.Map;
                b.* = .{
                    .owner = s,
                    .layout = layout,
                    // zig-audit: acknowledge ptr_from_int
                    // reason: Successful mmap returns the page-aligned owned address of exactly layout.bytes.
                    .memory = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(mapped))[0..layout.bytes],
                };
                d.mapped_bytes += layout.bytes;
                d.peak_mapped_bytes = @max(d.peak_mapped_bytes, d.mapped_bytes);
                errdefer b.freeLocal(d);
                b.createWire(d, &fd) catch |err| {
                    d.conn.abandon(err);
                    return err;
                };
            }

            fn createWire(b: *Buffer, d: *Display, fd: *protocol.Fd) !void {
                const layout = b.layout;
                const req = d.conn.requests();
                const pool = try d.shm.?.createPool(req, .{ .move = fd }, @intCast(layout.bytes));
                b.object = try pool.createBuffer(req, 0, @intCast(layout.extent.width), @intCast(layout.extent.height), @intCast(layout.stride), if (b.owner.?.cpu_alpha) .argb8888 else .xrgb8888);
                try pool.destroy(req);
                try d.conn.setListener(b.object.?, b, released);
            }
        };

        /// The states admitted by XDG toplevel v1, published at the matching
        /// xdg_surface.configure fence. Activation is not keyboard focus.
        pub const ToplevelState = packed struct(u4) {
            maximized: bool = false,
            fullscreen: bool = false,
            resizing: bool = false,
            activated: bool = false,
        };

        /// One stable role, configure state and release-fenced buffer owner.
        pub const Surface = struct {
            display: *Display,
            index: usize,
            requested: Extent,
            raster_extent: ?Extent = null,
            logical: ?Extent = null,
            pending: ?Extent = null,
            pending_state: ?ToplevelState = null,
            toplevel_state: ToplevelState = .{},
            scale: u32 = scale_unit,
            fractional_preferred: ?u32 = null,
            integer_preferred: ?u32 = null,
            entered: std.StaticBitSet(output_capacity) = .empty,
            viewport: ?wp.Viewport = null,
            fractional: ?wp.FractionalScaleV1 = null,
            surface: wl.Surface = undefined,
            xdg_surface: ?xdg.Surface = null,
            toplevel: ?xdg.Toplevel = null,
            layer: ?zwlr.LayerSurfaceV1 = null,
            cpu_alpha: bool = false,
            layer_keyboard: bool = false,
            layer_keyboard_mutable: bool = false,
            popup: ?xdg.Popup = null,
            popup_parent: ?*Surface = null,
            popup_parent_keyboard: bool = false,
            popup_token: u32 = 0,
            popup_waiting_for: ?u32 = null,
            buffers: [max_buffers]Buffer = @splat(.{}),
            callback: ?wl.Callback = null,
            dirty: bool = true,
            closed: bool = false,
            configures: u64 = 0,
            frames: u64 = 0,
            releases: u64 = 0,
            presents: u64 = 0,
            buffer_scale: i32 = 1,
            dma_viewport_destination: ?Extent = null,
            dma_window_geometry: ?Extent = null,
            // Exactly one publication owner; no SHM/WSI mixing.
            mode: enum { cpu, wsi, dmabuf } = .cpu,
            dma: if (has_dmabuf) ?*Dma.Role else void = if (has_dmabuf) null else {},
            wsi_frame_prepared: ?struct { layout: Layout, configures: u64, scale: u32 } = null,
            wsi_abandoned: bool = false,
            last_layout: ?Layout = null,

            /// Admit a role and queue its initial empty commit, without drawing.
            pub fn create(d: *Display, requested: Extent, role: Role) !*Surface {
                return createMode(d, requested, role, .cpu);
            }

            /// Diagnostic libwayland role without CPU attach; Window owns its viewport.
            pub fn createWsi(d: *Display, requested: Extent, role: Role) !*Surface {
                if (comptime !@hasDecl(client.Connection, "WsiHandles")) return error.BackendUnavailable;
                if (role != .toplevel) return error.RoleUnavailable;
                return createMode(d, requested, role, .wsi);
            }

            /// Create a direct explicit-sync XDG role on the Zig wire transport.
            pub fn createDmaBuf(d: *Display, requested: Extent, role: Role) !*Surface {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                if (role != .toplevel or d.dma == null) return error.RoleUnavailable;
                return createMode(d, requested, role, .dmabuf);
            }

            fn createMode(d: *Display, requested: Extent, role: Role, mode: @FieldType(Surface, "mode")) !*Surface {
                try d.available();
                if (!d.ready()) return error.NotReady;
                // zig-audit: acknowledge discard
                // reason: Validate the requested logical extent before allocating a surface; final physical layout is determined by configure/scale.
                _ = try requested.layout(d.limits.max_side, d.limits.max_buffer_bytes);
                const raster = if (role == .layer) role.layer.raster_extent else null;
                const raster_scale: u32 = if (raster) |extent| scale: {
                    if (d.viewporter == null) return error.RoleUnavailable;
                    // zig-audit: acknowledge discard
                    // reason: Refuse impossible explicit backing before creating a wire role.
                    _ = try extent.layout(d.limits.max_side, d.limits.max_buffer_bytes);
                    const density: u32 = @intCast((@as(u64, extent.width) * scale_unit + requested.width / 2) / requested.width);
                    try geometry.validateScale(density);
                    break :scale density;
                } else scale_unit;
                switch (role) {
                    .toplevel => |t| {
                        if (d.wm == null) return error.RoleUnavailable;
                        try validateTitle(t.title);
                    },
                    .layer => |l| {
                        if (d.layers == null or (l.alpha and !d.argb)) return error.RoleUnavailable;
                        if (l.output) |target| if (d.outputIndex(target) == null) return error.InvalidOutput;
                        // v1 layer-shell does not admit on_demand keyboard mode.
                        if (@backingInt(l.keyboard) > 1 or @backingInt(l.level) > 3 or l.exclusive_zone < -1 or
                            (l.fill_width and !(l.anchor.left and l.anchor.right)) or
                            (l.fill_height and !(l.anchor.top and l.anchor.bottom)))
                            return error.InvalidLayerPolicy;
                    },
                    .layer_popup => |popup| {
                        if (d.wm == null or (popup.alpha and !d.argb)) return error.RoleUnavailable;
                        const parent = popup.parent;
                        for (d.surfaces) |entry| {
                            if (entry == parent) break;
                        } else return error.InvalidPopupParent;
                        if (parent.layer == null or parent.closed or parent.presents == 0) return error.InvalidPopupParent;
                        switch (popup.keyboard) {
                            .pointer_only => if (parent.layer_keyboard) return error.InvalidPopupParent,
                            .parent => if (!parent.layer_keyboard_mutable) return error.InvalidLayerPolicy,
                        }
                        if (parent.popupChild() != null) return error.PopupChildLive;
                        try popup.placement.validate(parent.logical orelse return error.NotConfigured);
                    },
                    .nested_popup => |popup| {
                        if (d.wm == null) return error.RoleUnavailable;
                        const parent = popup.parent;
                        for (d.surfaces) |entry| {
                            if (entry == parent) break;
                        } else return error.InvalidPopupParent;
                        if (parent.popup == null or parent.closed or parent.presents == 0) return error.InvalidPopupParent;
                        if (parent.popupChild() != null) return error.PopupChildLive;
                        try popup.placement.validate(parent.logical orelse return error.NotConfigured);
                    },
                }
                var index: ?usize = null;
                for (d.surfaces[0..d.limits.surfaces], 0..) |slot, i| {
                    if (slot == null) {
                        index = i;
                        break;
                    }
                }
                const slot = index orelse return error.SurfaceLimit;
                const s = try d.allocator.create(Surface);
                errdefer d.allocator.destroy(s);
                s.* = .{ .display = d, .index = slot, .requested = requested, .raster_extent = raster, .scale = raster_scale, .mode = mode, .cpu_alpha = switch (role) {
                    .layer => |layer| layer.alpha,
                    .layer_popup => |popup| popup.alpha,
                    .nested_popup => |popup| popup.alpha,
                    else => false,
                } };
                s.createWire(role) catch |err| {
                    d.conn.abandon(err);
                    return err;
                };
                if (has_dmabuf and mode == .dmabuf) {
                    s.dma = Dma.Role.create(d.allocator, d.conn, d.dma.?, s.surface) catch |err| {
                        d.conn.abandon(err);
                        return err;
                    };
                }
                d.surfaces[slot] = s;
                if (comptime Input != void) d.input.register(slot, s.surface, switch (role) {
                    .toplevel => true,
                    .layer => |l| l.keyboard != .none or l.keyboard_mutable,
                    .layer_popup, .nested_popup => false,
                });
                return s;
            }

            fn validateTitle(title: [:0]const u8) !void {
                if (title.len > max_title_bytes) return error.TitleLimit;
                if (!std.unicode.utf8ValidateSlice(title) or std.mem.indexOfScalar(u8, title, 0) != null) return error.InvalidTitle;
            }

            fn liveToplevel(s: *Surface) !xdg.Toplevel {
                const d = s.display;
                try d.available();
                if (s.closed) return error.SurfaceClosed;
                if (s.index >= d.surfaces.len or d.surfaces[s.index] != s) return error.InvalidSurface;
                return s.toplevel orelse error.RoleUnavailable;
            }

            /// Queue a bounded UTF-8 title update on this exact live role.
            /// No retained title allocation or compositor roundtrip.
            pub fn setTitle(s: *Surface, title: [:0]const u8) !void {
                const top = try s.liveToplevel();
                try validateTitle(title);
                try top.setTitle(s.display.conn.requests(), title);
            }

            /// Request maximize or unmaximize. Observed state changes
            /// only at the matching xdg_surface.configure fence.
            pub fn setMaximized(s: *Surface, enabled: bool) !void {
                const top = try s.liveToplevel();
                const req = s.display.conn.requests();
                if (enabled) try top.setMaximized(req) else try top.unsetMaximized(req);
            }

            /// Request fullscreen on a compositor-selected output, or
            /// leave fullscreen. Do not change observed state locally.
            pub fn setFullscreen(s: *Surface, enabled: bool) !void {
                const top = try s.liveToplevel();
                const req = s.display.conn.requests();
                if (enabled) try top.setFullscreen(req, null) else try top.unsetFullscreen(req);
            }

            /// Best-effort minimize request. XDG v1 exposes neither
            /// observed minimization nor an inverse request.
            pub fn minimize(s: *Surface) !void {
                const top = try s.liveToplevel();
                try top.setMinimized(s.display.conn.requests());
            }

            /// Start a compositor-owned interactive move using the exact
            /// delivered active pointer press on this configured surface.
            /// Successful queue admission consumes the shared grab;
            /// compositor policy may still decline the request.
            pub fn requestMove(s: *Surface, trigger: ToplevelTrigger) !void {
                try s.requestGrab(trigger, null);
            }

            /// Start one interactive resize on a concrete edge/corner.
            /// No caller-supplied raw serial, position or geometry mutation.
            pub fn requestResize(s: *Surface, trigger: ToplevelTrigger, edge: ResizeEdge) !void {
                switch (edge) {
                    .top, .bottom, .left, .top_left, .bottom_left, .right, .top_right, .bottom_right => {},
                    else => return error.InvalidResizeEdge,
                }
                try s.requestGrab(trigger, edge);
            }

            fn requestGrab(s: *Surface, trigger: ToplevelTrigger, edge: ?ResizeEdge) !void {
                if (comptime Input == void) return error.BackendUnavailable;
                const top = try s.liveToplevel();
                if (s.logical == null) return error.NotConfigured;
                if (!std.meta.eql(trigger.surface, s.surface)) return error.StaleToplevelTrigger;
                const d = s.display;
                const serial = try d.input.checkToplevelGrab(trigger);
                const seat = d.input.selected orelse return error.StaleToplevelTrigger;
                const req = d.conn.requests();
                // One checked non-constructor request. Refusal must not
                // consume the press, including bounded queue exhaustion.
                if (edge) |e| try top.resize(req, seat, serial, e) else try top.move(req, seat, serial);
                d.input.consumeGrab(trigger);
            }

            fn createWire(s: *Surface, role: Role) !void {
                const d = s.display;
                const requested = s.requested;
                const req = d.conn.requests();
                s.surface = try d.compositor.?.createSurface(req);
                try d.conn.setListener(s.surface, s, onSurface);
                if (d.viewporter) |manager| {
                    if (s.raster_extent != null or d.fractional_manager != null)
                        s.viewport = try manager.getViewport(req, s.surface);
                    if (s.raster_extent == null) if (d.fractional_manager) |fractional| {
                        s.fractional = try fractional.getFractionalScale(req, s.surface);
                        try d.conn.setListener(s.fractional.?, s, onFractional);
                    };
                }
                switch (role) {
                    .toplevel => |t| {
                        s.xdg_surface = try d.wm.?.getXdgSurface(req, s.surface);
                        try d.conn.setListener(s.xdg_surface.?, s, onXdg);
                        s.toplevel = try s.xdg_surface.?.getToplevel(req);
                        try d.conn.setListener(s.toplevel.?, s, onToplevel);
                        try s.toplevel.?.setTitle(req, t.title);
                        try s.toplevel.?.setAppId(req, t.app_id);
                    },
                    .layer => |l| {
                        s.layer = try d.layers.?.getLayerSurface(req, s.surface, l.output, l.level, l.namespace);
                        try d.conn.setListener(s.layer.?, s, onLayer);
                        try s.layer.?.setSize(
                            req,
                            if (l.fill_width) 0 else requested.width,
                            if (l.fill_height) 0 else requested.height,
                        );
                        try s.layer.?.setAnchor(req, l.anchor);
                        try s.layer.?.setExclusiveZone(req, l.exclusive_zone);
                        try s.layer.?.setKeyboardInteractivity(req, l.keyboard);
                        s.layer_keyboard = l.keyboard != .none;
                        s.layer_keyboard_mutable = l.keyboard_mutable;
                        try s.layer.?.setMargin(req, l.margin[0], l.margin[1], l.margin[2], l.margin[3]);
                    },
                    .layer_popup, .nested_popup => {
                        const parent, const placement, const keep_keyboard = switch (role) {
                            .layer_popup => |popup| .{ popup.parent, popup.placement, popup.keyboard == .parent },
                            .nested_popup => |popup| .{ popup.parent, popup.placement, false },
                            // zig-audit: acknowledge unreachable
                            // reason: This branch only admits the two popup roles.
                            else => unreachable,
                        };
                        const p = try s.positioner(requested, placement);
                        s.xdg_surface = try d.wm.?.getXdgSurface(req, s.surface);
                        try d.conn.setListener(s.xdg_surface.?, s, onXdg);
                        s.popup = try s.xdg_surface.?.getPopup(req, parent.xdg_surface, p);
                        try d.conn.setListener(s.popup.?, s, onPopup);
                        // A layer assigns the parent before the popup's first commit.
                        if (parent.layer) |layer| try layer.getPopup(req, s.popup.?);
                        if (role == .layer_popup and role.layer_popup.pointer_passthrough) {
                            // A null region restores default hit-testing. An
                            // empty region deliberately receives no pointer input.
                            const region = try d.compositor.?.createRegion(req);
                            try s.surface.setInputRegion(req, region);
                            try region.destroy(req);
                        }
                        try p.destroy(req);
                        s.popup_parent = parent;
                        s.popup_parent_keyboard = keep_keyboard;
                    },
                }
                try s.surface.commit(req);
            }

            /// Change the keyboard policy of a configured, opted-in layer.
            /// The commit requests policy only; the compositor delivers actual
            /// keyboard enter/leave independently.
            pub fn setLayerKeyboard(s: *Surface, exclusive: bool) !void {
                const d = s.display;
                try d.available();
                const role = s.layer orelse return error.RoleUnavailable;
                if (!s.layer_keyboard_mutable or s.closed or s.presents == 0) return error.InvalidLayerPolicy;
                if (s.layer_keyboard == exclusive) return;
                if (s.popupChild()) |child| if (!child.popup_parent_keyboard) return error.PopupChildLive;
                const req = d.conn.requests();
                try role.setKeyboardInteractivity(req, if (exclusive) .exclusive else .none);
                try s.surface.commit(req);
                s.layer_keyboard = exclusive;
            }

            /// Limit input to an already configured content rectangle.
            /// Surface state is applied by the next caller-owned commit.
            pub fn setInputRect(s: *Surface, x: u32, y: u32, extent: Extent) !void {
                const d = s.display;
                try d.available();
                const logical = s.logical orelse return error.NotConfigured;
                if (s.closed or extent.width == 0 or extent.height == 0 or
                    @as(u64, x) + extent.width > logical.width or @as(u64, y) + extent.height > logical.height)
                    return error.InvalidExtent;
                const req = d.conn.requests();
                const region = try d.compositor.?.createRegion(req);
                try region.add(req, @intCast(x), @intCast(y), @intCast(extent.width), @intCast(extent.height));
                try s.surface.setInputRegion(req, region);
                try region.destroy(req);
            }

            fn popupChild(s: *const Surface) ?*Surface {
                for (s.display.surfaces) |entry| {
                    if (entry) |child| if (child.popup_parent == s) return child;
                }
                return null;
            }

            fn positioner(s: *Surface, requested: Extent, placement: PopupPlacement) !xdg.Positioner {
                const req = s.display.conn.requests();
                const p = try s.display.wm.?.createPositioner(req);
                try p.setSize(req, @intCast(requested.width), @intCast(requested.height));
                try p.setAnchorRect(req, placement.x, placement.y, @intCast(placement.width), @intCast(placement.height));
                try p.setAnchor(req, placement.anchor);
                try p.setGravity(req, placement.gravity);
                if (placement.offset.x != 0 or placement.offset.y != 0)
                    try p.setOffset(req, placement.offset.x, placement.offset.y);
                try p.setConstraintAdjustment(req, placement.constraints);
                return p;
            }

            /// Reposition an already mapped popup (XDG v3). No new frame is
            /// admitted until the compositor configures the latest token.
            pub fn repositionPopup(s: *Surface, requested: Extent, placement: PopupPlacement) !void {
                const d = s.display;
                try d.available();
                const popup = s.popup orelse return error.RoleUnavailable;
                const parent = s.popup_parent orelse return error.InvalidPopupParent;
                if (s.closed or parent.closed or s.presents == 0) return error.PopupUnavailable;
                const req = d.conn.requests();
                const version = req.versionOf(protocol.handle(popup)) orelse return error.PopupUnavailable;
                if (version < 3) return error.PopupRepositionUnavailable;
                try placement.validate(parent.logical orelse return error.NotConfigured);
                // zig-audit: acknowledge discard
                // reason: Bound requested logical geometry before allocating the positioner.
                _ = try requested.layout(d.limits.max_side, d.limits.max_buffer_bytes);
                const token = std.math.add(u32, s.popup_token, 1) catch return error.PopupTokenLimit;
                s.queuePopupReposition(popup, requested, placement, token) catch |err| {
                    d.conn.abandon(err);
                    return err;
                };
                s.popup_token = token;
                s.popup_waiting_for = token;
                s.pending = null;
                s.logical = null;
                s.requested = requested;
                s.dirty = true;
            }

            fn queuePopupReposition(s: *Surface, popup: xdg.Popup, requested: Extent, placement: PopupPlacement, token: u32) !void {
                const req = s.display.conn.requests();
                const p = try s.positioner(requested, placement);
                try popup.reposition(req, p, token);
                try p.destroy(req);
            }

            fn onPopup(s: *Surface, c: *client.Connection, _: xdg.Popup, e: xdg.Popup.Event) !void {
                if (s.closed) return;
                switch (e) {
                    .configure => |hint| {
                        if (s.popup_waiting_for != null) return;
                        if (hint.width <= 0 or hint.height <= 0) return error.InvalidExtent;
                        s.pending = .{ .width = @intCast(hint.width), .height = @intCast(hint.height) };
                    },
                    .repositioned => |hint| {
                        if (s.popup_waiting_for == hint.token) s.popup_waiting_for = null;
                    },
                    .popup_done => try s.closePopupChain(c),
                }
            }

            fn admit(s: *const Surface, logical: Extent, scale: u32) !Layout {
                const l = s.display.limits;
                const physical = s.raster_extent orelse try logical.pixels(scale, l.max_side);
                return physical.layout(l.max_side, l.max_buffer_bytes);
            }

            fn publish(s: *Surface, logical: Extent) void {
                if (s.logical == null or !std.meta.eql(s.logical.?, logical)) {
                    s.logical = logical;
                    s.dirty = true;
                }
                s.configures += 1;
            }

            fn onXdg(s: *Surface, c: *client.Connection, object: xdg.Surface, e: xdg.Surface.Event) !void {
                if (s.closed) return;
                if (s.popup != null and s.pending == null) {
                    // Ack superseded configure batches without publishing geometry.
                    return object.ackConfigure(c.requests(), e.configure.serial);
                }
                const extent = geometry.resolve(s.pending orelse .{ .width = 0, .height = 0 }, s.logical orelse s.requested);
                // Configure owns logical geometry; presentation admits physical storage.
                try extent.validate(s.display.limits.max_side);
                try object.ackConfigure(c.requests(), e.configure.serial);
                if (s.pending_state) |state| {
                    if (@as(u4, @bitCast(s.toplevel_state)) != @as(u4, @bitCast(state))) s.dirty = true;
                    s.toplevel_state = state;
                }
                s.pending = null;
                s.pending_state = null;
                s.publish(extent);
            }

            fn onToplevel(s: *Surface, _: *client.Connection, _: xdg.Toplevel, e: xdg.Toplevel.Event) !void {
                switch (e) {
                    .configure => |hint| {
                        if (hint.width < 0 or hint.height < 0) return error.InvalidExtent;
                        if (hint.states.len % 4 != 0) return error.InvalidToplevelState;
                        var state: ToplevelState = .{};
                        var offset: usize = 0;
                        while (offset < hint.states.len) : (offset += 4) {
                            switch (std.mem.readInt(u32, hint.states[offset..][0..4], @import("builtin").cpu.arch.endian())) {
                                1 => state.maximized = true,
                                2 => state.fullscreen = true,
                                3 => state.resizing = true,
                                4 => state.activated = true,
                                else => {}, // Later enum values are not v1 facts.
                            }
                        }
                        s.pending = .{ .width = @intCast(hint.width), .height = @intCast(hint.height) };
                        s.pending_state = state;
                    },
                    .close => {
                        s.closed = true;
                        if (comptime Input != void) try s.display.input.forget(s.display.conn, s.index);
                    },
                    else => {},
                }
            }

            fn onLayer(s: *Surface, c: *client.Connection, object: zwlr.LayerSurfaceV1, e: zwlr.LayerSurfaceV1.Event) !void {
                switch (e) {
                    .configure => |hint| {
                        if (s.closed) return;
                        const extent = geometry.resolve(.{ .width = hint.width, .height = hint.height }, s.logical orelse s.requested);
                        // A configure can precede the final fractional preference.
                        try extent.validate(s.display.limits.max_side);
                        try object.ackConfigure(c.requests(), hint.serial);
                        s.publish(extent);
                    },
                    .closed => try s.closePopupChain(c),
                }
            }

            fn closePopupChain(s: *Surface, c: *client.Connection) !void {
                var next: ?*Surface = s;
                while (next) |current| : (next = current.popupChild()) {
                    if (current.closed) continue;
                    current.closed = true;
                    if (comptime Input != void) try s.display.input.forget(c, current.index);
                }
            }

            fn refreshScale(s: *Surface) !void {
                if (s.closed or s.raster_extent != null) return;
                var fallback: u32 = scale_unit;
                for (s.display.outputs, 0..) |slot, i| {
                    if (slot) |out| if (s.entered.isSet(i)) {
                        fallback = @max(fallback, out.scale);
                    };
                }
                const next = s.fractional_preferred orelse s.integer_preferred orelse fallback;
                if (next == s.scale) return;
                // Integer fallback can arrive before fractional preference. Neither
                // event allocates storage; only a presentation attempt admits a buffer.
                s.scale = next;
                s.dirty = true;
            }

            fn onSurface(s: *Surface, _: *client.Connection, _: wl.Surface, e: wl.Surface.Event) !void {
                switch (e) {
                    .enter => |hint| if (s.display.outputIndex(hint.output)) |i| {
                        s.entered.set(i);
                    },
                    .leave => |hint| if (s.display.outputIndex(hint.output)) |i| {
                        s.entered.unset(i);
                    },
                    .preferred_buffer_scale => |hint| s.integer_preferred = try geometry.integerScale(hint.factor),
                    .preferred_buffer_transform => {},
                }
                try s.refreshScale();
            }

            fn onFractional(s: *Surface, _: *client.Connection, _: wp.FractionalScaleV1, e: wp.FractionalScaleV1.Event) !void {
                try geometry.validateScale(e.preferred_scale.scale);
                s.fractional_preferred = e.preferred_scale.scale;
                try s.refreshScale();
            }

            fn onFrame(s: *Surface, _: *client.Connection, object: wl.Callback, _: wl.Callback.Event) !void {
                if (s.callback == null or s.callback.?.stamp != object.stamp or s.wsi_frame_prepared != null) return error.InvalidFrame;
                s.callback = null;
                s.frames += 1;
            }

            /// Exact lifetime pin owned by the transport's proxy table.
            pub const WsiLease = if (@hasDecl(client.Connection, "WsiLease")) client.Connection.WsiLease else void;

            /// One exact exclusive transport turn, independent of lifetime pin.
            pub const WsiTurn = if (@hasDecl(client.Connection, "ForeignTurn")) client.Connection.ForeignTurn else void;

            /// Exact prepared-frame occurrence. A prior frame cannot settle a newer callback.
            pub const WsiFrame = struct {
                surface_stamp: u64,
                lease_serial: u64,
                callback_stamp: u64,
            };

            fn checkWsi(s: *Surface, lease: WsiLease) !void {
                if (comptime !@hasDecl(client.Connection, "WsiLease")) return error.BackendUnavailable;
                if (s.mode != .wsi) return error.StaleWsiLease;
                try s.display.conn.checkWsi(s.surface, lease);
            }

            /// Pin a live external-presentation surface until Vulkan retires.
            pub fn acquireWsi(s: *Surface) !WsiLease {
                if (comptime !@hasDecl(client.Connection, "WsiLease")) return error.BackendUnavailable;
                try s.display.available();
                if (s.mode != .wsi or s.closed or s.wsi_abandoned) return error.RoleUnavailable;
                return s.display.conn.pinWsi(s.surface);
            }

            /// End the exact foreign lifetime pin after Vulkan destruction.
            /// An outstanding callback makes this a terminal role retirement.
            pub fn releaseWsi(s: *Surface, lease: WsiLease) !void {
                try s.checkWsi(lease);
                if (comptime @hasDecl(client.Connection, "foreignActive")) {
                    if (s.display.conn.foreignActive()) return error.Reentrant;
                }
                if (s.callback) |cb| {
                    try s.display.conn.retireCallback(cb);
                    s.callback = null;
                    s.wsi_abandoned = true;
                    s.wsi_frame_prepared = null;
                }
                try s.display.conn.unpinWsi(s.surface, lease);
            }

            /// Bracket foreign Vulkan calls without a live adapter read lease.
            pub fn beginWsiTurn(s: *Surface, lease: WsiLease) !WsiTurn {
                if (comptime !@hasDecl(client.Connection, "beginForeign")) return error.BackendUnavailable;
                try s.checkWsi(lease);
                try s.display.available();
                if (s.wsi_abandoned or s.closed) return error.RoleUnavailable;
                return s.display.conn.beginForeign();
            }

            /// Teardown remains admissible even on a poisoned connection.
            /// No drawing or new foreign object construction in this turn.
            pub fn beginWsiRetirement(s: *Surface, lease: WsiLease) !WsiTurn {
                if (comptime !@hasDecl(client.Connection, "beginForeignRetirement")) return error.BackendUnavailable;
                try s.checkWsi(lease);
                if (s.display.driving or s.display.painting) return error.Reentrant;
                return s.display.conn.beginForeignRetirement(s.surface, lease);
            }

            /// Consume a foreign turn and reconcile outbound C queue readiness.
            pub fn endWsiTurn(s: *Surface, lease: WsiLease, turn: WsiTurn) !client.Connection.Progress {
                if (comptime !@hasDecl(client.Connection, "endForeign")) return error.BackendUnavailable;
                try s.checkWsi(lease);
                return s.display.conn.endForeign(turn);
            }

            /// Current checked physical layout for the exact external role.
            /// Window owns the viewport; WSI must use this physical extent.
            /// Without a viewport the external role remains scale-one only.
            pub fn wsiLayout(s: *const Surface) !Layout {
                if (s.mode != .wsi or s.closed or s.wsi_abandoned) return error.RoleUnavailable;
                const logical = s.logical orelse return error.NotReady;
                if (s.viewport == null and s.scale != scale_unit) return error.UnsupportedScale;
                return s.admit(logical, s.scale);
            }

            /// Queue exact geometry and one callback; WSI alone commits the buffer.
            /// The caller supplies the completed image extent, not a scale guess.
            /// Retrying a refused present retains this token, not a new callback.
            pub fn prepareWsi(s: *Surface, lease: WsiLease, physical: Extent) !WsiFrame {
                if (comptime !@hasDecl(client.Connection, "WsiLease")) return error.BackendUnavailable;
                try s.checkWsi(lease);
                try s.display.available();
                if (s.closed or s.wsi_abandoned or s.callback != null or s.wsi_frame_prepared != null) return error.InvalidFrame;
                const layout = try s.wsiLayout();
                if (!std.meta.eql(layout.extent, physical)) return error.InvalidExtent;
                s.prepareWsiWire(s.logical.?) catch |err| {
                    s.display.conn.abandon(err);
                    return err;
                };
                s.wsi_frame_prepared = .{ .layout = layout, .configures = s.configures, .scale = s.scale };
                return .{ .surface_stamp = s.surface.stamp, .lease_serial = lease.serial, .callback_stamp = s.callback.?.stamp };
            }

            fn prepareWsiWire(s: *Surface, logical: Extent) !void {
                const d = s.display;
                const req = d.conn.requests();
                if (s.viewport) |vp| try vp.setDestination(req, @intCast(logical.width), @intCast(logical.height));
                if (s.xdg_surface) |xs| try xs.setWindowGeometry(req, 0, 0, @intCast(logical.width), @intCast(logical.height));
                const cb = try s.surface.frame(req);
                s.callback = cb;
                try d.conn.setListener(cb, s, onFrame);
            }

            fn checkWsiFrame(s: *Surface, lease: WsiLease, frame: WsiFrame) !void {
                if (comptime !@hasDecl(client.Connection, "WsiLease")) return error.BackendUnavailable;
                try s.checkWsi(lease);
                const cb = s.callback orelse return error.StaleWsiFrame;
                if (frame.surface_stamp != s.surface.stamp or frame.lease_serial != lease.serial or frame.callback_stamp != cb.stamp)
                    return error.StaleWsiFrame;
            }

            /// Consume the exact prepared frame only after actual present admission.
            pub fn presentedWsi(s: *Surface, lease: WsiLease, frame: WsiFrame) !void {
                try s.checkWsiFrame(lease, frame);
                try s.display.available();
                const prepared = s.wsi_frame_prepared orelse return error.InvalidFrame;
                // A configure arriving after preparation must not be lost.
                s.wsi_frame_prepared = null;
                s.presents += 1;
                s.last_layout = prepared.layout;
                s.dirty = s.configures != prepared.configures or s.scale != prepared.scale;
            }

            /// Abandon an exact unresolved callback after GPU retirement.
            /// Terminal for this role: never accumulate server-side uncommitted
            /// callbacks through repeated abandon/prepare. Recreate the role.
            pub fn abandonWsi(s: *Surface, lease: WsiLease, frame: WsiFrame) !void {
                try s.checkWsiFrame(lease, frame);
                if (s.display.driving or s.display.painting) return error.Reentrant;
                try s.display.conn.retireCallback(s.callback.?);
                s.callback = null;
                s.wsi_frame_prepared = null;
                s.wsi_abandoned = true;
            }

            fn dmaRole(s: *Surface) !*Dma.Role {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                if (s.mode != .dmabuf) return error.RoleUnavailable;
                return s.dma orelse error.RoleUnavailable;
            }

            /// Exact currently published default and surface feedback.
            pub fn dmabufOffer(s: *Surface, device: DmaBufDevice) !DmaBufOffer {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                try s.display.available();
                return (try s.dmaRole()).offer(s.display.dma.?, device);
            }

            /// Intersect same-device default and surface XRGB modifiers.
            pub fn dmabufModifiers(s: *Surface, offer: DmaBufOffer, output: []u64) ![]const u64 {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                try s.display.available();
                return (try s.dmaRole()).modifiers(s.display.dma.?, offer, output);
            }

            /// Queue bounded async import. The memory fd remains borrowed.
            pub fn importDmaBuf(s: *Surface, offer: DmaBufOffer, plane: DmaBufPlane) !DmaBufId {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const d = s.display;
                try d.available();
                if (s.closed) return error.RoleUnavailable;
                const role = try s.dmaRole();
                for (d.surfaces) |slot| if (slot) |other| {
                    if (other.dma) |importer| if (importer.containsSource(plane.source)) return error.DuplicateBuffer;
                };
                return role.register(d.conn, d.dma.?, offer, plane, d.limits.buffers_per_surface, d.limits.max_side, d.limits.max_buffer_bytes);
            }

            /// Exact asynchronous creation status.
            pub fn dmabufStatus(s: *Surface, id: DmaBufId) !DmaBufStatus {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                return (try s.dmaRole()).status(id);
            }

            fn dmaRetirementAvailable(s: *Surface) !void {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const d = s.display;
                if (d.driving or d.painting) return error.Reentrant;
                if (d.conn.failure() != null and !d.dma.?.terminal) return error.ConnectionFailed;
            }

            /// Nonblocking readiness, including terminal local retirement.
            pub fn dmabufReleaseReady(s: *Surface, id: DmaBufId) !bool {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const role = try s.dmaRole();
                try s.dmaRetirementAvailable();
                return role.releaseReady(s.display.dma.?, id, try client.wait.nowNs());
            }

            /// Borrow one eventfd for the exact last committed buffer write.
            /// Caller may poll it until this write is replaced or retired.
            pub fn dmabufReleaseInterest(s: *Surface, id: DmaBufId) !?DmaBufInterest {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const role = try s.dmaRole();
                try s.dmaRetirementAvailable();
                return role.interest(s.display.dma.?, id);
            }

            /// Verify a live release notification and its actual timeline point.
            pub fn dmabufObserveRelease(s: *Surface, token: DmaBufInterest) !bool {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const role = try s.dmaRole();
                try s.dmaRetirementAvailable();
                return role.observe(s.display.dma.?, token, try client.wait.nowNs());
            }

            /// Obtain a fresh owned sync-file for an exact released write.
            pub fn dmabufRelease(s: *Surface, id: DmaBufId, deadline: u64) !?DmaBufRelease {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const role = try s.dmaRole();
                try s.dmaRetirementAvailable();
                return role.release(s.display.dma.?, id, deadline);
            }

            /// Physical export layout for the current logical configure and scale.
            pub fn dmabufLayout(s: *const Surface) !Layout {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                if (s.mode != .dmabuf or s.closed or s.dma == null) return error.RoleUnavailable;
                const logical = s.logical orelse return error.NotReady;
                if (s.viewport == null and s.scale % scale_unit != 0) return error.UnsupportedScale;
                return s.admit(logical, s.scale);
            }

            /// Publish a completed or pending GPU write with explicit points.
            /// No foreign WSI, SHM or internal blocking dispatch.
            pub fn presentDmaBuf(s: *Surface, offer: DmaBufOffer, id: DmaBufId, write: DmaBufWrite, completion_fd: i32) !void {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const d = s.display;
                try d.available();
                const role = try s.dmaRole();
                if (s.closed or s.callback != null) return error.InvalidFrame;
                const layout = try s.dmabufLayout();
                const logical = s.logical.?;
                const fractional = s.scale % scale_unit != 0;
                const destination: ?Extent = if (fractional) logical else null;
                const buffer_scale: i32 = if (fractional) 1 else @intCast(s.scale / scale_unit);
                const points = try role.prepare(d.dma.?, offer, id, write, layout.extent, completion_fd, try client.wait.nowNs());
                errdefer d.conn.abandon(error.PartialPresent);
                const req = d.conn.requests();
                if (buffer_scale != s.buffer_scale) try s.surface.setBufferScale(req, buffer_scale);
                if (!std.meta.eql(s.dma_viewport_destination, destination)) {
                    const vp = s.viewport.?;
                    if (destination) |size| {
                        try vp.setDestination(req, @intCast(size.width), @intCast(size.height));
                    } else try vp.setDestination(req, -1, -1);
                }
                // XDG geometry is sticky after commit. This role owns all
                // attached bounds; a scale-only change preserves logical size.
                if (s.xdg_surface) |xs| {
                    if (!std.meta.eql(s.dma_window_geometry, @as(?Extent, logical)))
                        try xs.setWindowGeometry(req, 0, 0, @intCast(logical.width), @intCast(logical.height));
                }
                const cb = try s.surface.frame(req);
                try d.conn.setListener(cb, s, onFrame);
                s.callback = cb;
                try role.attach(d.conn, id, points);
                try s.surface.damageBuffer(req, 0, 0, @intCast(layout.extent.width), @intCast(layout.extent.height));
                try s.surface.commit(req);
                role.committed(id, write, points);
                s.buffer_scale = buffer_scale;
                s.dma_viewport_destination = destination;
                if (s.xdg_surface != null) s.dma_window_geometry = logical;
                s.last_layout = layout;
                s.presents += 1;
                s.dirty = false;
            }

            /// Explicitly unmap the current attachment. Release remains a
            /// separate obligation; an empty commit is not a release receipt.
            pub fn detachDmaBuf(s: *Surface) !void {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                try s.display.available();
                if (s.callback != null) return error.InvalidFrame;
                try (try s.dmaRole()).detach(s.display.conn);
            }

            /// Retire one import only after its exact release is signalled.
            pub fn destroyDmaBuf(s: *Surface, id: DmaBufId) !void {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const role = try s.dmaRole();
                try s.dmaRetirementAvailable();
                try role.destroyBuffer(s.display.conn, s.display.dma.?, id, try client.wait.nowNs());
            }

            /// Consume direct protocol ownership before destroying the role.
            pub fn retireDmaBuf(s: *Surface) !void {
                if (comptime !has_dmabuf) return error.BackendUnavailable;
                const role = try s.dmaRole();
                try s.dmaRetirementAvailable();
                const terminal = s.display.dma.?.terminal;
                if (s.callback != null and !terminal) return error.InvalidFrame;
                try role.retire(s.display.allocator, s.display.conn, terminal);
                s.dma = null;
                // Poisoned transport cannot dispatch the retained callback.
                if (terminal) s.callback = null;
            }

            /// Mark content dirty; caller decides when to attempt presentation.
            pub fn invalidate(s: *Surface) void {
                s.dirty = true;
            }

            /// Pure readiness query for a caller-owned event loop. Retiring
            /// stale idle mappings can make room for the next extent.
            pub fn canDraw(s: *const Surface) bool {
                const d = s.display;
                if (s.mode != .cpu or d.conn.failure() != null or d.driving or d.painting or s.closed or s.callback != null) return false;
                const logical = s.logical orelse return false;
                const layout = s.admit(logical, s.scale) catch return false;
                var available = d.limits.mapped_bytes - d.mapped_bytes;
                var slot = false;
                for (s.buffers[0..d.limits.buffers_per_surface]) |b| {
                    if (b.busy) continue;
                    slot = true;
                    if (b.memory) |memory| {
                        if (std.meta.eql(b.layout, layout)) return true;
                        available += memory.len;
                    }
                }
                return slot and layout.bytes <= available;
            }

            /// One synchronous writable borrow of an idle mapping. Paint failure
            /// publishes no attach/commit; the allocated buffer remains reusable.
            pub fn draw(
                s: *Surface,
                // zig-audit: acknowledge anytype
                // reason: Caller owns the concrete paint context and its lifetime for this synchronous borrow.
                context: anytype,
                // zig-audit: acknowledge anytype
                // reason: Concrete painter signature and error set are checked at its instantiation.
                comptime paint: anytype,
            ) !Draw {
                const d = s.display;
                try d.available();
                if (s.mode != .cpu) return error.RoleUnavailable;
                if (s.closed) return .closed;
                const logical = s.logical orelse return .not_configured;
                if (!s.dirty) return .clean;
                if (s.callback != null) return .frame_pending;
                const layout = try s.admit(logical, s.scale);

                var chosen: ?*Buffer = null;
                var empty: ?*Buffer = null;
                for (s.buffers[0..d.limits.buffers_per_surface]) |*b| {
                    if (b.busy) continue;
                    if (b.memory != null and !std.meta.eql(b.layout, layout)) {
                        b.retire(d) catch |err| {
                            d.conn.abandon(err);
                            return err;
                        };
                    }
                    if (b.memory == null) {
                        if (empty == null) empty = b;
                    } else if (chosen == null) chosen = b;
                }
                if (chosen == null) {
                    const b = empty orelse return .buffers_busy;
                    if (layout.bytes > d.limits.mapped_bytes - d.mapped_bytes) return .budget_busy;
                    try b.create(s, layout);
                    chosen = b;
                }
                const b = chosen.?;
                d.painting = true;
                const result = paint(context, Frame{
                    .logical = logical,
                    .scale = s.scale,
                    .layout = layout,
                    .pixels = std.mem.bytesAsSlice(u32, b.memory.?),
                });
                d.painting = false;
                try result;

                s.commit(b, logical, layout) catch |err| {
                    d.conn.abandon(err);
                    return err;
                };
                return .presented;
            }

            fn commit(s: *Surface, b: *Buffer, logical: Extent, layout: Layout) !void {
                const d = s.display;
                // No further draw after a partially admitted compound commit.
                const req = d.conn.requests();
                if (s.viewport) |vp| try vp.setDestination(req, @intCast(logical.width), @intCast(logical.height));
                const scale: i32 = if (s.viewport != null) 1 else @intCast(s.scale / scale_unit);
                if (scale != s.buffer_scale) {
                    try s.surface.setBufferScale(req, scale);
                    s.buffer_scale = scale;
                }
                if (s.xdg_surface) |xs| try xs.setWindowGeometry(req, 0, 0, @intCast(logical.width), @intCast(logical.height));
                const cb = try s.surface.frame(req);
                try d.conn.setListener(cb, s, onFrame);
                try s.surface.attach(req, b.object.?, 0, 0);
                try s.surface.damageBuffer(req, 0, 0, @intCast(layout.extent.width), @intCast(layout.extent.height));
                try s.surface.commit(req);
                s.callback = cb;
                b.busy = true;
                s.last_layout = layout;
                s.dirty = false;
                s.presents += 1;
            }

            /// Consumes the local surface even on wire failure; poison before
            /// any freed callback context can be invoked. No wait for busy buffers.
            pub fn destroy(s: *Surface) !void {
                const d = s.display;
                if (d.driving or d.painting) return error.Reentrant;
                if (s.popupChild() != null) return error.PopupChildLive;
                if (has_dmabuf and s.dma != null) return error.BuffersLive;
                if (comptime @hasDecl(client.Connection, "wsiPinned")) {
                    if (d.conn.wsiPinned(s.surface)) return error.SurfaceBorrowed;
                    if (d.conn.foreignActive()) return error.Reentrant;
                }
                defer {
                    for (&s.buffers) |*b| b.freeLocal(d);
                    d.surfaces[s.index] = null;
                    d.allocator.destroy(s);
                }
                if (d.activation) |state| {
                    if (state.token != null and (std.meta.eql(state.view.?.target, s.surface) or
                        (state.origin != null and std.meta.eql(state.origin.?.surface, s.surface))))
                    {
                        d.retireActivation(.cancelled) catch |err| {
                            d.conn.abandon(err);
                            return err;
                        };
                    }
                }
                if (comptime Input != void) try d.input.forget(d.conn, s.index);
                if (d.conn.failure() != null) return;
                s.retireWire() catch |err| {
                    d.conn.abandon(err);
                    return err;
                };
            }

            fn retireWire(s: *Surface) !void {
                const c = s.display.conn;
                const req = c.requests();
                if (s.callback) |cb| try c.retireCallback(cb);
                if (s.toplevel) |top| {
                    try c.clearListener(top);
                    try top.destroy(req);
                }
                if (s.popup) |popup| {
                    try c.clearListener(popup);
                    try popup.destroy(req);
                }
                if (s.xdg_surface) |xs| {
                    try c.clearListener(xs);
                    try xs.destroy(req);
                }
                if (s.layer) |layer| {
                    try c.clearListener(layer);
                    try layer.destroy(req);
                }
                if (s.fractional) |frac| {
                    try c.clearListener(frac);
                    try frac.destroy(req);
                }
                if (s.viewport) |vp| try vp.destroy(req);
                try c.clearListener(s.surface);
                try s.surface.destroy(req);
                for (&s.buffers) |*b| try b.retire(s.display);
            }
        };
    };
}
