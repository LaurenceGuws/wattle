//! Actual three-role direct-presentation Zoo. Reuse the same export/import
//! canary helpers as the single-surface proof. Pacing remains caller-owned.
const std = @import("std");
const linux = std.os.linux;
const render = @import("wattle_render");
const api = @import("window");
const Window = api.Window;
const gpu = @import("wattle_render_vulkan_frame");
const Scene = @import("scene.zig").Scene;
const direct = @import("dmabuf.zig");
const harness = @import("harness");

const initial: render.Extent = .{ .width = 720, .height = 520 };
const enlarged: render.Extent = .{ .width = 800, .height = 520 };
const reserve: render.Extent = .{ .width = 960, .height = 520 };
const role_count = 3;
const epoch_frames = 120;
const dose = 128;
const Mode = enum { shared, separate };
const Fault = enum { none, disconnect };

fn drainFrame(surface: *Window.Surface) !void {
    const end = try direct.deadline();
    while (surface.callback != null) {
        if (surface.closed) return error.SurfaceClosed;
        if (try direct.turn(surface.display, end, false)) return error.Protocol;
    }
}

fn expectExtent(surface: *Window.Surface, size: render.Extent) !void {
    const end = try direct.deadline();
    while (surface.logical == null or !std.meta.eql(try direct.extent(surface), size)) {
        if (try direct.turn(surface.display, end, false)) return error.Protocol;
    }
}

const Role = struct {
    surface: *Window.Surface,
    scene: *Scene,
    target: gpu.TargetId,
    pool: direct.Pool,
    retiring: ?direct.Pool = null,
    generation: u32 = 1,
    seed: u32,
    iteration: u32 = 0,
    release_waits: u32 = 0,
    stale_watches: u32 = 0,

    fn create(allocator: std.mem.Allocator, display: *Window.Display, scene_slot: *?Scene, mode: Mode, index: usize, size: render.Extent, modifier: u64, reuse: ?gpu.TargetId) !Role {
        try harness.record("CREATE {{\"role\":{d}}}\n", .{index});
        try direct.hold(display);
        const names = [_][:0]const u8{ "wattle-multi-primary", "wattle-multi-occasional", "wattle-multi-idle" };
        const surface = try Window.Surface.createDmaBuf(display, .{ .width = size.width, .height = size.height }, .{
            .toplevel = .{ .title = names[index], .app_id = names[index] },
        });
        const end = try direct.deadline();
        while (surface.logical == null) if (try direct.turn(display, end, false)) return error.Protocol;
        const first = try direct.extent(surface);
        const node = try display.dmabufNode();
        var target: gpu.TargetId = undefined;
        if (scene_slot.* == null) {
            const config: gpu.DmaBufOptions = .{ .render_major = node.major, .render_minor = node.minor, .max_images = if (mode == .shared) 8 else 4 };
            scene_slot.* = if (mode == .shared)
                try Scene.initDmaBufTargets(allocator, reserve, dose, role_count, config)
            else
                try Scene.initDmaBuf(allocator, first, dose, config);
            target = scene_slot.*.?.renderer.currentTarget();
        } else {
            target = reuse orelse try scene_slot.*.?.renderer.createTarget(first);
        }
        const scene = &scene_slot.*.?;
        const pool = try direct.Pool.create(scene.renderer, surface, first, modifier, .none);
        return .{
            .surface = surface,
            .scene = scene,
            .target = target,
            .pool = pool,
            .seed = @as(u32, @intCast(index)) * 97 + 7,
        };
    }

    fn draw(self: *Role, iteration: u32, modifier: u64, watch: bool) !void {
        try drainFrame(self.surface);
        const owner = self.scene.renderer;
        const size = try direct.extent(self.surface);
        if (!std.meta.eql(self.pool.size, size)) {
            if (self.retiring != null) return error.ReplacementOutstanding;
            const replacement = try direct.Pool.create(owner, self.surface, size, modifier, .none);
            self.retiring = self.pool;
            self.pool = replacement;
            self.generation += 1;
        }
        const slot = &self.pool.slots[self.pool.next];
        // Borrow the exact old watch before reuse. It must expire on commit,
        // even if the next eventfd is allocated the same integer number.
        const old_watch = if (watch) try self.surface.dmabufReleaseInterest(slot.buffer) else null;
        if (try slot.waitRelease(self.surface)) self.release_waits += 1;
        try owner.selectTarget(self.target);
        if (!std.meta.eql(owner.extent(), size)) try owner.resize(size);
        try self.scene.draw({}, self.seed, iteration, dose);
        try self.scene.finish();
        // zig-audit: acknowledge discard
        // reason: Per-frame producer pending samples belong to the single-surface proof.
        _ = try slot.submit(self.scene, self.surface, try direct.offer(self.surface, owner), .none, watch);
        if (old_watch) |token| {
            if (self.surface.dmabufObserveRelease(token)) |_| return error.StaleReleaseInterestAdmitted else |err| if (err != error.StaleReleaseInterest) return err;
            self.stale_watches += 1;
        }
        self.pool.next = (self.pool.next + 1) % self.pool.slots.len;
        self.iteration = iteration;
    }

    fn retireOld(self: *Role) !void {
        if (self.retiring) |*old| {
            try old.retire(self.scene.renderer, self.surface, false, null);
            self.retiring = null;
        }
    }

    fn map(self: *Role, size: render.Extent, iteration: u32, modifier: u64) !void {
        try self.draw(iteration, modifier, false);
        try drainFrame(self.surface);
        try expectExtent(self.surface, size);
        if (!std.meta.eql(self.pool.size, size)) {
            try self.draw(iteration, modifier, false);
            try drainFrame(self.surface);
        }
        try self.retireOld();
    }

    fn lastSlot(self: *Role) *direct.Slot {
        return &self.pool.slots[(self.pool.next + self.pool.slots.len - 1) % self.pool.slots.len];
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
        const last = self.lastSlot();
        const offer = try direct.offer(self.surface, owner);
        const first = try owner.exportInfo(self.pool.slots[0].image);
        const second = try owner.exportInfo(self.pool.slots[1].image);
        try harness.record("ROLE {{\"stage\":{d},\"role\":{d},\"width\":{d},\"height\":{d},\"iteration\":{d},\"seed\":{d},\"frames\":{d},\"presents\":{d},\"target_slot\":{d},\"target_generation\":{d},\"surface_stamp\":{d},\"pool_generation\":{d},\"last_image_generation\":{d},\"export_bytes\":{d},\"default_feedback\":{d},\"surface_feedback\":{d},\"sha256\":\"{s}\"}}\n", .{
            stage,                            index,                  size.width,                size.height,     self.iteration,        self.seed,                                        self.surface.frames,      self.surface.presents,
            self.target.slot,                 self.target.generation, last.buffer.surface_stamp, self.generation, last.image.generation, first.allocation_bytes + second.allocation_bytes, offer.default_generation, offer.surface_generation,
            std.fmt.bytesToHex(hash, .lower),
        });
    }

    fn retire(slot: *?Role, terminal: bool) !void {
        const self = if (slot.*) |*role| role else return;
        if (!terminal) {
            try drainFrame(self.surface);
            try self.surface.detachDmaBuf();
            try direct.barrier(self.surface.display);
        }
        if (self.retiring) |*old| {
            try old.retire(self.scene.renderer, self.surface, terminal, null);
            self.retiring = null;
        }
        try self.pool.retire(self.scene.renderer, self.surface, terminal, null);
        try self.surface.retireDmaBuf();
        const surface = self.surface;
        slot.* = null;
        try surface.destroy();
    }
};

fn report(allocator: std.mem.Allocator, display: *Window.Display, roles: *[role_count]?Role, scenes: *[role_count]?Scene, stage: u32) !void {
    for (roles) |*slot| if (slot.*) |*role| {
        try drainFrame(role.surface);
        try role.retireOld();
    };
    var owners: u32 = 0;
    var targets: u32 = 0;
    var exports: u32 = 0;
    var explicit_bytes: u64 = 0;
    var export_bytes: u64 = 0;
    for (scenes) |*slot| if (slot.*) |*scene| {
        owners += 1;
        const info = scene.renderer.info();
        targets += info.target_count;
        exports += info.export_count;
        explicit_bytes += info.image_bytes + info.transfer_bytes + info.texture_bytes + info.export_bytes;
        export_bytes += info.export_bytes;
    };
    if (targets != role_count or exports != role_count * 2 or display.mapped_bytes != 0) return error.OwnerAccounting;
    try harness.record("STAGE {{\"stage\":{d},\"owners\":{d},\"targets\":{d},\"bindings\":{d},\"export_count\":{d},\"explicit_bytes\":{d},\"export_bytes\":{d},\"import_extent_bytes\":{d}}}\n", .{
        stage, owners, targets, role_count, exports, explicit_bytes, export_bytes, display.dmabufImportedBytes(),
    });
    try direct.hold(display);
    for (roles, 0..) |*slot, index| if (slot.*) |*role| try role.snapshot(allocator, index, stage);
    try direct.hold(display);
}

fn epoch(roles: *[role_count]?Role, start: usize, modifier: u64, watch: bool) !void {
    const wall = try harness.clock(.MONOTONIC);
    const cpu = try harness.clock(.PROCESS_CPUTIME_ID);
    const first_waits = roles[0].?.release_waits + roles[1].?.release_waits;
    const first_stale = roles[0].?.stale_watches + roles[1].?.stale_watches;
    var overlap: u32 = 0;
    for (start..start + epoch_frames) |i| {
        if (watch and start == 1 and (i == 9 or i == 17)) {
            const primary = &roles[0].?;
            const owner = primary.scene.renderer;
            const first = try owner.exportInfo(primary.pool.slots[0].image);
            const second = try owner.exportInfo(primary.pool.slots[1].image);
            const original = primary.target;
            const shared = owner == roles[1].?.scene.renderer;
            if (i == 9) {
                // Keep the same target identity and both external images;
                // replace the source storage twice, returning to its extent.
                try owner.resizeTarget(original, .{ .width = initial.width, .height = initial.height - 1 });
                try owner.resizeTarget(original, initial);
            } else if (shared) {
                try owner.selectTarget(roles[2].?.target);
                try owner.destroyTarget(original);
                primary.target = try owner.createTarget(initial);
                if (primary.target.slot != original.slot or primary.target.generation == original.generation) return error.GenerationReuse;
                if (owner.targetInfo(original)) |_| return error.StaleTargetAdmitted else |err| if (err != error.StaleTarget) return err;
            }
            if (i == 9 or shared) {
                if ((try owner.targetInfo(primary.target)).ready or
                    !std.meta.eql(first, try owner.exportInfo(primary.pool.slots[0].image)) or
                    !std.meta.eql(second, try owner.exportInfo(primary.pool.slots[1].image))) return error.SourceReplacement;
                try harness.record("SOURCE_REPLACE {{\"frame\":{d},\"old_generation\":{d},\"new_generation\":{d},\"retained_exports\":2}}\n", .{ i, original.generation, primary.target.generation });
            }
        }
        if (!(watch and start == 1 and i == 1)) try roles[0].?.draw(@intCast(i), modifier, watch);
        if (i % 8 == 0) {
            try roles[1].?.draw(@intCast(i), modifier, watch);
            if (roles[0].?.surface.callback != null and roles[1].?.surface.callback != null) overlap += 1;
        }
    }
    try drainFrame(roles[0].?.surface);
    try drainFrame(roles[1].?.surface);
    try harness.record("EPOCH {{\"start\":{d},\"primary\":{d},\"occasional\":{d},\"overlapping_callbacks\":{d},\"release_waits\":{d},\"stale_watches\":{d},\"wall_ns\":{d},\"cpu_ns\":{d}}}\n", .{
        start,                                  epoch_frames,                                   epoch_frames / 8, overlap, roles[0].?.release_waits + roles[1].?.release_waits - first_waits, roles[0].?.stale_watches + roles[1].?.stale_watches - first_stale,
        (try harness.clock(.MONOTONIC)) - wall, (try harness.clock(.PROCESS_CPUTIME_ID)) - cpu,
    });
}

fn notificationProof(roles: *[role_count]?Role, modifier: u64) !void {
    const primary = &roles[0].?;
    const surface = primary.surface;
    const slot = primary.lastSlot();
    const token = (try surface.dmabufReleaseInterest(slot.buffer)) orelse return error.ReleaseIdentity;
    if (!std.meta.eql(token, (try surface.dmabufReleaseInterest(slot.buffer)).?)) return error.DuplicateRegistration;
    const ready_before = try surface.dmabufObserveRelease(token);
    var pfd: [1]linux.pollfd = .{.{ .fd = token.fd, .events = linux.POLL.IN, .revents = 0 }};
    const poll_before = (try api.wait.readyNow(&pfd)) == .ready;
    if (ready_before or poll_before) return error.ExpectedUnreleasedDisplay;
    const idle = &roles[2].?;
    const idle_token = (try idle.surface.dmabufReleaseInterest(idle.lastSlot().buffer)) orelse return error.ReleaseIdentity;
    if (try idle.surface.dmabufObserveRelease(idle_token)) return error.ExpectedUnreleasedDisplay;
    // Reuse the primary's other slot, keeping both exact watches live.
    try primary.draw(1, modifier, false);
    const end = try direct.deadline();
    while (!try surface.dmabufObserveRelease(token)) {
        if ((try @import("reactor").turn(api, api, surface.display, null, end, token.fd, false)) == .timeout) return error.Deadline;
    }
    // Kernel notification may arrive a little after the fence signals.
    switch (try api.wait.until(&pfd, end)) {
        .ready => if (pfd[0].revents & linux.POLL.IN == 0) return error.ReleaseNotification,
        else => return error.ReleaseNotification,
    }
    // The idle surface has not been updated. Its release must not be
    // inferred from the primary's independently signalled notification.
    if (try idle.surface.dmabufObserveRelease(idle_token)) return error.NeighbourRelease;
    var idle_poll: [1]linux.pollfd = .{.{ .fd = idle_token.fd, .events = linux.POLL.IN, .revents = 0 }};
    if ((try api.wait.readyNow(&idle_poll)) != .timeout) return error.NeighbourRelease;
    try harness.record("WATCH {{\"pending_before\":true,\"signalled_after\":true,\"idle_still_pending\":true,\"point\":{d}}}\n", .{token.point});
}

fn execute(init: std.process.Init, display: *Window.Display, mode: Mode, modifier: u64, fault: Fault, watch: bool) !void {
    var scenes: [role_count]?Scene = @splat(null);
    var roles: [role_count]?Role = @splat(null);
    // The bounded supervisor retires the process on an unresolved failure;
    // no generic defer can pretend an unknown external release is safe.
    for (0..role_count) |i| {
        roles[i] = try Role.create(init.gpa, display, &scenes[if (mode == .shared) 0 else i], mode, i, initial, modifier, null);
        try roles[i].?.map(initial, 0, modifier);
    }
    try report(init.gpa, display, &roles, &scenes, 0);
    if (fault == .disconnect) {
        var tokens: [role_count]Window.DmaBufInterest = undefined;
        var pending: u32 = 0;
        for (&roles, 0..) |*r, i| {
            const role = &r.*.?;
            tokens[i] = (try role.surface.dmabufReleaseInterest(role.lastSlot().buffer)) orelse return error.ReleaseIdentity;
            if (!try role.surface.dmabufObserveRelease(tokens[i])) pending += 1;
        }
        try display.terminateDmaBuf();
        if (pending == 0) return error.ExpectedUnreleasedDisplay;
        for (&roles, 0..) |*r, i| {
            const role = &r.*.?;
            var pfd: [1]linux.pollfd = .{.{ .fd = tokens[i].fd, .events = linux.POLL.IN, .revents = 0 }};
            if ((try api.wait.until(&pfd, try direct.deadline())) != .ready or pfd[0].revents & linux.POLL.IN == 0 or !try role.surface.dmabufObserveRelease(tokens[i])) return error.ReleaseNotification;
        }
        for (&roles) |*r| try Role.retire(r, true);
        try harness.record("DISCONNECT {{\"pending_before\":{d},\"observed_releases\":3}}\n", .{pending});
    } else {
        // In traced qualification, observe one real pending release and
        // reuse the already drawn frame as the first of the 120 updates.
        // The timing cohort excludes this explicit extra observation.
        if (watch) try notificationProof(&roles, modifier);
        try epoch(&roles, 1, modifier, watch);
        try report(init.gpa, display, &roles, &scenes, 1);
        try expectExtent(roles[1].?.surface, enlarged);
        const primary = try roles[0].?.scene.renderer.targetInfo(roles[0].?.target);
        const idle = try roles[2].?.scene.renderer.targetInfo(roles[2].?.target);
        try roles[1].?.draw(epoch_frames + 1, modifier, watch);
        if (!std.meta.eql(primary, try roles[0].?.scene.renderer.targetInfo(roles[0].?.target)) or
            !std.meta.eql(idle, try roles[2].?.scene.renderer.targetInfo(roles[2].?.target))) return error.NeighbourMutation;
        if (roles[1].?.retiring == null) return error.ReplacementMissing;
        const info = roles[1].?.scene.renderer.info();
        if (info.export_count != (if (mode == .shared) @as(u32, 8) else 4)) return error.ExportAccounting;
        try report(init.gpa, display, &roles, &scenes, 2);

        const old_target = roles[1].?.target;
        const owner = roles[1].?.scene.renderer;
        const retained = try owner.targetInfo(old_target);
        const old_buffer = roles[1].?.lastSlot().buffer;
        const old_image = roles[1].?.lastSlot().image;
        try Role.retire(&roles[1], false);
        if (mode == .shared) {
            try owner.selectTarget(roles[0].?.target);
            if (owner.info().export_count != 4 or !std.meta.eql(retained, try owner.targetInfo(old_target))) return error.DetachMutation;
            if (owner.exportInfo(old_image)) |_| return error.StaleExportAdmitted else |err| if (err != error.StaleExport) return err;
        } else {
            scenes[1].?.deinit();
            scenes[1] = null;
        }
        roles[1] = try Role.create(init.gpa, display, &scenes[if (mode == .shared) 0 else 1], mode, 1, enlarged, modifier, if (mode == .shared) old_target else null);
        if (roles[1].?.surface.dmabufStatus(old_buffer)) |_| return error.StaleImportAdmitted else |err| if (err != error.StaleBuffer) return err;
        if (mode == .shared and (!std.meta.eql(old_target, roles[1].?.target) or !std.meta.eql(retained, try owner.targetInfo(old_target)))) return error.DetachMutation;
        try roles[1].?.map(enlarged, epoch_frames + 2, modifier);
        try epoch(&roles, epoch_frames + 1, modifier, watch);
        try report(init.gpa, display, &roles, &scenes, 3);
        for (&roles) |*r| try Role.retire(r, false);
    }
    for (&scenes) |*s| if (s.*) |*scene| {
        if (scene.renderer.info().export_count != 0 or scene.renderer.info().export_bytes != 0) return error.ExportAccounting;
        scene.deinit();
        s.* = null;
    };
    if (display.dmabufImportedBytes() != 0 or display.mapped_bytes != 0) return error.ImportAccounting;
    try harness.record("PASS {{\"exports\":0,\"import_bytes\":0}}\n", .{});
}

/// Finite private multi-surface diagnostic. No physical-session fallback.
pub fn main(init: std.process.Init) !void {
    try @import("private_fixture").requirePrivate(init.environ_map);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 6 and args.len != 7) return error.InvalidOptions;
    const mode = std.meta.stringToEnum(Mode, args[1]) orelse return error.InvalidOptions;
    const modifier = try std.fmt.parseInt(u64, args[3], 16);
    const fault = std.meta.stringToEnum(Fault, args[4]) orelse return error.InvalidOptions;
    const watch = if (std.mem.eql(u8, args[5], "watch")) true else if (std.mem.eql(u8, args[5], "timing")) false else return error.InvalidOptions;
    if (fault != .none and (!watch or mode != .shared)) return error.InvalidOptions;
    const bridge: @FieldType(Window.DmaBufConfig, "bridge") = if (args.len == 7) std.meta.stringToEnum(@FieldType(Window.DmaBufConfig, "bridge"), args[6]) orelse return error.InvalidOptions else .transfer;
    var domain = api.Domain.init(1);
    const display = try Window.Display.open(init.gpa, &domain, init.environ_map, .{
        .surfaces = role_count,
        .buffers_per_surface = 4,
        .max_side = 4096,
        .max_buffer_bytes = 64 * 1024 * 1024,
        .mapped_bytes = 64 * 1024 * 1024,
        .dmabuf = .{ .render_node = args[2], .max_import_bytes = 128 * 1024 * 1024, .bridge = bridge },
    });
    const end = try direct.deadline();
    while (!display.ready()) if (try direct.turn(display, end, false)) return error.Protocol;
    try execute(init, display, mode, modifier, fault, watch);
    if (display.conn.failure() == null) try direct.barrier(display);
    try display.destroy();
    try domain.deinit();
}
