//! Finite private WSI qualification using the real Zoo rendering path.
const std = @import("std");
const render = @import("wattle_render");
const api = @import("window");
const Window = api.Window;
const Scene = @import("scene.zig").Scene;
const gpu = @import("wattle_render_vulkan_frame");
const reactor = @import("reactor");
const harness = @import("harness");
const live_profile = @import("live_profile.zig");

const wait_ns = 5 * std.time.ns_per_s;
const frame_count = 12;
const seed = 7;
const dose = 128;

// The canary, not the renderer, decides whether to retry an injected
// transient refusal. Normal runs do not silently retry presentation.
const Fault = enum {
    none,
    acquire_timeout,
    acquire_out_of_date,
    submit_oom,
    present_oom,
    present_wait_timeout,
    cancellation_wait_timeout,
    cancellation_submit_oom,
    release_unknown,
    disconnect_present,
    budget_refusal,
    count_overrun,

    fn expected(self: Fault) error{ GpuTimeout, SwapchainOutOfDate, DeviceMemoryExhausted, HostMemoryExhausted, UnexpectedFault } {
        return switch (self) {
            .acquire_timeout, .present_wait_timeout => error.GpuTimeout,
            .acquire_out_of_date => error.SwapchainOutOfDate,
            .submit_oom => error.DeviceMemoryExhausted,
            .present_oom, .cancellation_wait_timeout, .cancellation_submit_oom, .release_unknown => error.HostMemoryExhausted,
            .none, .disconnect_present, .budget_refusal, .count_overrun => error.UnexpectedFault,
        };
    }

    fn ownsImage(self: Fault) bool {
        return switch (self) {
            .none, .acquire_timeout, .acquire_out_of_date, .disconnect_present, .budget_refusal, .count_overrun => false,
            else => true,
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

fn refuseCpu(_: void, _: Window.Frame) !void {
    return error.UnexpectedCpuPaint;
}

fn currentExtent(surface: *const Window.Surface) !render.Extent {
    const physical = (try surface.wsiLayout()).extent;
    return .{ .width = physical.width, .height = physical.height };
}

fn presentWithFault(scene: *Scene, fault: Fault) !gpu.PresentOutcome {
    const owner = scene.renderer;
    if (owner.presentWsi()) |_| return error.ExpectedInjectedRefusal else |err| {
        if (err != fault.expected()) return err;
    }
    if (fault.ownsImage()) {
        if (owner.resize(owner.extent())) |_| return error.PendingWsiMutation else |err| if (err != error.GpuBusy) return err;
        if (owner.begin(null)) |_| return error.PendingWsiMutation else |err| if (err != error.GpuBusy) return err;
    }
    if (fault == .cancellation_wait_timeout or fault == .cancellation_submit_oom) {
        const expected = if (fault == .cancellation_wait_timeout) error.GpuTimeout else error.HostMemoryExhausted;
        if (owner.recoverWsi()) |_| return error.ExpectedInjectedRefusal else |err| if (err != expected) return err;
        if (owner.resize(owner.extent())) |_| return error.PendingWsiMutation else |err| if (err != error.GpuBusy) return err;
    }
    if (fault == .release_unknown) {
        if (owner.recoverWsi()) |_| return error.ExpectedInjectedRefusal else |err| if (err != error.VulkanFailure) return err;
        // All use of the old chain has retired. It must not be released
        // twice or retained as a usable swapchain.
        try owner.resize(owner.extent());
    }
    const recovered = try owner.recoverWsi();
    if ((recovered != null) != (fault == .present_wait_timeout)) return error.RecoveryAccounting;
    if (try owner.recoverWsi() != null) return error.DuplicatePresentationReceipt;
    try harness.record("RECOVER {{\"fault\":\"{s}\",\"enqueued\":{}}}\n", .{ @tagName(fault), recovered != null });
    // The original frame callback request belongs to this same logical
    // attempt. A cancelled image never commits a second callback.
    const outcome = recovered orelse try owner.presentWsi();
    if (outcome != .accepted) return error.UnexpectedRejectedPresent;
    return outcome;
}

fn execute(init: std.process.Init, display: *Window.Display, surface: *Window.Surface, fault: Fault, profile_dose: ?u32) !void {
    const old = try surface.acquireWsi();
    try surface.releaseWsi(old);
    const lease = try surface.acquireWsi();
    defer surface.releaseWsi(lease) catch |err| std.debug.panic("wsi lifetime retirement: {t}", .{err});
    if (surface.releaseWsi(old)) |_| return error.StaleLeaseAccepted else |err| if (err != error.StaleWsiLease) return err;
    if (surface.acquireWsi()) |_| return error.DuplicateLease else |err| if (err != error.RoleUnavailable) return err;
    const handles = lease.handles;
    // The window adapter has checked exact live C objects. Vulkan's
    // translated C header declares the same opaque ABI types.
    const wayland: gpu.WaylandSurface = .{
        // zig-audit: acknowledge ptr_cast
        // reason: Borrow the identical wl_display C ABI object.
        .display = @ptrCast(handles.display),
        // zig-audit: acknowledge ptr_cast
        // reason: Borrow the identical wl_surface C ABI object.
        .surface = @ptrCast(handles.surface),
        .limits = .{ .max_images = 4, .max_live_payload_bytes = if (fault == .budget_refusal) 8 * 1024 * 1024 else 32 * 1024 * 1024 },
    };
    const initial_extent = try currentExtent(surface);
    const create_turn = try surface.beginWsiTurn(lease);
    if (display.interest()) |_| return error.ConcurrentReadAdmitted else |err| if (err != error.Reentrant) return err;
    if (surface.releaseWsi(lease)) |_| return error.ConcurrentReleaseAdmitted else |err| if (err != error.Reentrant) return err;
    const workload_dose = profile_dose orelse dose;
    const constructed = Scene.initWsi(init.gpa, initial_extent, workload_dose, wayland);
    const create_progress = surface.endWsiTurn(lease, create_turn);
    var scene = try constructed;
    defer {
        const retire_turn = surface.beginWsiRetirement(lease) catch |err| std.debug.panic("foreign retirement admission: {t}", .{err});
        scene.deinit();
        if (surface.endWsiTurn(lease, retire_turn)) |progress| {
            switch (progress) {
                .idle, .transferred, .blocked, .interrupted => {},
            }
        } else |err| switch (err) {
            error.ConnectionFailed, error.LibwaylandError => {
                // Exact turn is consumed; the failed connection still
                // owns the C objects until role and display retirement.
                std.debug.print("WSI retirement transport: {t}\n", .{err});
            },
            else => std.debug.panic("foreign retirement: {t}", .{err}),
        }
    }
    switch (try create_progress) {
        .idle, .transferred, .blocked, .interrupted => {},
    }
    if (surface.endWsiTurn(lease, create_turn)) |_| return error.StaleForeignTurnAccepted else |err| if (err != error.StaleForeignTurn) return err;
    if (surface.canDraw()) return error.CpuPresentationAdmitted;
    if (surface.draw({}, refuseCpu)) |_| return error.CpuPresentationAdmitted else |err| if (err != error.RoleUnavailable) return err;
    if (surface.destroy()) |_| return error.SurfaceLifetimeUnpinned else |err| if (err != error.SurfaceBorrowed) return err;
    if (surface.surface.destroy(display.conn.requests())) |_| return error.ProxyLifetimeUnpinned else |err| if (err != error.InvalidObject) return err;
    if (display.owner.close()) |_| return error.DisplayLifetimeUnpinned else |err| if (err != error.ForeignSurfacesLive) return err;

    var previous_frame: ?Window.Surface.WsiFrame = null;
    var profile: live_profile.Profile = .{};
    const rounds: usize = if (profile_dose != null) live_profile.total_frames else frame_count;
    for (0..rounds) |index| {
        const extent = try currentExtent(surface);
        if (profile_dose != null and index == live_profile.warmup_frames) {
            const admission = try scene.renderer.swapchainInfo();
            const info = scene.renderer.info();
            try harness.record("WARM {{\"width\":{d},\"height\":{d},\"frames\":{d},\"mapped_bytes\":{d},\"explicit_bytes\":{d},\"logical_bytes\":{d},\"reservation_bytes\":{d}}}\n", .{ extent.width, extent.height, surface.frames, display.mapped_bytes, info.image_bytes + info.transfer_bytes + info.texture_bytes, admission.payload_bytes, admission.peak_reserved_payload_bytes });
            try hold(display);
            try profile.begin(extent);
        }
        if (profile_dose != null and index == live_profile.warmup_frames + live_profile.measured_frames) {
            try profile.finish();
            try hold(display);
        }
        const measuring = profile_dose != null and index >= live_profile.warmup_frames and index < live_profile.warmup_frames + live_profile.measured_frames;
        if (measuring and !std.meta.eql(scene.renderer.extent(), extent)) return error.ProfileExtentOrCount;
        if (!std.meta.eql(scene.renderer.extent(), extent)) try scene.renderer.resize(extent);
        const start = if (measuring) try harness.clock(.MONOTONIC) else 0;
        try scene.draw({}, seed, @intCast(index), workload_dose);
        try scene.finish();
        const drawn = if (measuring) try harness.clock(.MONOTONIC) else 0;
        const frame = try surface.prepareWsi(lease, .{ .width = extent.width, .height = extent.height });
        if (previous_frame) |stale| {
            if (surface.presentedWsi(lease, stale)) |_| return error.StaleFrameAccepted else |err| if (err != error.StaleWsiFrame) return err;
            if (surface.abandonWsi(lease, stale)) |_| return error.StaleFrameAccepted else |err| if (err != error.StaleWsiFrame) return err;
        }
        previous_frame = frame;
        const present_turn = try surface.beginWsiTurn(lease);
        const before_admission = try scene.renderer.swapchainInfo();
        const presented = if (index == 0 and fault != .none and fault != .disconnect_present and fault != .budget_refusal and fault != .count_overrun) presentWithFault(&scene, fault) else scene.renderer.presentWsi();
        const foreign_progress = surface.endWsiTurn(lease, present_turn);
        if (fault == .disconnect_present and index == 1) {
            const result = if (presented) |outcome| switch (outcome) {
                .accepted => "accepted",
                .rejected => |receipt| @tagName(receipt.reason),
            } else |err| @errorName(err);
            // Observe the real disconnect, not a synthetic Vulkan error.
            const transport = if (foreign_progress) |_| "flushed" else |err| @errorName(err);
            try harness.record("DISCONNECT {{\"present\":\"{s}\",\"transport\":\"{s}\"}}\n", .{ result, transport });
            const outcome = try presented;
            if (outcome != .rejected or outcome.rejected.reason != .surface_lost) return error.ExpectedSurfaceLostReceipt;
            // The enqueue already retired. No new GPU work is admitted
            // for the lost presentation surface, and no duplicate receipt.
            if (try scene.renderer.recoverWsi() != null) return error.DuplicatePresentationReceipt;
            if (scene.renderer.presentWsi()) |_| return error.LostSurfaceAdmitted else |err| if (err != error.SurfaceLost) return err;
            const loss_deadline = (try api.wait.nowNs()) + wait_ns;
            while (display.conn.failure() == null) {
                if (turn(display, loss_deadline, false)) |_| {} else |err| {
                    if (display.conn.failure() == null) return err;
                }
            }
            // Deferred renderer retirement keeps the exact proxy pin
            // and uses the exclusive teardown turn on the failed socket.
            return;
        }
        switch (try foreign_progress) {
            .idle, .transferred, .blocked, .interrupted => {},
        }
        if (index == 1 and (fault == .budget_refusal or fault == .count_overrun)) {
            if (presented) |_| return error.ExpectedBudgetRefusal else |err| if (err != error.SwapchainBudget) return err;
            const after_admission = try scene.renderer.swapchainInfo();
            if (try scene.renderer.recoverWsi() != null) return error.DuplicatePresentationReceipt;
            if (fault == .budget_refusal) {
                if (!std.meta.eql(before_admission, after_admission)) return error.BudgetMutation;
            } else {
                if (after_admission.generation != before_admission.generation or after_admission.image_count != 0 or after_admission.payload_bytes != 0)
                    return error.BudgetMutation;
            }
            try surface.abandonWsi(lease, frame);
            try harness.record("BUDGET {{\"mode\":\"{s}\",\"generation\":{d},\"before_images\":{d},\"after_images\":{d},\"before_bytes\":{d},\"after_bytes\":{d},\"limit_bytes\":{d}}}\n", .{
                @tagName(fault), after_admission.generation, before_admission.image_count, after_admission.image_count, before_admission.payload_bytes, after_admission.payload_bytes, after_admission.limits.max_live_payload_bytes,
            });
            try hold(display);
            return;
        }
        const info = switch (try presented) {
            .accepted => |receipt| receipt,
            .rejected => {
                try surface.abandonWsi(lease, frame);
                return error.PresentationRejected;
            },
        };
        const admission = try scene.renderer.swapchainInfo();
        if (admission.generation != info.generation or admission.image_count != info.image_count or
            admission.payload_bytes != @as(u64, extent.width) * extent.height * 4 * info.image_count or
            admission.peak_reserved_payload_bytes > admission.limits.max_live_payload_bytes)
            return error.SwapchainAccounting;
        try surface.presentedWsi(lease, frame);
        if (surface.presentedWsi(lease, frame)) |_| return error.DuplicateFrameReceipt else |err| if (err != error.InvalidFrame) return err;
        const published = if (measuring) try harness.clock(.MONOTONIC) else 0;
        const deadline = (try api.wait.nowNs()) + wait_ns;
        while (surface.callback != null) {
            if (surface.closed) return error.SurfaceClosed;
            if (try turn(display, deadline, false)) return error.Protocol;
        }
        if (measuring) try profile.append(extent, drawn - start, published - drawn, (try harness.clock(.MONOTONIC)) - published);
        if (surface.frames != index + 1 or surface.presents != index + 1) return error.FrameAccounting;
        if ((profile_dose == null and index == 0) or index + 1 == rounds) {
            // Readback is diagnostic only, after the GPU copy and present
            // fence. It is not used as a presentation source.
            const bytes = try init.gpa.alloc(u8, @as(usize, extent.width) * extent.height * 4);
            defer init.gpa.free(bytes);
            const target = try render.Target.init(bytes, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = bytes.len });
            try scene.capture(target);
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
            try harness.record("WSI {{\"frame\":{d},\"width\":{d},\"height\":{d},\"generation\":{d},\"images\":{d},\"format\":{d},\"image_index\":{d},\"callbacks\":{d},\"configures\":{d},\"mapped_bytes\":{d},\"logical_bytes\":{d},\"reservation_bytes\":{d},\"sha256\":\"{s}\"}}\n", .{
                index + 1,      extent.width,       extent.height,        info.generation,         info.image_count,                      info.format,                      info.image_index,
                surface.frames, surface.configures, display.mapped_bytes, admission.payload_bytes, admission.peak_reserved_payload_bytes, std.fmt.bytesToHex(hash, .lower),
            });
            try hold(display);
        }
    }

    const frames = surface.frames;
    const presents = surface.presents;
    const final_extent = try currentExtent(surface);
    if (surface.prepareWsi(lease, .{ .width = final_extent.width + 1, .height = final_extent.height })) |_| return error.WrongExtentAdmitted else |err| if (err != error.InvalidExtent) return err;
    if (surface.callback != null) return error.RefusedExtentMutated;
    const abandoned = try surface.prepareWsi(lease, .{ .width = final_extent.width, .height = final_extent.height });
    const publication = try surface.beginWsiTurn(lease);
    switch (try surface.endWsiTurn(lease, publication)) {
        .idle, .transferred, .blocked, .interrupted => {},
    }
    try surface.abandonWsi(lease, abandoned);
    if (surface.abandonWsi(lease, abandoned)) |_| return error.DuplicateAbandon else |err| if (err != error.StaleWsiFrame) return err;
    if (surface.prepareWsi(lease, .{ .width = final_extent.width, .height = final_extent.height })) |_| return error.AbandonedRoleAdmitted else |err| if (err != error.InvalidFrame) return err;
    if (surface.beginWsiTurn(lease)) |_| return error.AbandonedRoleAdmitted else |err| if (err != error.RoleUnavailable) return err;
    if (surface.callback != null or surface.frames != frames or surface.presents != presents) return error.AbandonAccounting;
    try harness.record("ABANDON {{\"frames\":{d},\"presents\":{d}}}\n", .{ frames, presents });
}

/// Refuse unmarked/physical connections. Window and GPU lifetimes retire in
/// strict reverse order, with no CPU attachment on this WSI role.
pub fn main(init: std.process.Init) !void {
    try @import("private_fixture").requireCapture(init.environ_map, init.io, init.arena.allocator());
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const profile_dose: ?u32 = if (args.len == 3 and std.mem.eql(u8, args[1], "--profile"))
        try std.fmt.parseInt(u32, args[2], 10)
    else
        null;
    if (profile_dose) |value| if (value > @import("scene.zig").max_dose) return error.InvalidOptions;
    const fault: Fault = if (profile_dose != null) .none else switch (args.len) {
        1 => .none,
        2 => std.meta.stringToEnum(Fault, args[1]) orelse return error.InvalidOptions,
        else => return error.InvalidOptions,
    };
    var domain = api.Domain.init(1);
    defer domain.deinit() catch |err| std.debug.panic("wsi domain retirement: {t}", .{err});
    const display = try Window.Display.open(init.gpa, &domain, init.environ_map, .{
        .surfaces = 1,
        .buffers_per_surface = 1,
        .max_side = 4096,
        .max_buffer_bytes = 64 * 1024 * 1024,
        .mapped_bytes = 64 * 1024 * 1024,
    });
    defer display.destroy() catch |err| std.debug.panic("wsi display retirement: {t}", .{err});
    const deadline = (try api.wait.nowNs()) + wait_ns;
    while (!display.ready()) {
        if (try turn(display, deadline, false)) return error.Protocol;
    }
    const surface = try Window.Surface.createWsi(display, .{ .width = 640, .height = 480 }, .{ .toplevel = .{ .title = "Wattle WSI Zoo", .app_id = "wattle-zoo-wsi" } });
    defer surface.destroy() catch |err| std.debug.panic("wsi surface retirement: {t}", .{err});
    const configure_deadline = (try api.wait.nowNs()) + wait_ns;
    while (surface.logical == null) {
        if (try turn(display, configure_deadline, false)) return error.Protocol;
    }
    try execute(init, display, surface, fault, profile_dose);
    const stats = try display.owner.leaseStats();
    if (stats.prepared != stats.completed + stats.cancelled or display.mapped_bytes != 0) return error.RetirementAccounting;
    try harness.record("PASS {{\"frames\":{d},\"presents\":{d},\"prepared\":{d},\"completed\":{d},\"cancelled\":{d}}}\n", .{ surface.frames, surface.presents, stats.prepared, stats.completed, stats.cancelled });
}
