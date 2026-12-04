//! Finite private independent-presentation experiment. Scheduling belongs to
//! Zoo. A shared GPU lane is serialized, but frame callbacks are per role.
const std = @import("std");
const render = @import("wattle_render");
const api = @import("window");
const Window = api.Window;
const gpu = @import("wattle_render_vulkan_frame");
const Scene = @import("scene.zig").Scene;
const reactor = @import("reactor");
const harness = @import("harness");

const initial: render.Extent = .{ .width = 720, .height = 520 };
const enlarged: render.Extent = .{ .width = 800, .height = 520 };
const reserve: render.Extent = .{ .width = 960, .height = 520 };
const dose = 128;
const reservation = 16 * 1024 * 1024;
const role_count = 3;
const epoch_frames = 120;
const Mode = enum { shared, separate };
const Fault = enum {
    none,
    present_oom,
    attach_surface,
    attach_queue,
    attach_semaphore_first,
    attach_semaphore_second,
    attach_fence,
    disconnect,
    cross_connection,

    fn attachError(self: Fault) ?error{ HostMemoryExhausted, QueueUnavailable, DeviceMemoryExhausted } {
        return switch (self) {
            .attach_surface, .attach_semaphore_first => error.HostMemoryExhausted,
            .attach_queue => error.QueueUnavailable,
            .attach_semaphore_second, .attach_fence => error.DeviceMemoryExhausted,
            else => null,
        };
    }
};

fn turn(display: *Window.Display, deadline: u64, control: bool) !bool {
    return switch (try reactor.turn(api, api, display, null, deadline, if (control) 0 else -1, false)) {
        .timeout => error.Deadline,
        .control => true,
        .progress, .interrupted => false,
    };
}

fn hold(display: *Window.Display) !void {
    const deadline = (try api.wait.nowNs()) + 15 * std.time.ns_per_s;
    while (!try turn(display, deadline, true)) {}
    if (try harness.readByte() != 'n') return error.Protocol;
}

fn extent(surface: *const Window.Surface) !render.Extent {
    const value = (try surface.wsiLayout()).extent;
    return .{ .width = value.width, .height = value.height };
}

fn drainFrame(surface: *Window.Surface) !void {
    const deadline = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
    while (surface.callback != null) {
        if (surface.closed) return error.SurfaceClosed;
        if (try turn(surface.display, deadline, false)) return error.Protocol;
    }
}

fn expectExtent(surface: *Window.Surface, size: render.Extent) !void {
    const deadline = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
    while (surface.logical == null or !std.meta.eql(try extent(surface), size)) {
        if (try turn(surface.display, deadline, false)) return error.Protocol;
    }
}

const Role = struct {
    surface: *Window.Surface,
    lease: Window.Surface.WsiLease,
    scene: *Scene,
    target: gpu.TargetId,
    presentation: gpu.PresentationId,
    seed: u32,
    iteration: u32 = 0,
    detached: bool = false,

    fn abi(lease: Window.Surface.WsiLease) gpu.WaylandSurface {
        return .{
            // zig-audit: acknowledge ptr_cast
            // reason: The exact pinned C display has the Vulkan-declared opaque ABI.
            .display = @ptrCast(lease.handles.display),
            // zig-audit: acknowledge ptr_cast
            // reason: The exact pinned C surface has the Vulkan-declared opaque ABI.
            .surface = @ptrCast(lease.handles.surface),
            .limits = .{ .max_images = 4, .max_live_payload_bytes = reservation },
        };
    }

    fn create(allocator: std.mem.Allocator, display: *Window.Display, scene_slot: *?Scene, mode: Mode, index: usize, size: render.Extent, reuse: ?gpu.TargetId, duplicate: ?gpu.WaylandSurface, fault: Fault) !Role {
        try harness.record("CREATE {{\"role\":{d}}}\n", .{index});
        try hold(display);
        const app_ids = [_][:0]const u8{ "wattle-multi-primary", "wattle-multi-occasional", "wattle-multi-idle" };
        const surface = try Window.Surface.createWsi(display, .{ .width = size.width, .height = size.height }, .{
            .toplevel = .{ .title = app_ids[index], .app_id = app_ids[index] },
        });
        errdefer surface.destroy() catch |err| std.debug.panic("role rollback: {t}", .{err});
        const deadline = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
        while (surface.logical == null) if (try turn(display, deadline, false)) return error.Protocol;
        const first_size = try extent(surface);
        const lease = try surface.acquireWsi();
        errdefer surface.releaseWsi(lease) catch |err| std.debug.panic("pin rollback: {t}", .{err});
        const handles = abi(lease);
        const new_scene = scene_slot.* == null;
        var target: gpu.TargetId = undefined;
        var presentation: gpu.PresentationId = undefined;
        if (new_scene) {
            const foreign = try surface.beginWsiTurn(lease);
            const constructed = if (mode == .shared)
                Scene.initWsiTargets(allocator, reserve, dose, role_count, handles, role_count * reservation)
            else
                Scene.initWsi(allocator, first_size, dose, handles);
            const progress = surface.endWsiTurn(lease, foreign);
            scene_slot.* = try constructed;
            errdefer {
                const retirement = surface.beginWsiRetirement(lease) catch |err| std.debug.panic("constructor retirement admission: {t}", .{err});
                scene_slot.*.?.deinit();
                scene_slot.* = null;
                if (surface.endWsiTurn(lease, retirement)) |result| {
                    switch (result) {
                        .idle, .transferred, .blocked, .interrupted => {},
                    }
                } else |err| std.debug.print("constructor rollback transport: {t}\n", .{err});
            }
            switch (try progress) {
                .idle, .transferred, .blocked, .interrupted => {},
            }
            const owner = scene_slot.*.?.renderer;
            target = owner.currentTarget();
            presentation = owner.currentPresentation() orelse return error.MissingPresentation;
            try owner.resize(first_size);
        } else {
            const owner = scene_slot.*.?.renderer;
            target = reuse orelse try owner.createTarget(first_size);
            errdefer if (reuse == null) owner.destroyTarget(target) catch |err| std.debug.panic("target rollback: {t}", .{err});
            const before = try owner.presentationUsage();
            const foreign = try surface.beginWsiTurn(lease);
            const bound = attachChecked(owner, target, handles, duplicate, before.limit_bytes, fault);
            const progress = surface.endWsiTurn(lease, foreign);
            presentation = try bound;
            errdefer {
                const retirement = surface.beginWsiRetirement(lease) catch |err| std.debug.panic("binding rollback admission: {t}", .{err});
                owner.detachWsi(presentation) catch |err| std.debug.panic("binding rollback: {t}", .{err});
                if (surface.endWsiTurn(lease, retirement)) |result| {
                    switch (result) {
                        .idle, .transferred, .blocked, .interrupted => {},
                    }
                } else |err| std.debug.print("binding rollback transport: {t}\n", .{err});
            }
            switch (try progress) {
                .idle, .transferred, .blocked, .interrupted => {},
            }
            const after = try owner.presentationUsage();
            if (after.count != before.count + 1 or after.reserved_bytes != before.reserved_bytes + reservation)
                return error.OwnerAccounting;
            if (owner.destroyTarget(target)) |_| return error.BoundTargetDestroyed else |err| if (err != error.PresentationBound) return err;
            if (owner.presentSurface(presentation)) |_| return error.ParkedPresentationAdmitted else |err| if (err != error.PresentationNotSelected) return err;
            if (owner.recoverSurface(presentation)) |_| return error.ParkedRecoveryAdmitted else |err| if (err != error.PresentationNotSelected) return err;
            var wrong = presentation;
            wrong.target.owner_identity +%= 1;
            if (owner.presentationInfo(wrong)) |_| return error.ForeignOwnerAccepted else |err| if (err != error.WrongOwner) return err;
        }
        return .{
            .surface = surface,
            .lease = lease,
            .scene = &scene_slot.*.?,
            .target = target,
            .presentation = presentation,
            .seed = @as(u32, @intCast(index)) * 97 + 7,
        };
    }

    fn attachChecked(owner: *gpu.Renderer, target: gpu.TargetId, handles: gpu.WaylandSurface, duplicate: ?gpu.WaylandSurface, limit: u64, fault: Fault) !gpu.PresentationId {
        var too_large = handles;
        too_large.limits.max_live_payload_bytes = limit;
        if (owner.attachWsi(target, too_large)) |unexpected| {
            try owner.detachWsi(unexpected);
            return error.BudgetAdmitted;
        } else |err| if (err != error.SwapchainBudget) return err;
        if (duplicate) |other| {
            if (owner.attachWsi(target, other)) |unexpected| {
                try owner.detachWsi(unexpected);
                return error.DuplicateProxyAdmitted;
            } else |err| if (err != error.PresentationBound) return err;
        }
        if (fault.attachError()) |expected| {
            const before = try owner.presentationUsage();
            const selected = owner.currentTarget();
            const target_info = try owner.targetInfo(target);
            const previous = owner.currentPresentation() orelse return error.MissingPresentation;
            const previous_info = try owner.presentationInfo(previous);
            const allocation_info = owner.info();
            if (owner.attachWsi(target, handles)) |unexpected| {
                try owner.detachWsi(unexpected);
                return error.ExpectedFault;
            } else |err| if (err != expected) return err;
            if (!std.meta.eql(before, try owner.presentationUsage()) or
                !std.meta.eql(selected, owner.currentTarget()) or
                !std.meta.eql(target_info, try owner.targetInfo(target)) or
                !std.meta.eql(previous_info, try owner.presentationInfo(previous)) or
                !std.meta.eql(allocation_info, owner.info())) return error.AttachmentRollback;
            try harness.record("ATTACH_RECOVER {{\"fault\":\"{s}\",\"reserved_bytes\":{d}}}\n", .{ @tagName(fault), before.reserved_bytes });
        }
        const binding = try owner.attachWsi(target, handles);
        errdefer owner.detachWsi(binding) catch |err| std.debug.panic("attachment rollback: {t}", .{err});
        if (owner.attachWsi(target, handles)) |_| return error.DuplicateBinding else |err| if (err != error.PresentationBound) return err;
        return binding;
    }

    fn presentExact(self: *Role, neighbour: ?gpu.PresentationId) !gpu.PresentOutcome {
        const owner = self.scene.renderer;
        const other = neighbour orelse return owner.presentSurface(self.presentation);
        const preserved = try owner.presentationInfo(other);
        if (owner.presentSurface(self.presentation)) |_| return error.ExpectedFault else |err| if (err != error.HostMemoryExhausted) return err;
        if (owner.selectTarget(other.target)) |_| return error.PendingSelectionAdmitted else |err| if (err != error.GpuBusy) return err;
        if (owner.detachWsi(other)) |_| return error.PendingDetachAdmitted else |err| if (err != error.GpuBusy) return err;
        if (owner.recoverSurface(other)) |_| return error.WrongRecoveryAdmitted else |err| if (err != error.PresentationNotSelected) return err;
        if (try owner.recoverSurface(self.presentation) != null) return error.UnexpectedEnqueue;
        if (try owner.recoverSurface(self.presentation) != null) return error.DuplicateReceipt;
        if (!std.meta.eql(preserved, try owner.presentationInfo(other))) return error.NeighbourMutation;
        try harness.record("RECOVER {{\"binding\":{d},\"neighbour\":{d}}}\n", .{ self.presentation.serial, other.serial });
        return owner.presentSurface(self.presentation);
    }

    fn draw(self: *Role, iteration: u32) !void {
        return self.drawWithFault(iteration, null);
    }

    fn drawWithFault(self: *Role, iteration: u32, neighbour: ?gpu.PresentationId) !void {
        try drainFrame(self.surface);
        const owner = self.scene.renderer;
        try owner.selectTarget(self.target);
        const size = try extent(self.surface);
        if (!std.meta.eql(owner.extent(), size)) try owner.resize(size);
        try self.scene.draw({}, self.seed, iteration, dose);
        try self.scene.finish();
        const frame = try self.surface.prepareWsi(self.lease, .{ .width = size.width, .height = size.height });
        const foreign = try self.surface.beginWsiTurn(self.lease);
        const presented = self.presentExact(neighbour);
        switch (try self.surface.endWsiTurn(self.lease, foreign)) {
            .idle, .transferred, .blocked, .interrupted => {},
        }
        const info = switch (try presented) {
            .accepted => |accepted| accepted,
            .rejected => {
                try self.surface.abandonWsi(self.lease, frame);
                return error.PresentationRejected;
            },
        };
        if (!std.meta.eql(info.presentation, self.presentation) or !std.meta.eql(info.extent, size)) return error.PresentationIdentity;
        try self.surface.presentedWsi(self.lease, frame);
        self.iteration = iteration;
    }

    fn map(self: *Role, size: render.Extent, iteration: u32) !void {
        try self.draw(iteration);
        try drainFrame(self.surface);
        try expectExtent(self.surface, size);
        const info = try self.scene.renderer.targetInfo(self.target);
        if (!std.meta.eql(info.extent, size)) {
            try self.draw(iteration);
            try drainFrame(self.surface);
        }
    }

    fn snapshot(self: *Role, allocator: std.mem.Allocator, index: usize, stage: u32) !void {
        try drainFrame(self.surface);
        const owner = self.scene.renderer;
        try owner.selectTarget(self.target);
        const size = owner.extent();
        const bytes = try allocator.alloc(u8, @as(usize, size.width) * size.height * 4);
        defer allocator.free(bytes);
        try self.scene.capture(try render.Target.init(bytes, .{ .width_px = size.width, .height_px = size.height, .stride_bytes = size.width * 4, .max_bytes = bytes.len }));
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
        const info = try owner.presentationInfo(self.presentation);
        try harness.record("ROLE {{\"stage\":{d},\"role\":{d},\"width\":{d},\"height\":{d},\"iteration\":{d},\"seed\":{d},\"frames\":{d},\"presents\":{d},\"target_slot\":{d},\"target_generation\":{d},\"binding\":{d},\"swapchain_generation\":{d},\"logical_bytes\":{d},\"sha256\":\"{s}\"}}\n", .{
            stage,            index,                  size.width,               size.height,     self.iteration,     self.seed,                        self.surface.frames, self.surface.presents,
            self.target.slot, self.target.generation, self.presentation.serial, info.generation, info.payload_bytes, std.fmt.bytesToHex(hash, .lower),
        });
    }

    // Only the slot owns the role. A successful detach consumes that
    // binding even if the following flush fails. A successful unpin
    // consumes the remaining borrow; Surface.destroy then consumes the
    // local allocation even on wire failure. No later cleanup retries a
    // consumed identity. Outstanding callbacks are retired by releaseWsi.
    fn retire(slot: *?Role) !void {
        const self = if (slot.*) |*role| role else return;
        const owner = self.scene.renderer;
        const display = self.surface.display;
        if (!self.detached) {
            const foreign = try self.surface.beginWsiRetirement(self.lease);
            const detached = owner.detachWsi(self.presentation);
            const progress = self.surface.endWsiTurn(self.lease, foreign);
            try detached;
            self.detached = true;
            if (owner.presentationInfo(self.presentation)) |_| return error.StaleBindingAccepted else |err| if (err != error.StalePresentation) return err;
            if (owner.detachWsi(self.presentation)) |_| return error.StaleBindingAccepted else |err| if (err != error.StalePresentation) return err;
            if (progress) |result| {
                switch (result) {
                    .idle, .transferred, .blocked, .interrupted => {},
                }
            } else |err| {
                if (display.conn.failure() == null) return err;
                std.debug.print("WSI_ROLE_RETIRE transport {t}\n", .{err});
            }
        }
        try self.surface.releaseWsi(self.lease);
        const surface = self.surface;
        slot.* = null;
        // CPU-only window graph: after exclusive unpin, no pre-admission
        // refusal remains. Wire errors still consume this local surface.
        try surface.destroy();
    }

    fn disconnect(self: *Role) !void {
        const owner = self.scene.renderer;
        try owner.selectTarget(self.target);
        try self.scene.draw({}, self.seed, 1, dose);
        try self.scene.finish();
        const size = try extent(self.surface);
        const frame = try self.surface.prepareWsi(self.lease, .{ .width = size.width, .height = size.height });
        const foreign = try self.surface.beginWsiTurn(self.lease);
        const presented = owner.presentSurface(self.presentation);
        const progress = self.surface.endWsiTurn(self.lease, foreign);
        const outcome = try presented;
        if (outcome != .rejected or outcome.rejected.reason != .surface_lost or
            !std.meta.eql(outcome.rejected.presentation, self.presentation)) return error.ExpectedSurfaceLoss;
        if (progress) |_| return error.ExpectedConnectionLoss else |err| {
            if (self.surface.display.conn.failure() == null) return err;
        }
        if (try owner.recoverSurface(self.presentation) != null) return error.DuplicateReceipt;
        if (owner.presentSurface(self.presentation)) |_| return error.LostSurfaceAdmitted else |err| if (err != error.SurfaceLost) return err;
        try self.surface.abandonWsi(self.lease, frame);
        try harness.record("DISCONNECT {{\"binding\":{d},\"surface_lost\":true}}\n", .{self.presentation.serial});
    }
};

fn report(allocator: std.mem.Allocator, display: *Window.Display, roles: *[role_count]?Role, scenes: *[role_count]?Scene, stage: u32) !void {
    for (roles) |*slot| if (slot.*) |*role| try drainFrame(role.surface);
    var owners: u32 = 0;
    var targets: u32 = 0;
    var bindings: u32 = 0;
    var explicit_bytes: u64 = 0;
    var reserved: u64 = 0;
    var payload: u64 = 0;
    for (scenes) |*slot| if (slot.*) |*scene| {
        owners += 1;
        const info = scene.renderer.info();
        const usage = try scene.renderer.presentationUsage();
        targets += info.target_count;
        bindings += usage.count;
        explicit_bytes += info.image_bytes + info.transfer_bytes + info.texture_bytes;
        reserved += usage.reserved_bytes;
        payload += usage.payload_bytes;
    };
    if (bindings != role_count or targets != role_count or display.mapped_bytes != 0) return error.OwnerAccounting;
    try harness.record("STAGE {{\"stage\":{d},\"owners\":{d},\"targets\":{d},\"bindings\":{d},\"explicit_bytes\":{d},\"reserved_bytes\":{d},\"logical_bytes\":{d}}}\n", .{
        stage, owners, targets, bindings, explicit_bytes, reserved, payload,
    });
    try hold(display);
    for (roles, 0..) |*slot, index| if (slot.*) |*role| try role.snapshot(allocator, index, stage);
    try hold(display);
}

fn epoch(roles: *[role_count]?Role, start: usize, fault: bool) !void {
    const wall = try harness.clock(.MONOTONIC);
    const cpu = try harness.clock(.PROCESS_CPUTIME_ID);
    var overlapping_callbacks: u32 = 0;
    for (start..start + epoch_frames) |i| {
        try roles[0].?.draw(@intCast(i));
        if (i % 8 == 0) {
            const neighbour: ?gpu.PresentationId = if (fault and i == 8) roles[0].?.presentation else null;
            try roles[1].?.drawWithFault(@intCast(i), neighbour);
            if (roles[0].?.surface.callback != null and roles[1].?.surface.callback != null) overlapping_callbacks += 1;
        }
    }
    try drainFrame(roles[0].?.surface);
    try drainFrame(roles[1].?.surface);
    try harness.record("EPOCH {{\"start\":{d},\"primary\":{d},\"occasional\":{d},\"overlapping_callbacks\":{d},\"wall_ns\":{d},\"cpu_ns\":{d}}}\n", .{
        start, epoch_frames, epoch_frames / 8, overlapping_callbacks, (try harness.clock(.MONOTONIC)) - wall, (try harness.clock(.PROCESS_CPUTIME_ID)) - cpu,
    });
}

fn execute(init: std.process.Init, domain: *api.Domain, display: *Window.Display, mode: Mode, fault: Fault) !void {
    const allocator = init.gpa;
    var scenes: [role_count]?Scene = @splat(null);
    var roles: [role_count]?Role = @splat(null);
    defer {
        // All active GPU obligations have retired in ordinary success.
        // On failure keep the diagnostic process isolated from the desktop.
        for (&roles) |*slot| Role.retire(slot) catch |err| std.debug.panic("role retirement: {t}", .{err});
        for (&scenes) |*slot| if (slot.*) |*scene| {
            scene.deinit();
            slot.* = null;
        };
    }
    for (0..role_count) |i| {
        const duplicate = if (mode == .shared and i != 0) Role.abi(roles[0].?.lease) else null;
        roles[i] = try Role.create(allocator, display, &scenes[if (mode == .shared) 0 else i], mode, i, initial, null, duplicate, if (i == 1) fault else .none);
        try roles[i].?.map(initial, 0);
        if (i == 0 and fault == .cross_connection) try crossConnection(init, domain, &roles[0].?);
    }
    try report(allocator, display, &roles, &scenes, 0);
    if (fault == .disconnect) {
        try roles[0].?.draw(1);
        if (roles[0].?.surface.callback == null) return error.ExpectedPendingNeighbour;
        try roles[1].?.disconnect();
        if (roles[0].?.surface.callback == null) return error.ExpectedPendingNeighbour;
        try harness.record("PENDING_NEIGHBOUR {{\"binding\":{d},\"presents\":{d},\"frames\":{d}}}\n", .{
            roles[0].?.presentation.serial, roles[0].?.surface.presents, roles[0].?.surface.frames,
        });
        const owner = scenes[0].?.renderer;
        for (&roles) |*slot| try Role.retire(slot);
        const usage = try owner.presentationUsage();
        if (usage.count != 0 or usage.reserved_bytes != 0 or usage.payload_bytes != 0) return error.OwnerAccounting;
        try harness.record("RETIRED {{\"bindings\":{d},\"reserved_bytes\":{d}}}\n", .{ usage.count, usage.reserved_bytes });
        return;
    }

    // Only the due role's callback gates its next update. Never redraw
    // the idle role and never wait for every surface on every iteration.
    try epoch(&roles, 1, fault == .present_oom);
    try report(allocator, display, &roles, &scenes, 1);

    // The controller changes only the occasional output before this hold
    // ends; real configure updates must be consumed before resize.
    try expectExtent(roles[1].?.surface, enlarged);
    const primary = try roles[0].?.scene.renderer.presentationInfo(roles[0].?.presentation);
    const idle = try roles[2].?.scene.renderer.presentationInfo(roles[2].?.presentation);
    try roles[1].?.draw(epoch_frames + 1);
    if (!std.meta.eql(primary, try roles[0].?.scene.renderer.presentationInfo(roles[0].?.presentation)) or
        !std.meta.eql(idle, try roles[2].?.scene.renderer.presentationInfo(roles[2].?.presentation))) return error.NeighbourMutation;
    try report(allocator, display, &roles, &scenes, 2);

    const retired = roles[1].?.presentation;
    const old_target = roles[1].?.target;
    const owner = roles[1].?.scene.renderer;
    const retained = try owner.targetInfo(old_target);
    const prior_usage = try owner.presentationUsage();
    try Role.retire(&roles[1]);
    if (mode == .shared) {
        try owner.selectTarget(roles[0].?.target);
        const after = try owner.presentationUsage();
        if (after.count + 1 != prior_usage.count or after.reserved_bytes + reservation != prior_usage.reserved_bytes or
            !std.meta.eql(retained, try owner.targetInfo(old_target))) return error.DetachMutation;
    } else {
        scenes[1].?.deinit();
        scenes[1] = null;
    }
    roles[1] = try Role.create(allocator, display, &scenes[if (mode == .shared) 0 else 1], mode, 1, enlarged, if (mode == .shared) old_target else null, if (mode == .shared) Role.abi(roles[0].?.lease) else null, .none);
    if (mode == .shared) {
        if (!std.meta.eql(old_target, roles[1].?.target) or retired.serial == roles[1].?.presentation.serial) return error.GenerationReuse;
        if (!std.meta.eql(retained, try owner.targetInfo(old_target))) return error.DetachMutation;
        if (owner.presentationInfo(retired)) |_| return error.StaleBindingAccepted else |err| if (err != error.StalePresentation) return err;
    }
    try roles[1].?.map(enlarged, epoch_frames + 2);
    try epoch(&roles, epoch_frames + 1, false);
    try report(allocator, display, &roles, &scenes, 3);
    if (mode == .shared) {
        try owner.selectTarget(roles[0].?.target);
        for (1..role_count) |index| {
            const target = roles[index].?.target;
            try Role.retire(&roles[index]);
            try owner.destroyTarget(target);
            if (owner.targetInfo(target)) |_| return error.StaleTargetAccepted else |err| if (err != error.StaleTarget) return err;
        }
        const usage = try owner.presentationUsage();
        if (usage.count != 1 or usage.reserved_bytes != reservation or owner.info().target_count != 1) return error.OwnerAccounting;
    }
}

fn crossConnection(init: std.process.Init, domain: *api.Domain, primary: *Role) !void {
    const other = try Window.Display.open(init.gpa, domain, init.environ_map, .{
        .surfaces = 1,
        .buffers_per_surface = 1,
        .max_side = 4096,
        .max_buffer_bytes = 64 * 1024 * 1024,
        .mapped_bytes = 64 * 1024 * 1024,
    });
    defer other.destroy() catch |err| std.debug.panic("other connection retirement: {t}", .{err});
    const deadline = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
    while (!other.ready()) if (try turn(other, deadline, false)) return error.Protocol;
    const surface = try Window.Surface.createWsi(other, .{ .width = 640, .height = 480 }, .{
        .toplevel = .{ .title = "Refused connection", .app_id = "wattle-refused-connection" },
    });
    defer surface.destroy() catch |err| std.debug.panic("other role retirement: {t}", .{err});
    const lease = try surface.acquireWsi();
    defer surface.releaseWsi(lease) catch |err| std.debug.panic("other pin retirement: {t}", .{err});
    const owner = primary.scene.renderer;
    const target = try owner.createTarget(.{ .width = 640, .height = 480 });
    defer owner.destroyTarget(target) catch |err| std.debug.panic("refused target retirement: {t}", .{err});
    const before = try owner.presentationUsage();
    const foreign = try surface.beginWsiTurn(lease);
    const bound = owner.attachWsi(target, Role.abi(lease));
    if (bound) |unexpected| owner.detachWsi(unexpected) catch |err| std.debug.panic("foreign refusal rollback: {t}", .{err}) else |_| {}
    const progress = surface.endWsiTurn(lease, foreign);
    if (bound) |_| return error.ForeignConnectionAdmitted else |err| if (err != error.PresentationConnection) return err;
    switch (try progress) {
        .idle, .transferred, .blocked, .interrupted => {},
    }
    if (!std.meta.eql(before, try owner.presentationUsage())) return error.AttachmentRollback;
    try harness.record("CROSS_CONNECTION {{\"bindings\":{d}}}\n", .{before.count});
}

/// Private finite multi-output experiment, never an installed desktop client.
pub fn main(init: std.process.Init) !void {
    try @import("private_fixture").requirePrivate(init.environ_map);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 3) return error.InvalidOptions;
    const mode = std.meta.stringToEnum(Mode, args[1]) orelse return error.InvalidOptions;
    const fault: Fault = if (args.len == 3) std.meta.stringToEnum(Fault, args[2]) orelse return error.InvalidOptions else .none;
    if (fault != .none and mode != .shared) return error.InvalidOptions;
    var domain = api.Domain.init(2);
    defer domain.deinit() catch |err| std.debug.panic("domain retirement: {t}", .{err});
    const display = try Window.Display.open(init.gpa, &domain, init.environ_map, .{
        .surfaces = role_count,
        .buffers_per_surface = 1,
        .max_side = 4096,
        .max_buffer_bytes = 64 * 1024 * 1024,
        .mapped_bytes = 64 * 1024 * 1024,
    });
    defer display.destroy() catch |err| std.debug.panic("display retirement: {t}", .{err});
    const deadline = (try api.wait.nowNs()) + 5 * std.time.ns_per_s;
    while (!display.ready()) if (try turn(display, deadline, false)) return error.Protocol;
    try execute(init, &domain, display, mode, fault);
    const stats = try display.owner.leaseStats();
    if (stats.prepared != stats.completed + stats.cancelled or display.mapped_bytes != 0) return error.RetirementAccounting;
    try harness.record("PASS {{\"prepared\":{d},\"completed\":{d},\"cancelled\":{d}}}\n", .{ stats.prepared, stats.completed, stats.cancelled });
}
