//! Finite private Zoo DMA-BUF integration proof. The renderer owns images
//! and GPU work; Window owns protocol roles, imports, timelines and callbacks.
const std = @import("std");
const linux = std.os.linux;
const render = @import("wattle_render");
const api = @import("window");
const Window = api.Window;
const gpu = @import("wattle_render_vulkan_frame");
const Scene = @import("scene.zig").Scene;
const reactor = @import("reactor");
const harness = @import("harness");

const frames = 12;
const dose = 128;
const seed = 7;
const timeout_ns = 5 * std.time.ns_per_s;
/// Finite direct-presentation diagnostic fault selection.
pub const Fault = enum {
    none,
    image_oom,
    memory_oom,
    bind_oom,
    memory_fd_oom,
    semaphore_first_oom,
    semaphore_second_oom,
    submit_first_oom,
    submit_reuse_oom,
    import_oom,
    completion_oom,
    cancel_before,
    cancel_after,
    cancel_reuse,
    cancel_timeout,
    consumed_fd,
    drm_invalid,
    cross_role,
    disconnect,
    partial_import,
    partial_commit,

    fn constructor(self: Fault) ?error{ HostMemoryExhausted, DeviceMemoryExhausted } {
        return switch (self) {
            .image_oom, .bind_oom, .memory_fd_oom, .semaphore_first_oom => error.HostMemoryExhausted,
            .memory_oom, .semaphore_second_oom => error.DeviceMemoryExhausted,
            else => null,
        };
    }

    fn forFrame(self: Fault, index: usize) Fault {
        return switch (self) {
            .submit_reuse_oom, .import_oom, .cancel_reuse => if (index == 3) self else .none,
            .submit_first_oom, .completion_oom, .cancel_before, .cancel_after, .cancel_timeout, .consumed_fd, .drm_invalid => if (index == 0) self else .none,
            else => .none,
        };
    }
};

/// Bounded diagnostic deadline.
pub fn deadline() !u64 {
    return (try api.wait.nowNs()) + timeout_ns;
}

/// Drive one private display turn.
pub fn turn(display: *Window.Display, end: u64, control: bool) !bool {
    return switch (try reactor.turn(api, api, display, null, end, if (control) 0 else -1, false)) {
        .timeout => error.Deadline,
        .control => true,
        .progress, .interrupted => false,
    };
}

/// Wait for the private controller's exact next command.
pub fn hold(display: *Window.Display) !void {
    const end = (try api.wait.nowNs()) + 15 * std.time.ns_per_s;
    while (!try turn(display, end, true)) {}
    if (try harness.readByte() != 'n') return error.Protocol;
}

/// Observe a complete private protocol synchronization barrier.
pub fn barrier(display: *Window.Display) !void {
    try display.barrier();
    const end = try deadline();
    while (display.sync != null) if (try turn(display, end, false)) return error.Protocol;
}

/// Admit the currently configured scale-one extent.
pub fn extent(surface: *const Window.Surface) !render.Extent {
    const logical = surface.logical orelse return error.NotReady;
    if (surface.closed or surface.scale != 120) return error.UnsupportedSurface;
    return .{ .width = logical.width, .height = logical.height };
}

fn source(id: gpu.ExportId) Window.DmaBufSource {
    return .{ .owner_identity = id.owner_identity, .slot = id.slot, .generation = id.generation };
}

fn writeReceipt(write: gpu.ExportWrite) Window.DmaBufWrite {
    return .{ .source = source(write.image), .serial = write.serial };
}

fn releaseReceipt(receipt: Window.DmaBufRelease) gpu.ExportRelease {
    return .{ .write = .{ .image = .{ .owner_identity = receipt.write.source.owner_identity, .slot = receipt.write.source.slot, .generation = receipt.write.source.generation }, .serial = receipt.write.serial }, .fd = receipt.fd };
}

/// Observe the exact complete feedback offer for the selected device.
pub fn offer(surface: *Window.Surface, owner: *gpu.Renderer) !Window.DmaBufOffer {
    const identity = try owner.dmabufDevice();
    const device: Window.DmaBufDevice = .{ .render = identity.render, .primary = identity.primary };
    const end = try deadline();
    while (true) {
        if (surface.dmabufOffer(device)) |value| return value else |err| {
            if (err != error.FeedbackPending) return err;
        }
        if (try turn(surface.display, end, false)) return error.Protocol;
    }
}

fn refuseCpu(_: void, _: Window.Frame) !void {
    return error.UnexpectedCpuPaint;
}

/// One correlated renderer export and Window import.
pub const Slot = struct {
    image: gpu.ExportId,
    buffer: Window.DmaBufId,
    last: ?gpu.ExportWrite = null,

    fn create(owner: *gpu.Renderer, surface: *Window.Surface, offered: Window.DmaBufOffer, size: render.Extent, modifier: u64, fault: Fault) !Slot {
        if (fault.constructor()) |expected| {
            const before = owner.info();
            if (owner.createExport(size, .{ .modifier = modifier })) |unexpected| {
                try owner.destroyExport(unexpected, null);
                return error.ExpectedRefusal;
            } else |err| if (err != expected) return err;
            if (!std.meta.eql(before, owner.info())) return error.ExportRollback;
            try harness.record("RECOVER {{\"fault\":\"{s}\",\"phase\":\"constructor\"}}\n", .{@tagName(fault)});
        }
        const id = try owner.createExport(size, .{ .modifier = modifier });
        const exported = owner.exportMemory(id) catch |err| {
            try owner.destroyExport(id, null);
            return err;
        };
        // zig-audit: acknowledge discard
        // reason: Linux close consumes this owned fd; retry could close a reused number.
        defer _ = linux.close(exported.fd);
        const info = exported.info;
        const plane: Window.DmaBufPlane = .{
            .source = source(id),
            .extent = .{ .width = size.width, .height = size.height },
            .modifier = info.modifier,
            .stride = info.stride,
            .offset = info.offset,
            .fd_bytes = info.fd_bytes,
            .fd = exported.fd,
        };
        // A stale offer refuses before a kernel or wire import.
        var stale = offered;
        stale.surface_generation +%= 1;
        if (surface.importDmaBuf(stale, plane)) |_| return error.StaleFeedbackAdmitted else |err| if (err != error.StaleFeedback) return err;
        const buffer = try surface.importDmaBuf(offered, plane);
        if (fault == .cross_role) {
            const other = try Window.Surface.createDmaBuf(surface.display, .{ .width = size.width, .height = size.height }, .{
                .toplevel = .{ .title = "Refused source", .app_id = "wattle-refused-source" },
            });
            const other_offer = try offer(other, owner);
            const before = surface.display.dmabufImportedBytes();
            if (other.importDmaBuf(other_offer, plane)) |_| return error.CrossRoleImportAdmitted else |err| if (err != error.DuplicateBuffer) return err;
            if (surface.display.dmabufImportedBytes() != before) return error.ImportAccounting;
            try other.retireDmaBuf();
            try other.destroy();
            try barrier(surface.display);
            try harness.record("RECOVER {{\"fault\":\"cross_role\",\"phase\":\"import\"}}\n", .{});
        }
        if (surface.importDmaBuf(offered, plane)) |_| return error.DuplicateImportAdmitted else |err| if (err != error.DuplicateBuffer) return err;
        const end = try deadline();
        while (true) {
            switch (try surface.dmabufStatus(buffer)) {
                .ready => break,
                .failed => return error.ImportRefused,
                .creating => if (try turn(surface.display, end, false)) return error.Protocol,
            }
        }
        try harness.record("BUFFER {{\"owner_identity\":{d},\"surface_stamp\":{d},\"image_slot\":{d},\"image_generation\":{d},\"buffer_slot\":{d},\"buffer_serial\":{d},\"width\":{d},\"height\":{d},\"allocation_bytes\":{d},\"fd_bytes\":{d},\"stride\":{d},\"modifier\":\"{x:0>16}\"}}\n", .{
            id.owner_identity, buffer.surface_stamp, id.slot, id.generation, buffer.slot, buffer.serial, size.width, size.height, info.allocation_bytes, info.fd_bytes, info.stride, modifier,
        });
        return .{ .image = id, .buffer = buffer };
    }

    /// Submit and publish one exact image; observe producer completion,
    /// but leave the independently paced frame callback to the caller.
    pub fn submit(self: *Slot, scene: *Scene, surface: *Window.Surface, offered: Window.DmaBufOffer, fault: Fault, verify: bool) !bool {
        const owner = scene.renderer;
        const receipt = try surface.dmabufRelease(self.buffer, try api.wait.nowNs());
        defer if (receipt) |r| {
            // zig-audit: acknowledge discard
            // reason: Linux close consumes this owned fd; retry could close a reused number.
            if (r.fd >= 0) _ = linux.close(r.fd);
        };
        const released: ?gpu.ExportRelease = if (receipt) |r| releaseReceipt(r) else null;
        if ((released != null) != (self.last != null)) return error.ReleaseAccounting;
        if (released) |r| {
            if (!std.meta.eql(r.write, self.last.?)) return error.ReleaseIdentity;
            if (verify) {
                var stale = r;
                stale.write.serial -%= 1;
                if (owner.queueExport(self.image, stale)) |_| return error.StaleReleaseAdmitted else |err| if (err != error.StaleExport) return err;
                if (owner.queueExport(self.image, null)) |_| return error.MissingReleaseAdmitted else |err| if (err != error.ExportReleaseRequired) return err;
            }
            if (fault == .cancel_reuse) {
                const wrong = try owner.exportMemory(self.image);
                // zig-audit: acknowledge discard
                // reason: Retire the owned negative-test memory descriptor, not the real release.
                defer _ = linux.close(wrong.fd);
                var invalid = r;
                invalid.fd = wrong.fd;
                if (owner.queueExport(self.image, invalid)) |_| return error.InvalidSyncFileAdmitted else |err| if (err != error.DescriptorFailure) return err;
                if (owner.destroyExport(self.image, invalid)) |_| return error.InvalidSyncFileAdmitted else |err| if (err != error.DescriptorFailure) return err;
            }
        }
        if (fault == .submit_first_oom or fault == .submit_reuse_oom or fault == .import_oom) {
            const before = owner.info();
            const expected = if (fault == .submit_reuse_oom) error.DeviceMemoryExhausted else error.HostMemoryExhausted;
            if (owner.queueExport(self.image, released)) |_| return error.ExpectedRefusal else |err| if (err != expected) return err;
            if (!std.meta.eql(before, owner.info())) return error.ExportRollback;
            try harness.record("RECOVER {{\"fault\":\"{s}\",\"phase\":\"submit\"}}\n", .{@tagName(fault)});
        }
        var write = try owner.queueExport(self.image, released);
        if (verify) {
            if (owner.publishExport(write)) |_| return error.UnexportedPublicationAdmitted else |err| if (err != error.ExportCompletionRequired) return err;
            if (owner.resize(owner.extent())) |_| return error.PendingMutationAdmitted else |err| if (err != error.GpuBusy) return err;
        }
        if (fault == .completion_oom) {
            if (owner.exportCompletion(write)) |_| return error.ExpectedRefusal else |err| if (err != error.HostMemoryExhausted) return err;
            if (owner.queueExport(self.image, null)) |_| return error.PendingMutationAdmitted else |err| if (err != error.GpuBusy) return err;
            try harness.record("RECOVER {{\"fault\":\"completion_oom\",\"phase\":\"extract\",\"serial\":{d}}}\n", .{write.serial});
        }
        if (fault == .cancel_before or fault == .cancel_after or fault == .cancel_reuse or fault == .cancel_timeout or fault == .consumed_fd) {
            if ((released != null) != (fault == .cancel_reuse)) return error.CancelFixture;
            if (fault == .cancel_after) {
                const fd = try owner.exportCompletion(write);
                // zig-audit: acknowledge discard
                // reason: No publication; consume this owned descriptor exactly once.
                if (fd >= 0) _ = linux.close(fd);
            } else if (fault == .consumed_fd) {
                if (owner.exportCompletion(write)) |_| return error.ExpectedRefusal else |err| if (err != error.DescriptorFailure) return err;
                if (owner.exportCompletion(write)) |_| return error.DuplicateCompletionAdmitted else |err| if (err != error.StaleExport) return err;
                if (owner.publishExport(write)) |_| return error.UnexportedPublicationAdmitted else |err| if (err != error.ExportCompletionRequired) return err;
            } else if (fault == .cancel_timeout) {
                if (owner.cancelExport(write)) |_| return error.ExpectedRefusal else |err| if (err != error.GpuTimeout) return err;
                if (owner.resize(owner.extent())) |_| return error.PendingMutationAdmitted else |err| if (err != error.GpuBusy) return err;
            }
            const abandoned = write;
            try owner.cancelExport(abandoned);
            if (owner.cancelExport(abandoned)) |_| return error.StaleWriteAdmitted else |err| if (err != error.StaleExport) return err;
            if (owner.exportCompletion(abandoned)) |_| return error.StaleWriteAdmitted else |err| if (err != error.StaleExport) return err;
            if (owner.publishExport(abandoned)) |_| return error.StaleWriteAdmitted else |err| if (err != error.StaleExport) return err;
            if (owner.finishExport(abandoned)) |_| return error.StaleWriteAdmitted else |err| if (err != error.StaleExport) return err;
            if (released) |previous| {
                if (owner.queueExport(self.image, previous)) |_| return error.StaleReleaseAdmitted else |err| if (err != error.StaleExport) return err;
            }
            write = try owner.queueExport(self.image, null);
            if (write.serial != abandoned.serial + 1) return error.WriteIdentity;
            try harness.record("RECOVER {{\"fault\":\"{s}\",\"phase\":\"cancel\",\"old\":{d},\"new\":{d}}}\n", .{ @tagName(fault), abandoned.serial, write.serial });
        }
        const completion = try owner.exportCompletion(write);
        defer if (completion >= 0) {
            // zig-audit: acknowledge discard
            // reason: Linux close consumes this owned fd; retry could close a reused number.
            _ = linux.close(completion);
        };
        if (verify) {
            if (owner.exportCompletion(write)) |_| return error.DuplicateCompletionAdmitted else |err| if (err != error.StaleExport) return err;
        }
        var pending = false;
        if (verify and completion >= 0) {
            const flags = linux.fcntl(completion, linux.F.GETFD, 0);
            if (linux.errno(flags) != .SUCCESS or flags & linux.FD_CLOEXEC == 0) return error.DescriptorFailure;
            var polls: [1]linux.pollfd = .{.{ .fd = completion, .events = linux.POLL.IN, .revents = 0 }};
            pending = (try api.wait.readyNow(&polls)) == .timeout;
        }
        if (fault == .drm_invalid) {
            const wrong = try owner.exportMemory(self.image);
            // zig-audit: acknowledge discard
            // reason: This is an owned memory fd, not a synchronization payload.
            defer _ = linux.close(wrong.fd);
            const presents = surface.presents;
            if (surface.presentDmaBuf(offered, self.buffer, writeReceipt(write), wrong.fd)) |_| return error.InvalidSyncFileAdmitted else |err| if (err != error.DrmIoctl) return err;
            if (surface.callback != null or surface.presents != presents or surface.display.conn.failure() != null) return error.PrepareMutation;
            try harness.record("RECOVER {{\"fault\":\"drm_invalid\",\"phase\":\"prepare\"}}\n", .{});
        }
        try surface.presentDmaBuf(offered, self.buffer, writeReceipt(write), completion);
        try owner.publishExport(write);
        if (verify) {
            if (owner.cancelExport(write)) |_| return error.PublishedCancellationAdmitted else |err| if (err != error.ExportReleaseRequired) return err;
        }
        // Flush without waiting for the compositor; GPU completion and
        // compositor release are independent, exact obligations.
        switch (try surface.display.flushSome()) {
            .idle, .transferred, .blocked, .interrupted => {},
        }
        try owner.finishExport(write);
        self.last = write;
        return pending;
    }

    /// Wait for only this buffer's release, alongside the existing
    /// Wayland reactor. A kernel notification is not a release receipt.
    pub fn waitRelease(self: *Slot, surface: *Window.Surface) !bool {
        if (try surface.dmabufReleaseReady(self.buffer)) return false;
        const token = (try surface.dmabufReleaseInterest(self.buffer)) orelse return error.ReleaseIdentity;
        const end = try deadline();
        while (!try surface.dmabufObserveRelease(token)) {
            switch (try reactor.turn(api, api, surface.display, null, end, token.fd, false)) {
                .timeout => return error.Deadline,
                .control => if (!try surface.dmabufObserveRelease(token)) return error.ReleaseNotification,
                .progress, .interrupted => {},
            }
        }
        return true;
    }

    fn draw(self: *Slot, scene: *Scene, surface: *Window.Surface, offered: Window.DmaBufOffer, fault: Fault) !bool {
        // zig-audit: acknowledge discard
        // reason: Single-surface diagnostics do not count which waits required a notification.
        _ = try self.waitRelease(surface);
        const pending = try self.submit(scene, surface, offered, fault, true);
        const end = try deadline();
        while (surface.callback != null) {
            if (surface.closed) return error.SurfaceClosed;
            if (try turn(surface.display, end, false)) return error.Protocol;
        }
        return pending;
    }

    fn retire(self: *Slot, owner: *gpu.Renderer, surface: *Window.Surface, terminal: bool, cancelled: bool) !void {
        const receipt = try surface.dmabufRelease(self.buffer, try deadline());
        defer if (receipt) |r| {
            // zig-audit: acknowledge discard
            // reason: Linux close consumes this owned fd; retry could close a reused number.
            if (r.fd >= 0) _ = linux.close(r.fd);
        };
        const released: ?gpu.ExportRelease = if (receipt) |r| releaseReceipt(r) else null;
        if (released) |r| {
            if (self.last == null or !std.meta.eql(r.write, self.last.?)) return error.ReleaseIdentity;
        } else if (self.last != null) return error.ReleaseAccounting;
        try surface.destroyDmaBuf(self.buffer);
        if (!terminal) try barrier(surface.display);
        try owner.destroyExport(self.image, if (cancelled) null else released);
        if (surface.dmabufStatus(self.buffer)) |_| return error.StaleImportAdmitted else |err| if (err != error.StaleBuffer) return err;
        if (owner.exportInfo(self.image)) |_| return error.StaleImageAdmitted else |err| if (err != error.StaleExport) return err;
    }
};

/// Two independently reusable imported images of one extent.
pub const Pool = struct {
    size: render.Extent,
    slots: [2]Slot,
    next: usize = 0,

    /// Admit a complete pair at the caller-selected extent/modifier.
    pub fn create(owner: *gpu.Renderer, surface: *Window.Surface, size: render.Extent, modifier: u64, fault: Fault) !Pool {
        var modifiers: [256]u64 = undefined;
        const offered = try offer(surface, owner);
        const choices = try surface.dmabufModifiers(offered, &modifiers);
        if (std.mem.findScalar(u64, choices, modifier) == null or !try owner.supportsExport(size, modifier)) return error.ModifierUnavailable;
        const first = try Slot.create(owner, surface, offered, size, modifier, fault);
        // A live compositor import is not implicit rollback authority.
        // The finite controller terminates an unresolved failed canary.
        const second = try Slot.create(owner, surface, try offer(surface, owner), size, modifier, .none);
        return .{ .size = size, .slots = .{ first, second } };
    }

    /// Retire both exact images after their respective external releases.
    pub fn retire(self: *Pool, owner: *gpu.Renderer, surface: *Window.Surface, terminal: bool, cancelled: ?usize) !void {
        for (&self.slots, 0..) |*slot, i| try slot.retire(owner, surface, terminal, cancelled == i);
    }
};

fn fillPrefix(surface: *Window.Surface, count: usize) !void {
    try barrier(surface.display);
    const req = surface.display.conn.requests();
    for (0..count) |_| try surface.surface.damageBuffer(req, 0, 0, 1, 1);
}

fn partialImport(owner: *gpu.Renderer, surface: *Window.Surface, modifier: u64) !void {
    const d = surface.display;
    const size = try extent(surface);
    const offered = try offer(surface, owner);
    const before = d.dmabufImportedBytes();
    const allocations = owner.info();
    const id = try owner.createExport(size, .{ .modifier = modifier });
    const memory = try owner.exportMemory(id);
    // zig-audit: acknowledge discard
    // reason: This fd is caller-owned; the failed import owns only queued duplicates.
    defer _ = linux.close(memory.fd);
    const plane: Window.DmaBufPlane = .{
        .source = source(id),
        .extent = .{ .width = size.width, .height = size.height },
        .modifier = modifier,
        .stride = memory.info.stride,
        .offset = memory.info.offset,
        .fd_bytes = memory.info.fd_bytes,
        .fd = memory.fd,
    };
    // 169 damage requests = 4056 bytes. The remaining 24 bytes admit
    // import_timeline and create_params, but not the plane add request.
    try fillPrefix(surface, 169);
    if (surface.importDmaBuf(offered, plane)) |_| return error.PartialImportAdmitted else |err| if (err != error.CapacityExceeded) return err;
    if ((d.conn.failure() orelse return error.ExpectedRefusal) != error.PartialImport or d.dmabufImportedBytes() != before) return error.ImportRollback;
    if (d.flushSome()) |_| return error.TerminalWireAdmitted else |err| if (err != error.ConnectionFailed) return err;
    try d.terminateDmaBuf();
    // No complete commit can reference the new image. Its attempted
    // import never became a published slot; no fabricated release needed.
    try owner.destroyExport(id, null);
    if (!std.meta.eql(allocations, owner.info())) return error.ExportRollback;
    try harness.record("RECOVER {{\"fault\":\"partial_import\",\"phase\":\"terminal\",\"preserved_import_bytes\":{d}}}\n", .{before});
}

fn partialCommit(scene: *Scene, surface: *Window.Surface, slot: *Slot) !void {
    const owner = scene.renderer;
    const d = surface.display;
    const offered = try offer(surface, owner);
    const release = (try surface.dmabufRelease(slot.buffer, try deadline())) orelse return error.ReleaseAccounting;
    // zig-audit: acknowledge discard
    // reason: The receipt remains caller-owned across both admission and cancellation.
    defer _ = linux.close(release.fd);
    if (slot.last == null or !std.meta.eql(releaseReceipt(release).write, slot.last.?)) return error.ReleaseIdentity;
    try scene.draw({}, seed, frames, dose);
    try scene.finish();
    const write = try owner.queueExport(slot.image, releaseReceipt(release));
    const completion = try owner.exportCompletion(write);
    defer if (completion >= 0) {
        // zig-audit: acknowledge discard
        // reason: Failed commit does not consume the caller's sync-file.
        _ = linux.close(completion);
    };
    const presents = surface.presents;
    // 165 * 24 = 3960 bytes, then 120 bytes for geometry/frame/
    // acquire/release/attach/damage. Only the final 8-byte commit refuses.
    try fillPrefix(surface, 165);
    if (surface.presentDmaBuf(offered, slot.buffer, writeReceipt(write), completion)) |_| return error.PartialCommitAdmitted else |err| if (err != error.CapacityExceeded) return err;
    if (surface.presents != presents or surface.callback == null or (d.conn.failure() orelse return error.ExpectedRefusal) != error.PartialPresent) return error.CommitRollback;
    if (d.flushSome()) |_| return error.TerminalWireAdmitted else |err| if (err != error.ConnectionFailed) return err;
    try owner.cancelExport(write);
    try d.terminateDmaBuf();
    // The older committed write remains the window's only release identity.
    const previous = (try surface.dmabufRelease(slot.buffer, try deadline())) orelse return error.ReleaseAccounting;
    // zig-audit: acknowledge discard
    // reason: The exact old release is observed independently of the canceled producer.
    defer _ = linux.close(previous.fd);
    if (!std.meta.eql(previous.write, release.write)) return error.ReleaseIdentity;
    try harness.record("RECOVER {{\"fault\":\"partial_commit\",\"phase\":\"terminal\",\"published\":{d},\"cancelled\":{d},\"pending_callback\":true}}\n", .{ presents, write.serial });
}

fn execute(init: std.process.Init, surface: *Window.Surface, modifier: u64, fault: Fault) !void {
    const d = surface.display;
    const node = try d.dmabufNode();
    var scene = try Scene.initDmaBuf(init.gpa, try extent(surface), dose, .{ .render_major = node.major, .render_minor = node.minor, .max_images = 4 });
    const owner = scene.renderer;
    const actual = try owner.dmabufDevice();
    if (actual.render != node.number) return error.ForeignDevice;
    if (surface.canDraw()) return error.CpuPresentationAdmitted;
    if (surface.draw({}, refuseCpu)) |_| return error.CpuPresentationAdmitted else |err| if (err != error.RoleUnavailable) return err;
    if (surface.destroy()) |_| return error.PrematureRoleRetirement else |err| if (err != error.BuffersLive) return err;

    var pool = try Pool.create(owner, surface, try extent(surface), modifier, fault);
    if (owner.deinit()) |_| return error.PrematureGpuRetirement else |err| if (err != error.ExportBusy) return err;
    var generation: u32 = 1;
    var pending_exports: u32 = 0;
    var retired: u32 = 0;
    var reuses: u32 = 0;
    for (0..frames) |i| {
        const size = try extent(surface);
        var old: ?Pool = null;
        if (!std.meta.eql(size, pool.size)) {
            // Allocate the complete replacement before retiring any old
            // generation; displayed old storage remains pinned by release.
            old = pool;
            pool = try Pool.create(owner, surface, size, modifier, .none);
            try owner.resize(size);
            generation += 1;
            if (owner.info().export_count != 4) return error.ExportAccounting;
            if (owner.createExport(size, .{ .modifier = modifier })) |_| return error.ExportLimitAdmitted else |err| if (err != error.ExportLimit) return err;
        }
        try scene.draw({}, seed, @intCast(i), dose);
        try scene.finish();
        const slot = &pool.slots[pool.next];
        const was_reuse = slot.last != null;
        if (try slot.draw(&scene, surface, try offer(surface, owner), fault.forFrame(i))) pending_exports += 1;
        if (was_reuse) reuses += 1;
        if (owner.destroyExport(slot.image, null)) |_| return error.UnreleasedImageRetired else |err| if (err != error.ExportReleaseRequired) return err;
        pool.next = (pool.next + 1) % pool.slots.len;
        if (old) |*previous| {
            try previous.retire(owner, surface, false, null);
            retired += 2;
        }
        if (owner.info().export_count != 2 or d.mapped_bytes != 0) return error.ExportAccounting;
        if (surface.frames != i + 1 or surface.presents != i + 1) return error.FrameAccounting;
        if (i == 0 or i + 1 == frames) {
            const bytes = try init.gpa.alloc(u8, @as(usize, size.width) * size.height * 4);
            defer init.gpa.free(bytes);
            const target = try render.Target.init(bytes, .{ .width_px = size.width, .height_px = size.height, .stride_bytes = size.width * 4, .max_bytes = bytes.len });
            try scene.capture(target);
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
            const info = owner.info();
            const current = try offer(surface, owner);
            try harness.record("DMA {{\"frame\":{d},\"width\":{d},\"height\":{d},\"generation\":{d},\"callbacks\":{d},\"mapped_bytes\":{d},\"explicit_export_bytes\":{d},\"import_extent_bytes\":{d},\"default_generation\":{d},\"surface_generation\":{d},\"sha256\":\"{s}\"}}\n", .{
                i + 1, size.width, size.height, generation, surface.frames, d.mapped_bytes, info.export_bytes, d.dmabufImportedBytes(), current.default_generation, current.surface_generation, std.fmt.bytesToHex(hash, .lower),
            });
            try hold(d);
        }
    }
    const terminal = fault == .disconnect or fault == .partial_import or fault == .partial_commit;
    const cancelled: ?usize = if (fault == .partial_commit) pool.next else null;
    if (fault == .partial_import) {
        try partialImport(owner, surface, modifier);
    } else if (fault == .partial_commit) {
        try partialCommit(&scene, surface, &pool.slots[pool.next]);
    } else if (terminal) {
        const ready = try surface.dmabufReleaseReady(pool.slots[0].buffer);
        try d.terminateDmaBuf();
        try d.terminateDmaBuf();
        if (d.conn.failure() == null) return error.ExpectedConnectionLoss;
        if (surface.detachDmaBuf()) |_| return error.TerminalWireAdmitted else |err| if (err != error.ConnectionFailed) return err;
        try harness.record("RECOVER {{\"fault\":\"disconnect\",\"phase\":\"terminal\",\"first_ready_before\":{}}}\n", .{ready});
    } else {
        try surface.detachDmaBuf();
        try barrier(d);
    }
    try pool.retire(owner, surface, terminal, cancelled);
    retired += 2;
    if (owner.info().export_count != 0 or owner.info().export_bytes != 0 or d.dmabufImportedBytes() != 0) return error.ExportAccounting;
    try surface.retireDmaBuf();
    scene.deinit();
    try harness.record("PASS {{\"frames\":{d},\"generations\":{d},\"reuses\":{d},\"retired\":{d},\"pending_exports\":{d}}}\n", .{ surface.frames, generation, reuses, retired, pending_exports });
}

/// Bounded process canary: failures with unresolved GPU/peer obligations
/// are terminal, never an invented successful resource retirement.
pub fn main(init: std.process.Init) !void {
    try @import("private_fixture").requirePrivate(init.environ_map);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3 or args.len > 5 or args[2].len != 16) return error.InvalidArguments;
    const fault: Fault = if (args.len >= 4) std.meta.stringToEnum(Fault, args[3]) orelse return error.InvalidArguments else .none;
    const modifier = try std.fmt.parseInt(u64, args[2], 16);
    const bridge: @FieldType(Window.DmaBufConfig, "bridge") = if (args.len == 5) std.meta.stringToEnum(@FieldType(Window.DmaBufConfig, "bridge"), args[4]) orelse return error.InvalidArguments else .transfer;
    var domain = api.Domain.init(1);
    const display = try Window.Display.open(init.gpa, &domain, init.environ_map, .{
        .surfaces = 2,
        .buffers_per_surface = 4,
        .max_side = 4096,
        .max_buffer_bytes = 64 * 1024 * 1024,
        .mapped_bytes = 64 * 1024 * 1024,
        .dmabuf = .{ .render_node = args[1], .max_import_bytes = 128 * 1024 * 1024, .bridge = bridge },
        .transport = if (fault == .partial_import or fault == .partial_commit) .{ .outgoing_bytes = 4080 } else .{},
    });
    const end = try deadline();
    while (!display.ready()) if (try turn(display, end, false)) return error.Protocol;
    const surface = try Window.Surface.createDmaBuf(display, .{ .width = 640, .height = 480 }, .{ .toplevel = .{ .title = "Wattle DMA-BUF Zoo", .app_id = "wattle-zoo-dmabuf" } });
    const configure_end = try deadline();
    while (surface.logical == null) if (try turn(display, configure_end, false)) return error.Protocol;
    try execute(init, surface, modifier, fault);
    try surface.destroy();
    if (display.conn.failure() == null) try barrier(display);
    try display.destroy();
    try domain.deinit();
}
