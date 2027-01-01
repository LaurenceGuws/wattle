//! Bounded offscreen GPU image ownership and exact sampling.
//! Readback is explicit; no display or CPU drawing fallback.
const std = @import("std");
const render = @import("wattle_render");
const vk = @import("vulkan_abi");
const compute_enabled = @import("executor_selection").compute_enabled;
const wsi_enabled = @import("executor_selection").wsi_enabled;
const dmabuf_enabled = @import("executor_selection").dmabuf_enabled;
const export_image = @import("export_image.zig");
const Device = @import("device.zig").Device;
const gpu_allocations = @import("allocation.zig");
const Image = gpu_allocations.Image;
const TextureMemory = gpu_allocations.TextureMemory;
const Transfer = gpu_allocations.Transfer;
const draw_records = @import("commands.zig");
const Prepared = draw_records.Prepared;
const PreparedSample = draw_records.PreparedSample;
const MappedAxes = draw_records.MappedAxes;
const Load = draw_records.Load;
const raster_executor = @import("raster.zig");
const Raster = raster_executor.Raster;
const Tiles = @import("compute.zig").Tiles;

const timeout_ns = 5 * std.time.ns_per_s;
/// Absolute command admission limit, including group layer commands.
pub const max_commands = 64 * 1024;
const max_sample_side = 8192;
const max_textures = 4096;
const max_targets = 64;
const max_imports = 64;
const max_capture_regions = 256;
const max_mapping_coordinates = 2 * 1024 * 1024;

/// Admission, ownership and GPU operation failures.
pub const Error = render.Error || std.mem.Allocator.Error || error{
    DeviceUnavailable,
    QueueUnavailable,
    FormatUnavailable,
    ModifierCapacity,
    MemoryTypeUnavailable,
    DedicatedAllocationRequired,
    MemoryBudget,
    CommandBudget,
    GroupBudget,
    VulkanFailure,
    DeviceLost,
    DeviceMemoryExhausted,
    HostMemoryExhausted,
    GpuTimeout,
    GpuBusy,
    ImageUnavailable,
    PresentationUnavailable,
    ExportLimit,
    StaleExport,
    ExportBusy,
    ExportReleaseRequired,
    ExportCompletionRequired,
    ImportLimit,
    ImportBusy,
    SourceNotReady,
    DescriptorFailure,
    SwapchainBudget,
    PresentationBound,
    StalePresentation,
    PresentationNotSelected,
    PresentationConnection,
    PresentationRetirementUnknown,
    SwapchainOutOfDate,
    SurfaceLost,
    TargetLimit,
    StaleTarget,
    TargetActive,
    TextureUnavailable,
    CompositeUnavailable,
    MappingUnavailable,
    MappingBudget,
    BackendFailed,
};

/// Caller-admitted logical image budget. Not a physical VRAM limit:
/// WSI owns storage and may retain a displayed retired generation.
pub const SwapchainLimits = struct {
    max_images: u32,
    max_live_payload_bytes: u64,

    fn validate(self: SwapchainLimits) Error!void {
        if (self.max_images == 0 or self.max_images > max_swapchain_images or self.max_live_payload_bytes == 0)
            return error.SwapchainBudget;
    }

    fn admit(self: SwapchainLimits, old_bytes: u64, size: render.Extent, minimum: u32, maximum: u32) Error!SwapchainPlan {
        try self.validate();
        const count = if (maximum == 0) self.max_images else @min(maximum, self.max_images);
        if (minimum == 0 or minimum > count) return error.SwapchainBudget;
        const bytes = try swapchainPayload(size, count);
        if (old_bytes > self.max_live_payload_bytes or bytes > self.max_live_payload_bytes - old_bytes)
            return error.SwapchainBudget;
        return .{
            .requested = if (minimum < count) minimum + 1 else minimum,
            .maximum = count,
            .reserved_bytes = old_bytes + bytes,
        };
    }
};

const max_swapchain_images = 8;
const SwapchainPlan = struct {
    requested: u32,
    maximum: u32,
    reserved_bytes: u64,

    fn accept(self: SwapchainPlan, actual: u32) Error!void {
        if (actual < self.requested or actual > self.maximum) return error.SwapchainBudget;
    }
};

fn swapchainPayload(size: render.Extent, count: u32) Error!u64 {
    const pixels = std.math.mul(u64, size.width, size.height) catch return error.ArithmeticOverflow;
    const bytes = std.math.mul(u64, pixels, 4) catch return error.ArithmeticOverflow;
    return std.math.mul(u64, bytes, count) catch return error.ArithmeticOverflow;
}

/// Current admitted logical payload and reservation, independent of Info's
/// explicit device allocations. No inference about retained driver memory.
pub const SwapchainInfo = struct {
    limits: SwapchainLimits,
    extent: render.Extent,
    image_count: u32,
    payload_bytes: u64,
    generation: u32,
    peak_reserved_payload_bytes: u64,
    surface_lost: bool,
};

/// Explicit borrowed libwayland ABI pair, held until Vulkan surface retirement.
/// Diagnostic WSI only; the window owner retains both proxy lifetimes.
pub const WaylandSurface = if (wsi_enabled) struct {
    display: @typeInfo(@FieldType(vk.VkWaylandSurfaceCreateInfoKHR, "display")).optional.child,
    surface: @typeInfo(@FieldType(vk.VkWaylandSurfaceCreateInfoKHR, "surface")).optional.child,
    limits: SwapchainLimits,
} else struct {};

/// Explicit Linux device and external allocation limits.
pub const DmaBufOptions = render.dmabuf.DmaBufOptions;
/// Packed external image pixel semantics.
pub const DmaBufFormat = render.dmabuf.DmaBufFormat;
/// Borrowed external allocation layout.
pub const DmaBufLayout = render.dmabuf.DmaBufLayout;

/// One explicit single-plane DMA-BUF source occurrence.
/// Both descriptors are borrowed. The caller grants an immutable image
/// in FOREIGN/GENERAL ownership until explicit source retirement.
pub const DmaBufSource = struct {
    format: DmaBufFormat,
    render_device: u64,
    extent: render.Extent,
    modifier: u64,
    stride: u32,
    offset: u32,
    memory_fd: i32,
    acquire_fd: i32,
    /// Optional stable storage for this allocation across independent grants.
    binding: ?*DmaBufBinding = null,

    /// The same borrowed allocation without its acquire or binding.
    pub fn layout(self: DmaBufSource) DmaBufLayout {
        return .{
            .format = self.format,
            .render_device = self.render_device,
            .extent = self.extent,
            .modifier = self.modifier,
            .stride = self.stride,
            .offset = self.offset,
            .memory_fd = self.memory_fd,
        };
    }
};

/// Client allocation lifetime, independent of the right to sample it.
/// Keep this address and the backing alive until deinit. No descriptor
/// is borrowed across calls. Empty after eviction or renderer teardown.
pub const DmaBufBinding = struct {
    owner: ?*State = null,
    layout: Layout = undefined,
    idle: ?Image = null,
    link: std.DoublyLinkedList.Node = .{},

    const Layout = struct {
        storage: render.dmabuf.StorageIdentity,
        format: DmaBufFormat,
        extent: render.Extent,
        modifier: u64,
        stride: u32,
        offset: u32,
    };

    /// An active grant pins the binding until exact GPU retirement.
    pub fn active(self: *const DmaBufBinding) bool {
        return self.owner != null and self.idle == null;
    }

    fn take(self: *DmaBufBinding) Image {
        const owner = self.owner.?;
        const image = self.idle.?;
        owner.idle_imports.remove(&self.link);
        owner.idle_import_bytes -= image.bytes;
        owner.idle_import_count -= 1;
        self.* = .{};
        return image;
    }

    /// Safe during unrelated GPU work. No live texture names an idle image.
    pub fn deinit(self: *DmaBufBinding) error{ImportBusy}!void {
        const owner = self.owner orelse return;
        if (self.active()) return error.ImportBusy;
        var image = self.take();
        image.deinit(owner.device.logical);
    }
};

/// Borrowed writable external allocation metadata.
pub const DmaBufDestination = render.dmabuf.DmaBufDestination;
/// Required memory properties for an owned copy export.
pub const MemoryPlacement = export_image.MemoryPlacement;
/// The consumer selects the layout independently of memory placement.
pub const ExportOptions = struct {
    modifier: u64,
    memory: MemoryPlacement = .device_local,
};

/// Exact external image identity.
pub const ExportId = render.dmabuf.ExportId;
/// Exact producer write identity.
pub const ExportWrite = render.dmabuf.ExportWrite;
/// Borrowed exact external release.
pub const ExportRelease = render.dmabuf.ExportRelease;
/// Physical DRM device identity.
pub const DmaBufDevice = render.dmabuf.DmaBufDevice;
/// Actual external image plane and allocation metadata.
pub const ExportInfo = render.dmabuf.ExportInfo;
/// Owned descriptor returned by an export.
pub const ExportMemory = render.dmabuf.ExportMemory;

/// Initial image extent, actual allocation budget and bounded command list.
/// Allocation budget covers all targets, resident textures and reusable
/// coherent transfer buffer, including simultaneous replacement allocations
/// during resize, not driver overhead.
pub const Options = struct {
    extent: render.Extent,
    max_allocation_bytes: u64,
    /// Includes the initial target. Above one, the execution limit is fixed
    /// at the initial extent plus explicit transfer/tile reservations.
    max_targets: u32 = 1,
    /// Admit direct sampling of completed, unselected compute targets.
    /// Each target reserves one descriptor in addition to max_textures.
    sample_targets: bool = false,
    /// Bounded raster scratch for isolated sampled groups, reserved once.
    /// Null admits no groups. Includes all groups in one recording.
    group_extent: ?render.Extent = null,
    /// Maximum total physical fills, sampled draws and group composites per submission.
    max_commands: usize,
    /// Maximum resident images, with one reusable transfer allocation.
    /// Zero selects a fill-only owner and no descriptor pool or pipeline.
    max_textures: u32 = 0,
    /// Maximum tight pixel payload of one texture; bounds upload capacity.
    max_texture_bytes: usize = 0,
    /// Explicit minimum reusable transfer capacity across target replacements.
    /// Zero starts with up to 1 MiB of the admitted transfer limit.
    /// Counted against the actual allocation budget at admission.
    reserve_transfer_bytes: usize = 0,
    /// Admit exact source-over and input-attachment access. The opaque-only
    /// owner does not acquire the extra descriptor or composite pipeline.
    composite: bool = false,
    /// Explicit analytic rounded geometry, using the same coverage and
    /// one-round source-over contract as CPU. Also admits compute sample clips.
    rounded_geometry: bool = false,
    /// Bound total Q16 row/column entries in one mapped submission.
    /// Zero selects only the physical integer path.
    mapping_coordinates: u32 = 0,
    device_index: u32 = 0,
    wayland: ?WaylandSurface = null,
    dmabuf: ?DmaBufOptions = null,
    /// Aggregate logical reservations of all live presentation bindings.
    /// Null reserves only the initial surface limit; no implicit growth.
    max_wsi_payload_bytes: ?u64 = null,
    /// Explicit private compute execution, with no fallback.
    compute_tiles: bool = false,
    /// Reserve one full-image staged update for explicit compute overlap.
    /// Zero disables the experimental recording overlap contract.
    overlap_upload_bytes: usize = 0,
    /// Cached first-upload payload reservation, including four-byte
    /// alignment of each image. Zero keeps immediate initialization.
    /// Admitted images retain their staged bytes across clear/abort.
    cold_upload_bytes: usize = 0,
    /// Reserve one fixed device-local texture arena against the budget.
    /// The first admitted image selects its memory type and commits it.
    /// Zero keeps dedicated allocations. No growth or implicit fallback.
    texture_pool_bytes: u64 = 0,
    /// Minimum tile-table capacity for a known extent. Retain that
    /// explicit reservation on shrink; no implicit high-water policy.
    reserve_tile_extent: ?render.Extent = null,
};

/// Opaque physical fill. Logical callers project through render.Geometry
/// before submitting; the executor clips against the admitted image.
pub const Fill = struct {
    rect: render.Rect,
    color: render.Rgb,
};

/// An explicit physical destination or a borrowed logical destination.
/// The borrow is consumed synchronously before GPU submission.
pub const Destination = union(enum) {
    physical: render.Rect,
    /// Fractional pixel edges, independent of the active logical viewport.
    /// Integral edges normalize to the original compact physical path.
    physical_fractional: render.FractionalRect,
    logical: *const LogicalDestination,
};

/// Borrowed logical geometry and original destination, retained only through recording.
pub const LogicalDestination = struct {
    geometry: render.Geometry,
    rect: render.FractionalRect,
};

/// Orthogonal source crop orientation.
pub const SourceTransform = render.sampling_mapping.SourceTransform;

// Normalize fractional raw edges to their enclosing texel support.
// Q16 is the shared sampling precision; never silently quantize input.
const FractionalCrop = struct {
    bounds: render.Rect,
    start: [2]u32,
    span: [2]u32,

    fn init(extent: render.Extent, region: render.FractionalRect, transform: SourceTransform) Error!FractionalCrop {
        const unit: u32 = 65536;
        const values = [_]f64{ region.x, region.y, region.width, region.height };
        var fixed: [4]u32 = undefined;
        for (values, &fixed, 0..) |value, *edge, index| {
            if (!std.math.isFinite(value) or value < 0 or value > max_sample_side)
                return error.InvalidSourceRegion;
            const scaled = value * unit;
            if (scaled != @trunc(scaled) or (index >= 2 and scaled == 0))
                return error.InvalidSourceRegion;
            edge.* = @intFromFloat(scaled);
        }
        const right = fixed[0] + fixed[2];
        const bottom = fixed[1] + fixed[3];
        if (@as(u64, right) > @as(u64, extent.width) * unit or @as(u64, bottom) > @as(u64, extent.height) * unit)
            return error.InvalidSourceRegion;
        const x = fixed[0] / unit;
        const y = fixed[1] / unit;
        const bounds = try extent.crop(.{
            .x = @intCast(x),
            .y = @intCast(y),
            .width = (right + unit - 1) / unit - x,
            .height = (bottom + unit - 1) / unit - y,
        });
        const left = fixed[0] % unit;
        const top = fixed[1] % unit;
        const trailing_x = bounds.width * unit - left - fixed[2];
        const trailing_y = bounds.height * unit - top - fixed[3];
        // Oriented leading margins correspond to the same orthogonal
        // sourcePosition contract used by both texel executors.
        const start: [2]u32 = switch (transform) {
            .normal => .{ left, top },
            .rotate_cw => .{ trailing_y, left },
            .rotate_180 => .{ trailing_x, trailing_y },
            .rotate_ccw => .{ top, trailing_x },
            .mirror_x => .{ trailing_x, top },
            .transpose => .{ top, left },
            .mirror_y => .{ left, trailing_y },
            .anti_transpose => .{ trailing_y, trailing_x },
        };
        const span: [2]u32 = if (@backingInt(transform) & 1 != 0)
            .{ fixed[3], fixed[2] }
        else
            .{ fixed[2], fixed[3] };
        return .{ .bounds = bounds, .start = start, .span = span };
    }

    fn fractional(self: FractionalCrop) bool {
        return self.start[0] % 65536 != 0 or self.start[1] % 65536 != 0 or
            self.span[0] % 65536 != 0 or self.span[1] % 65536 != 0;
    }
};

/// A sampled crop, clipped to target and optional physical clip without
/// changing the original sampling mapping.
pub const Sample = struct {
    texture: render.Texture,
    /// Null selects the entire admitted source image unless a
    /// fractional_source is provided.
    source: ?render.Rect = null,
    /// Exact Q16 raw-pixel source region. Mutually exclusive with source.
    /// Filtering uses texels intersecting the region, clamped at their
    /// centres. Fractional edges require the existing mapping reservation.
    fractional_source: ?render.FractionalRect = null,
    transform: SourceTransform = .normal,
    destination: Destination,
    clip: ?render.Rect = null,
    /// Composite sampling. Full physical bounds before scissoring; radius
    /// clamps to half the shorter side. Coverage scales this sample's opacity.
    rounded_clip: ?render.RoundedClip = null,
    filter: render.Filter = .nearest,
    opacity: u8 = 255,
    /// Tint for alpha8 coverage; ignored by colour textures.
    tint: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 },
};

/// One painter-ordered operation. A complete list is admitted before
/// recording, and all caller borrows end before the submission returns.
pub const Command = union(enum) {
    fill: Fill,
    sample: Sample,
};

/// Selected device identity and actual Vulkan allocation sizes.
pub const Info = struct {
    name: [vk.VK_MAX_PHYSICAL_DEVICE_NAME_SIZE]u8,
    vendor_id: u32,
    device_id: u32,
    driver_version: u32,
    api_version: u32,
    queue_family: u32,
    /// Aggregate actual bytes of targets and reserved group scratch.
    image_bytes: u64,
    target_count: u32,
    export_bytes: u64,
    export_count: u32,
    /// Imported backing charges are separate from owned allocations.
    import_bytes: u64,
    import_count: u32,
    /// Evictable bindings have no grant, texture slot or descriptor set.
    idle_import_bytes: u64,
    idle_import_count: u32,
    transfer_bytes: u64,
    texture_bytes: u64,
    /// Budget reserved for the arena, including before physical allocation.
    texture_pool_bytes: u64,
    texture_pool_memory_type: ?u32,
    texture_count: u32,
    texture_payload_bytes: usize,
};

/// Copyable identity of one exact independently owned target.
pub const TargetId = struct {
    owner_identity: u64,
    slot: u32,
    generation: u64,
};

/// Exact presentation occurrence, independent of swapchain generations.
pub const PresentationId = struct {
    target: TargetId,
    serial: u64,
};

/// Aggregate logical reservations, excluding physical driver residency.
pub const PresentationUsage = struct {
    count: u32 = 0,
    limit_bytes: u64 = 0,
    reserved_bytes: u64 = 0,
    payload_bytes: u64 = 0,
};

/// Allocation and last completed image state of one exact target.
pub const TargetInfo = struct {
    extent: render.Extent,
    image_bytes: u64,
    ready: bool,
};

/// Map the exact Vulkan result without treating a refusal as success.
pub fn checked(result: vk.VkResult) Error!void {
    switch (result) {
        vk.VK_SUCCESS => {},
        vk.VK_ERROR_DEVICE_LOST => return error.DeviceLost,
        vk.VK_ERROR_OUT_OF_DEVICE_MEMORY => return error.DeviceMemoryExhausted,
        vk.VK_ERROR_OUT_OF_HOST_MEMORY => return error.HostMemoryExhausted,
        vk.VK_TIMEOUT, vk.VK_NOT_READY => return error.GpuTimeout,
        vk.VK_ERROR_OUT_OF_DATE_KHR => return error.SwapchainOutOfDate,
        vk.VK_ERROR_SURFACE_LOST_KHR => return error.SurfaceLost,
        vk.VK_ERROR_EXTENSION_NOT_PRESENT => return error.PresentationUnavailable,
        else => {
            std.log.err("Vulkan result {d}", .{result});
            return error.VulkanFailure;
        },
    }
}

/// Diagnostic WSI receipt. Fences prove resource retirement, not scanout.
pub const PresentInfo = struct {
    presentation: PresentationId,
    extent: render.Extent,
    image_count: u32,
    format: vk.VkFormat,
    generation: u32,
    image_index: u32,
    suboptimal: bool,
};

/// A rejected queue operation still consumed the acquired image and its
/// synchronization obligations. This receipt is not an admission error.
pub const PresentRejection = struct {
    presentation: PresentationId,
    reason: enum { out_of_date, surface_lost, full_screen_lost, timing_queue_full },
    generation: u32,
    image_index: u32,
};

/// Result of an enqueued and retired presentation operation, not scanout.
pub const PresentOutcome = union(enum) {
    accepted: PresentInfo,
    rejected: PresentRejection,
};

const Wsi = struct {
    const max_images = max_swapchain_images;
    const Phase = enum {
        idle,
        acquired,
        copy_submitted,
        cancellation_submitted,
        release_ready,
        present_enqueued,
        lost,
        unknown,
    };
    const Enqueue = enum { accepted, rejected, refused, lost, unknown };

    fn classifyPresent(result: vk.VkResult) Enqueue {
        return switch (result) {
            vk.VK_SUCCESS, vk.VK_SUBOPTIMAL_KHR => .accepted,
            vk.VK_ERROR_OUT_OF_DATE_KHR, vk.VK_ERROR_SURFACE_LOST_KHR, vk.VK_ERROR_FULL_SCREEN_EXCLUSIVE_MODE_LOST_EXT, vk.VK_ERROR_PRESENT_TIMING_QUEUE_FULL_EXT => .rejected,
            vk.VK_ERROR_OUT_OF_HOST_MEMORY, vk.VK_ERROR_OUT_OF_DEVICE_MEMORY => .refused,
            vk.VK_ERROR_DEVICE_LOST => .lost,
            else => .unknown,
        };
    }
    handles: WaylandSurface,
    id: PresentationId,
    surface: vk.VkSurfaceKHR = null,
    peak_reserved_payload_bytes: u64 = 0,
    swapchain: vk.VkSwapchainKHR = null,
    images: [max_images]vk.VkImage = @splat(null),
    image_count: u32 = 0,
    extent: render.Extent = .{ .width = 0, .height = 0 },
    format: vk.VkFormat = vk.VK_FORMAT_UNDEFINED,
    generation: u32 = 0,
    available: vk.VkSemaphore = null,
    finished: vk.VkSemaphore = null,
    present_fence: vk.VkFence = null,
    phase: Phase = .idle,
    acquired_index: u32 = 0,
    present_result: vk.VkResult = vk.VK_SUCCESS,
    release_images: vk.PFN_vkReleaseSwapchainImagesKHR = null,
    surface_lost: bool = false,
    suboptimal: bool = false,

    // Caller owns surface until the complete synchronization owner exists.
    fn init(device: *const Device, handles: WaylandSurface, id: PresentationId, surface: vk.VkSurfaceKHR) Error!Wsi {
        try handles.limits.validate();
        var self: Wsi = .{ .handles = handles, .id = id };
        errdefer self.deinit(device);
        // The loader need not export extension commands as global symbols.
        // zig-audit: acknowledge ptr_cast
        // reason: The Vulkan device dispatch lookup names the exact function ABI.
        self.release_images = @ptrCast(vk.vkGetDeviceProcAddr(device.logical, "vkReleaseSwapchainImagesKHR"));
        if (self.release_images == null) return error.PresentationUnavailable;
        const si: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
        const fi: vk.VkFenceCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
        var semaphore: vk.VkSemaphore = null;
        try checked(vk.vkCreateSemaphore(device.logical, &si, null, &semaphore));
        self.available = semaphore;
        try checked(vk.vkCreateSemaphore(device.logical, &si, null, &semaphore));
        self.finished = semaphore;
        var fence: vk.VkFence = null;
        try checked(vk.vkCreateFence(device.logical, &fi, null, &fence));
        self.present_fence = fence;
        self.surface = surface;
        return self;
    }

    fn deinit(self: *Wsi, device: *const Device) void {
        std.debug.assert(self.phase == .idle or self.phase == .lost);
        if (self.swapchain != null) vk.vkDestroySwapchainKHR(device.logical, self.swapchain, null);
        if (self.present_fence != null) vk.vkDestroyFence(device.logical, self.present_fence, null);
        if (self.finished != null) vk.vkDestroySemaphore(device.logical, self.finished, null);
        if (self.available != null) vk.vkDestroySemaphore(device.logical, self.available, null);
        if (self.surface != null) vk.vkDestroySurfaceKHR(device.instance, self.surface, null);
    }

    fn configure(self: *Wsi, device: *const Device, size: render.Extent) Error!void {
        std.debug.assert(self.phase == .idle);
        if (self.surface_lost) return error.SurfaceLost;
        if (self.swapchain != null and std.meta.eql(self.extent, size) and !self.suboptimal) return;
        if (self.generation == std.math.maxInt(u32)) return error.IdentityExhausted;
        var caps: vk.VkSurfaceCapabilitiesKHR = undefined;
        try checked(vk.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(device.physical, self.surface, &caps));
        if (caps.supportedUsageFlags & vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT == 0 or
            caps.supportedCompositeAlpha & vk.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR == 0 or
            caps.currentTransform != vk.VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR) return error.PresentationUnavailable;
        if (size.width < caps.minImageExtent.width or size.height < caps.minImageExtent.height or
            size.width > caps.maxImageExtent.width or size.height > caps.maxImageExtent.height) return error.InvalidExtent;
        if (caps.currentExtent.width != std.math.maxInt(u32) and
            (caps.currentExtent.width != size.width or caps.currentExtent.height != size.height)) return error.SwapchainOutOfDate;
        const plan = try self.handles.limits.admit(try swapchainPayload(self.extent, self.image_count), size, caps.minImageCount, caps.maxImageCount);

        var format_count: u32 = 0;
        try checked(vk.vkGetPhysicalDeviceSurfaceFormatsKHR(device.physical, self.surface, &format_count, null));
        var formats: [128]vk.VkSurfaceFormatKHR = undefined;
        if (format_count == 0 or format_count > formats.len) return error.FormatUnavailable;
        try checked(vk.vkGetPhysicalDeviceSurfaceFormatsKHR(device.physical, self.surface, &format_count, &formats));
        var chosen: vk.VkFormat = vk.VK_FORMAT_UNDEFINED;
        // Both Wattle executors produce B,G,R,0 bytes. A raw 32-bit
        // image copy into these BGRA swapchain formats preserves them.
        for ([_]vk.VkFormat{ vk.VK_FORMAT_B8G8R8A8_UNORM, vk.VK_FORMAT_B8G8R8A8_SRGB }) |candidate| {
            for (formats[0..format_count]) |available| {
                if (available.colorSpace == vk.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR and available.format == candidate) {
                    chosen = candidate;
                    break;
                }
            }
            if (chosen != vk.VK_FORMAT_UNDEFINED) break;
        }
        if (chosen == vk.VK_FORMAT_UNDEFINED) return error.FormatUnavailable;
        const ci: vk.VkSwapchainCreateInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR,
            .surface = self.surface,
            .minImageCount = plan.requested,
            .imageFormat = chosen,
            .imageColorSpace = vk.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR,
            .imageExtent = .{ .width = size.width, .height = size.height },
            .imageArrayLayers = 1,
            .imageUsage = vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT,
            .imageSharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
            .preTransform = caps.currentTransform,
            .compositeAlpha = vk.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR,
            .presentMode = vk.VK_PRESENT_MODE_FIFO_KHR,
            .clipped = vk.VK_TRUE,
            .oldSwapchain = self.swapchain,
        };
        // Old swapchain is retired by the attempt, even if creation fails.
        // All past present fences have retired; no image remains acquired.
        self.peak_reserved_payload_bytes = @max(self.peak_reserved_payload_bytes, plan.reserved_bytes);
        const old = self.swapchain;
        self.swapchain = null;
        self.image_count = 0;
        self.extent = .{ .width = 0, .height = 0 };
        self.format = vk.VK_FORMAT_UNDEFINED;
        self.images = @splat(null);
        defer if (old != null) vk.vkDestroySwapchainKHR(device.logical, old, null);
        var replacement: vk.VkSwapchainKHR = null;
        try checked(vk.vkCreateSwapchainKHR(device.logical, &ci, null, &replacement));
        errdefer vk.vkDestroySwapchainKHR(device.logical, replacement, null);
        var actual: u32 = 0;
        try checked(vk.vkGetSwapchainImagesKHR(device.logical, replacement, &actual, null));
        try plan.accept(actual);
        var images: [max_images]vk.VkImage = @splat(null);
        try checked(vk.vkGetSwapchainImagesKHR(device.logical, replacement, &actual, &images));
        try plan.accept(actual);
        self.images = images;
        self.swapchain = replacement;
        self.image_count = actual;
        self.extent = size;
        self.format = chosen;
        self.generation += 1;
        self.suboptimal = false;
    }

    fn present(self: *Wsi, impl: *State) Error!PresentOutcome {
        const device = &impl.device;
        const target = impl.target();
        try self.configure(device, target.extent);
        // Fences are reset before acquisition where possible, so any
        // failure cannot create an unrepresented acquired obligation.
        const fences = [_]vk.VkFence{ impl.fence, self.present_fence };
        try checked(vk.vkResetFences(device.logical, fences.len, &fences));
        var index: u32 = 0;
        const acquired = vk.vkAcquireNextImageKHR(device.logical, self.swapchain, timeout_ns, self.available, null, &index);
        if (acquired == vk.VK_ERROR_OUT_OF_DATE_KHR) {
            self.suboptimal = true;
            return error.SwapchainOutOfDate;
        }
        if (acquired != vk.VK_SUBOPTIMAL_KHR) try checked(acquired);
        self.phase = .acquired;
        self.acquired_index = index;
        self.suboptimal = acquired == vk.VK_SUBOPTIMAL_KHR;
        if (index >= self.image_count) {
            self.phase = .unknown;
            return error.PresentationRetirementUnknown;
        }
        // No queue work has been submitted by these recording calls.
        // A failure still owns the acquired image and acquire semaphore.
        try checked(vk.vkResetCommandBuffer(impl.command, 0));
        const begin_info: vk.VkCommandBufferBeginInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
            .flags = vk.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
        };
        try checked(vk.vkBeginCommandBuffer(impl.command, &begin_info));
        var barrier: vk.VkImageMemoryBarrier = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .oldLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
            .newLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
            .dstAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT,
            .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .image = self.images[index],
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        vk.vkCmdPipelineBarrier(impl.command, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, &barrier);
        const region: vk.VkImageCopy = .{
            .srcSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
            .dstSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
            .extent = .{ .width = target.extent.width, .height = target.extent.height, .depth = 1 },
        };
        vk.vkCmdCopyImage(impl.command, target.image.handle, vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, self.images[index], vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
        barrier.srcAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT;
        barrier.dstAccessMask = 0;
        barrier.oldLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        barrier.newLayout = vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
        vk.vkCmdPipelineBarrier(impl.command, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, null, 0, null, 1, &barrier);
        try checked(vk.vkEndCommandBuffer(impl.command));
        const stage: vk.VkPipelineStageFlags = vk.VK_PIPELINE_STAGE_TRANSFER_BIT;
        const copy_submit: vk.VkSubmitInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .waitSemaphoreCount = 1,
            .pWaitSemaphores = &self.available,
            .pWaitDstStageMask = &stage,
            .commandBufferCount = 1,
            .pCommandBuffers = &impl.command,
            .signalSemaphoreCount = 1,
            .pSignalSemaphores = &self.finished,
        };
        try self.submit(impl, &copy_submit, impl.fence, .copy_submitted);
        const present_fence: vk.VkSwapchainPresentFenceInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_FENCE_INFO_KHR,
            .swapchainCount = 1,
            .pFences = &self.present_fence,
        };
        const info: vk.VkPresentInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_PRESENT_INFO_KHR,
            // zig-audit: acknowledge ptr_cast
            // reason: Exact standardized presentation fence chain.
            .pNext = @ptrCast(&present_fence),
            .waitSemaphoreCount = 1,
            .pWaitSemaphores = &self.finished,
            .swapchainCount = 1,
            .pSwapchains = &self.swapchain,
            .pImageIndices = &index,
        };
        const presented = vk.vkQueuePresentKHR(device.queue, &info);
        switch (classifyPresent(presented)) {
            .accepted, .rejected => {
                self.present_result = presented;
                self.phase = .present_enqueued;
                return (try self.recover(impl)).?;
            },
            .refused => return if (presented == vk.VK_ERROR_OUT_OF_HOST_MEMORY) error.HostMemoryExhausted else error.DeviceMemoryExhausted,
            .lost => return error.DeviceLost,
            .unknown => {
                self.phase = .unknown;
                return error.PresentationRetirementUnknown;
            },
        }
    }
    fn submit(self: *Wsi, impl: *State, info: *const vk.VkSubmitInfo, fence: vk.VkFence, next: Phase) Error!void {
        const result = vk.vkQueueSubmit(impl.device.queue, 1, info, fence);
        switch (result) {
            vk.VK_SUCCESS => self.phase = next,
            vk.VK_ERROR_OUT_OF_HOST_MEMORY, vk.VK_ERROR_OUT_OF_DEVICE_MEMORY, vk.VK_ERROR_DEVICE_LOST => try checked(result),
            else => {
                self.phase = .unknown;
                return error.PresentationRetirementUnknown;
            },
        }
    }

    // The exact phase identifies which semaphore is still ours. A refused
    // present has not consumed the copy-finished semaphore. A refused copy
    // has not consumed the acquire semaphore. Drain either without drawing.
    fn recover(self: *Wsi, impl: *State) Error!?PresentOutcome {
        const device = impl.device.logical;
        switch (self.phase) {
            .idle => return null,
            .lost => return error.DeviceLost,
            .unknown => return error.PresentationRetirementUnknown,
            .present_enqueued => {
                const fences = [_]vk.VkFence{ impl.fence, self.present_fence };
                try checked(vk.vkWaitForFences(device, fences.len, &fences, vk.VK_TRUE, timeout_ns));
                self.phase = .idle;
                self.suboptimal = self.suboptimal or self.present_result == vk.VK_SUBOPTIMAL_KHR or self.present_result == vk.VK_ERROR_OUT_OF_DATE_KHR;
                if (self.present_result == vk.VK_ERROR_SURFACE_LOST_KHR) self.surface_lost = true;
                switch (self.present_result) {
                    vk.VK_SUCCESS, vk.VK_SUBOPTIMAL_KHR => return .{ .accepted = .{
                        .presentation = self.id,
                        .extent = self.extent,
                        .image_count = self.image_count,
                        .format = self.format,
                        .generation = self.generation,
                        .image_index = self.acquired_index,
                        .suboptimal = self.suboptimal,
                    } },
                    else => {
                        const rejection: PresentRejection = .{
                            .presentation = self.id,
                            .reason = switch (self.present_result) {
                                vk.VK_ERROR_OUT_OF_DATE_KHR => .out_of_date,
                                vk.VK_ERROR_SURFACE_LOST_KHR => .surface_lost,
                                vk.VK_ERROR_FULL_SCREEN_EXCLUSIVE_MODE_LOST_EXT => .full_screen_lost,
                                vk.VK_ERROR_PRESENT_TIMING_QUEUE_FULL_EXT => .timing_queue_full,
                                // zig-audit: acknowledge unreachable
                                // reason: Only accepted or rejected enqueues enter this phase.
                                else => unreachable,
                            },
                            .generation = self.generation,
                            .image_index = self.acquired_index,
                        };
                        return .{ .rejected = rejection };
                    },
                }
            },
            .acquired, .copy_submitted => {
                // No other work may use the presentation fence. If the
                // copy was submitted, its signal covers the acquire wait
                // and all image writes. The cancellation wait is empty.
                const semaphore = if (self.phase == .acquired) self.available else self.finished;
                const stage: vk.VkPipelineStageFlags = vk.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
                const drain: vk.VkSubmitInfo = .{
                    .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO,
                    .waitSemaphoreCount = 1,
                    .pWaitSemaphores = &semaphore,
                    .pWaitDstStageMask = &stage,
                };
                try checked(vk.vkResetFences(device, 1, &self.present_fence));
                // Copy-fence completion is implied by queue order of the
                // later wait-only fence, which covers all earlier submits.
                try self.submit(impl, &drain, self.present_fence, .cancellation_submitted);
            },
            .cancellation_submitted, .release_ready => {},
        }
        if (self.phase == .cancellation_submitted) {
            try checked(vk.vkWaitForFences(device, 1, &self.present_fence, vk.VK_TRUE, timeout_ns));
            self.phase = .release_ready;
        }
        std.debug.assert(self.phase == .release_ready);
        const info: vk.VkReleaseSwapchainImagesInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_RELEASE_SWAPCHAIN_IMAGES_INFO_KHR,
            .swapchain = self.swapchain,
            .imageIndexCount = 1,
            .pImageIndices = &self.acquired_index,
        };
        const result = self.release_images.?(device, &info);
        if (result != vk.VK_SUCCESS) {
            // No copy, wait or prior presentation still uses this chain.
            // Release failure does not justify retrying an ambiguous image
            // acquisition. Retire the entire swapchain instead.
            vk.vkDestroySwapchainKHR(device, self.swapchain, null);
            self.swapchain = null;
            self.image_count = 0;
            self.images = @splat(null);
            self.extent = .{ .width = 0, .height = 0 };
            self.format = vk.VK_FORMAT_UNDEFINED;
            self.surface_lost = result == vk.VK_ERROR_SURFACE_LOST_KHR;
            self.phase = .idle;
            try checked(result);
        }
        self.phase = .idle;
        return null;
    }

    fn noteError(self: *Wsi, impl: *State, err: Error) void {
        if (err == error.DeviceLost) {
            self.phase = .lost;
            impl.failed = true;
            impl.target().ready = false;
        } else if (err == error.SurfaceLost) {
            self.surface_lost = true;
        } else if (self.phase == .unknown) {
            impl.failed = true;
        }
    }
};

fn transferRequiredCapacity(options: Options, extent: render.Extent, pixel_bytes: usize) usize {
    const mapping_bytes = @as(usize, options.mapping_coordinates) * 4;
    const work = if (options.compute_tiles)
        Tiles.workBytes(options, extent) + options.overlap_upload_bytes
    else
        mapping_bytes;
    return @max(pixel_bytes, options.max_texture_bytes, options.reserve_transfer_bytes, work + options.cold_upload_bytes);
}

fn transferInitialCapacity(options: Options, limit: usize) usize {
    return if (options.reserve_transfer_bytes != 0) options.reserve_transfer_bytes else @min(limit, 1024 * 1024);
}

const ActiveList = struct {
    serial: u64,
    extent: render.Extent,
    export_id: ?ExportId = null,
    load: ?Load = null,
    transparent: bool = false,
    used: usize = 0,
    coordinates: u32 = 0,
    axis_count: usize = 0,
    has_rounding: bool = false,
    overlap: bool = false,
    work: ?Tiles.Work = null,
    upload: ?struct { slot: u32, bytes: usize } = null,
    // Exact unselected targets borrowed by admitted sample commands.
    // Target mutation is already excluded until this list/fence retires.
    sampled_targets: u64 = 0,
    // Indices into the bounded source list, not a second texture registry.
    imported_reads: u32 = 0,
    group_space: GroupSpace = .{},
};

const GroupSpace = struct {
    x: u32 = 0,
    y: u32 = 0,
    height: u32 = 0,

    fn reserve(self: *GroupSpace, extent: render.Extent, width: u32, height: u32) Error!render.Rect {
        std.debug.assert(width != 0 and height != 0);
        if (width > extent.width or height > extent.height) return error.GroupBudget;
        var next = self.*;
        if (width > extent.width - next.x) {
            next.x = 0;
            next.y += next.height;
            next.height = 0;
        }
        if (height > extent.height - next.y) return error.GroupBudget;
        const rect: render.Rect = .{ .x = @intCast(next.x), .y = @intCast(next.y), .width = width, .height = height };
        next.x += width;
        next.height = @max(next.height, height);
        self.* = next;
        return rect;
    }
};

const ForeignRead = struct {
    binding: ?*DmaBufBinding,
    storage: render.dmabuf.StorageIdentity,
    acquire: vk.VkSemaphore,
    wait_pending: bool = true,
};

/// GPU texture semantics distinguish uploaded pixels from external storage.
pub const TextureFormat = union(enum) {
    pixels: render.PixelFormat,
    dmabuf: DmaBufFormat,

    // Shared by general texture samples and integral mask runs.
    fn sampleCode(self: TextureFormat) u32 {
        return switch (self) {
            .pixels => |pixels| switch (pixels) {
                .xrgb8888 => 0,
                .rgba8 => 1,
                .alpha8 => 2,
                .argb8888_premultiplied => 3,
            },
            .dmabuf => |external| switch (external) {
                .xrgb8888 => 0,
                .argb8888_premultiplied, .abgr8888_premultiplied => 3,
            },
        };
    }

    fn bytesPerPixel(self: TextureFormat) usize {
        return switch (self) {
            .pixels => |pixels| pixels.bytesPerPixel(),
            .dmabuf => 4,
        };
    }
};

/// Retained image slot consumed by admitted raster recordings.
pub const Resource = struct {
    generation: u64,
    extent: render.Extent,
    format: TextureFormat,
    image: Image,
    set: vk.VkDescriptorSet,
    ready: bool = false,
    staged: bool = false,
    foreign: if (dmabuf_enabled) ?ForeignRead else void = if (dmabuf_enabled) null else {},

    fn payload(self: Resource) usize {
        return @as(usize, self.extent.width) * self.extent.height * self.format.bytesPerPixel();
    }
};
const Registry = render.texture_registry.Table(Resource);
const ColdUploads = struct {
    const Entry = struct { slot: u32, offset: usize, bytes: usize };
    bytes: []u8 = &.{},
    entries: []Entry = &.{},
    count: usize = 0,
    used: usize = 0,

    fn init(allocator: std.mem.Allocator, capacity: usize, textures: u32) std.mem.Allocator.Error!ColdUploads {
        var self: ColdUploads = .{};
        if (capacity == 0) return self;
        self.bytes = try allocator.alloc(u8, capacity);
        errdefer allocator.free(self.bytes);
        self.entries = try allocator.alloc(Entry, textures);
        return self;
    }

    fn deinit(self: *ColdUploads, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        allocator.free(self.bytes);
    }

    fn admit(self: *const ColdUploads, source: render.PixelView) Error!usize {
        try source.validate();
        if (source.extent.width > max_sample_side or source.extent.height > max_sample_side) return error.InvalidExtent;
        const bytes = @as(usize, source.extent.width) * source.extent.height * source.format.bytesPerPixel();
        if (self.count == self.entries.len or bytes > self.bytes.len - self.used) return error.TextureBudget;
        const aligned = std.mem.alignForward(usize, bytes, 4);
        if (aligned > self.bytes.len - self.used) return error.TextureBudget;
        return aligned;
    }

    fn append(self: *ColdUploads, slot: u32, source: render.PixelView, aligned: usize) void {
        const row_bytes = @as(usize, source.extent.width) * source.format.bytesPerPixel();
        const size = row_bytes * source.extent.height;
        std.debug.assert(self.count < self.entries.len and aligned >= size and aligned <= self.bytes.len - self.used);
        const dst = self.bytes[self.used..][0..aligned];
        for (0..source.extent.height) |row| {
            @memcpy(dst[row * row_bytes ..][0..row_bytes], source.pixels[row * source.stride_bytes ..][0..row_bytes]);
        }
        @memset(dst[size..], 0);
        self.entries[self.count] = .{ .slot = slot, .offset = self.used, .bytes = aligned };
        self.count += 1;
        self.used += aligned;
    }

    fn cancel(self: *ColdUploads, slot: u32) void {
        for (self.entries[0..self.count], 0..) |entry, index| {
            if (entry.slot != slot) continue;
            // Only idle, unsubmitted initializations may be canceled.
            // Compact both records and copied bytes, immediately recovering
            // the budget. No pending GPU operation refers to this arena.
            const tail = entry.offset + entry.bytes;
            std.mem.copyForwards(u8, self.bytes[entry.offset..][0 .. self.used - tail], self.bytes[tail..self.used]);
            for (index..self.count - 1) |i| {
                self.entries[i] = self.entries[i + 1];
                self.entries[i].offset -= entry.bytes;
            }
            self.count -= 1;
            self.used -= entry.bytes;
            return;
        }
        // zig-audit: acknowledge unreachable
        // reason: A staged live resource must own one exact batch entry.
        unreachable;
    }
};

const Pending = union(enum) { none, draw, readback, upload: u32, cold, export_write: u32 };

const TargetImage = struct {
    slot: u32,
    generation: u64,
    extent: render.Extent,
    payload_bytes: usize,
    image: Image,
    ready: bool = false,
    wsi: if (wsi_enabled) ?Wsi else void = if (wsi_enabled) null else {},
};

const State = struct {
    allocator: std.mem.Allocator,
    options: Options,
    device: Device,
    // The initial slot is inline; single-target owners pay no table
    // allocation. Additional slots are allocated once at construction.
    initial_target: ?TargetImage = null,
    extra_targets: []?TargetImage = &.{},
    selected_target: ?*TargetImage = null,
    next_target_generation: u64 = 2,
    target_bytes: u64 = 0,
    target_count: u32 = 0,
    group_image: ?Image = null,
    pass: vk.VkRenderPass = null,
    preserve_pass: vk.VkRenderPass = null,
    transfer: Transfer = .{},
    transfer_limit: u64 = 0,
    resources: Registry,
    prepared: []Prepared = &.{},
    axes: []MappedAxes = &.{},
    list: ?ActiveList = null,
    next_list_serial: u64 = 1,
    // Dedicated bytes or the complete reserved arena, never both.
    texture_commitment: u64 = 0,
    texture_memory: TextureMemory = .{},
    usage: render.Usage = .{ .textures = 0, .texture_bytes = 0 },
    sampling: Raster = .{},
    tiles: Tiles = .{},
    cold: ColdUploads = .{},
    pool: vk.VkCommandPool = null,
    command: vk.VkCommandBuffer = null,
    fence: vk.VkFence = null,
    pending: Pending = .none,
    exports: if (dmabuf_enabled) []?export_image.Image else void = if (dmabuf_enabled) &.{} else {},
    export_bytes: u64 = 0,
    export_count: u32 = 0,
    idle_imports: std.DoublyLinkedList = .{},
    idle_import_count: u32 = 0,
    idle_import_bytes: u64 = 0,
    import_count: u32 = 0,
    import_bytes: u64 = 0,
    import_slots: if (dmabuf_enabled) [max_imports]u32 else void = if (dmabuf_enabled) undefined else {},
    next_export_generation: u64 = 1,
    next_export_serial: u64 = 1,
    next_wsi_serial: u64 = 1,
    wsi_budget: u64 = 0,
    failed: bool = false,

    fn prepareTiles(impl: *State, command_count: usize, coordinate_count: u32, load: Load) Error!Tiles.Work {
        const active = impl.list.?;
        const capacity = Tiles.workBytes(impl.options, active.extent) / 4;
        std.debug.assert(capacity * 4 <= impl.transfer_limit);
        return impl.tiles.prepare(active.extent, capacity, command_count, coordinate_count, impl.axes[0..active.axis_count], load);
    }

    fn recordDispatch(impl: *State, prepared: Tiles.Work, destination: ?*export_image.Image) Error!void {
        // Only cached RAM is prepared while the previous dispatch is live.
        // The exact fence protects the shared GPU-visible allocation.
        const used_bytes = prepared.used_words * 4;
        const upload = impl.list.?.upload;
        const upload_bytes = if (upload) |u| u.bytes else 0;
        const cold_end = used_bytes + impl.cold.used;
        try impl.ensureTransfer(cold_end + upload_bytes);
        if (destination) |entry| impl.bindTarget(entry.render_view, impl.transfer, false);
        {
            // zig-audit: acknowledge anyopaque
            // reason: Vulkan maps the coherent transfer allocation through void**.
            var mapped: ?*anyopaque = null;
            checked(vk.vkMapMemory(impl.device.logical, impl.transfer.memory, 0, cold_end + upload_bytes, 0, &mapped)) catch |err| {
                if (err == error.DeviceLost) impl.failed = true;
                return err;
            };
            defer vk.vkUnmapMemory(impl.device.logical, impl.transfer.memory);
            // zig-audit: acknowledge ptr_cast
            // reason: The mapped span is exactly the admitted combined payload.
            const ptr: [*]u8 = @ptrCast(mapped orelse return error.VulkanFailure);
            @memcpy(ptr[0..used_bytes], std.mem.sliceAsBytes(impl.tiles.work[0..prepared.used_words]));
            @memcpy(ptr[used_bytes..cold_end], impl.cold.bytes[0..impl.cold.used]);
            @memcpy(ptr[cold_end..][0..upload_bytes], impl.tiles.upload[0..upload_bytes]);
        }
        try impl.begin();
        if (destination == null) impl.target().ready = false;
        impl.recordCold(used_bytes);
        if (upload) |u| {
            const resource = &impl.resources.slots[u.slot].?;
            impl.recordUpload(resource, .{ .x = 0, .y = 0 }, resource.extent, cold_end);
        }
        impl.transitionSampledTargets(true);
        const preserving = prepared.push.preserve != 0;
        const reuse = destination != null and destination.?.serial != null;
        std.debug.assert(!preserving or destination == null);
        const before: vk.VkImageMemoryBarrier = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .srcAccessMask = if (preserving) vk.VK_ACCESS_MEMORY_READ_BIT | vk.VK_ACCESS_MEMORY_WRITE_BIT else 0,
            .dstAccessMask = @as(vk.VkAccessFlags, vk.VK_ACCESS_SHADER_WRITE_BIT) | (if (preserving) @as(vk.VkAccessFlags, vk.VK_ACCESS_SHADER_READ_BIT) else 0),
            .oldLayout = if (preserving) vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL else if (reuse) vk.VK_IMAGE_LAYOUT_GENERAL else vk.VK_IMAGE_LAYOUT_UNDEFINED,
            .newLayout = vk.VK_IMAGE_LAYOUT_GENERAL,
            .srcQueueFamilyIndex = if (reuse) vk.VK_QUEUE_FAMILY_FOREIGN_EXT else vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = if (reuse) impl.device.family else vk.VK_QUEUE_FAMILY_IGNORED,
            .image = if (destination) |entry| entry.image else impl.target().image.handle,
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        vk.vkCmdPipelineBarrier(impl.command, if (preserving) vk.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT else vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, 0, 0, null, 0, null, 1, &before);
        const push = prepared.push;
        const cells = Tiles.grid(.{ .width = push.width, .height = push.height });
        vk.vkCmdBindPipeline(impl.command, vk.VK_PIPELINE_BIND_POINT_COMPUTE, if (destination != null) impl.tiles.export_pipeline else if (impl.list.?.has_rounding) impl.tiles.rounded_pipeline else impl.tiles.pipeline);
        vk.vkCmdBindDescriptorSets(impl.command, vk.VK_PIPELINE_BIND_POINT_COMPUTE, impl.tiles.layout, 0, 1, &impl.tiles.set, 0, null);
        vk.vkCmdPushConstants(impl.command, impl.tiles.layout, vk.VK_SHADER_STAGE_COMPUTE_BIT, 0, @sizeOf(Tiles.Push), &push);
        if (!preserving) {
            vk.vkCmdDispatch(impl.command, cells.width, cells.height, 1);
        } else if (push.active_count != 0) {
            // Even the maximum 4096-square target fits the already
            // admitted two-dimensional workgroup limits.
            const columns = @min(cells.width, push.active_count);
            vk.vkCmdDispatch(impl.command, columns, (push.active_count + columns - 1) / columns, 1);
        }
        var after = before;
        after.srcAccessMask = @as(vk.VkAccessFlags, vk.VK_ACCESS_SHADER_WRITE_BIT) | (if (preserving) @as(vk.VkAccessFlags, vk.VK_ACCESS_SHADER_READ_BIT) else 0);
        after.oldLayout = vk.VK_IMAGE_LAYOUT_GENERAL;
        if (destination != null) {
            after.srcQueueFamilyIndex = impl.device.family;
            after.dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_FOREIGN_EXT;
            after.dstAccessMask = 0;
            vk.vkCmdPipelineBarrier(impl.command, vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, null, 0, null, 1, &after);
        } else {
            after.dstAccessMask = vk.VK_ACCESS_TRANSFER_READ_BIT;
            after.newLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
            vk.vkCmdPipelineBarrier(impl.command, vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, &after);
        }
        impl.transitionSampledTargets(false);
    }

    fn targetSlot(self: *State, index: u32) *?TargetImage {
        std.debug.assert(index < self.options.max_targets);
        return if (index == 0) &self.initial_target else &self.extra_targets[index - 1];
    }

    fn target(self: *State) *TargetImage {
        // Slot storage never moves and a selected entry cannot be retired.
        // This exact pointer is the selection authority, not a second index.
        return self.selected_target.?;
    }

    fn lookupTarget(self: *State, id: TargetId) Error!*TargetImage {
        if (id.owner_identity != self.resources.identity) return error.WrongOwner;
        if (id.slot >= self.options.max_targets) return error.StaleTarget;
        if (self.targetSlot(id.slot).*) |*entry| {
            if (entry.generation == id.generation) return entry;
        }
        return error.StaleTarget;
    }

    fn targetId(self: *const State, entry: *const TargetImage) TargetId {
        return .{ .owner_identity = self.resources.identity, .slot = entry.slot, .generation = entry.generation };
    }

    fn selectedWsi(self: *State) ?*Wsi {
        if (comptime !wsi_enabled) return null;
        const entry = self.selected_target orelse return null;
        if (entry.wsi) |*wsi| return wsi;
        return null;
    }

    // Selection cannot change until the selected binding's shared-lane
    // obligations retire. Parked bindings are necessarily idle.
    fn wsiBusy(self: *State) bool {
        if (comptime !wsi_enabled) return false;
        const wsi = self.selectedWsi() orelse return false;
        return wsi.phase != .idle;
    }

    fn lookupWsi(self: *State, id: PresentationId) Error!*Wsi {
        if (comptime !wsi_enabled) return error.PresentationUnavailable;
        const entry = self.lookupTarget(id.target) catch |err| switch (err) {
            error.StaleTarget => return error.StalePresentation,
            else => return err,
        };
        if (entry.wsi) |*wsi| if (wsi.id.serial == id.serial) return wsi;
        return error.StalePresentation;
    }

    fn wsiUsage(self: *State) Error!PresentationUsage {
        var result: PresentationUsage = .{ .limit_bytes = self.wsi_budget };
        if (comptime !wsi_enabled) return result;
        for (0..self.options.max_targets) |index| {
            const entry = self.targetSlot(@intCast(index)).* orelse continue;
            const wsi = entry.wsi orelse continue;
            result.count += 1;
            result.reserved_bytes += wsi.handles.limits.max_live_payload_bytes;
            result.payload_bytes += try swapchainPayload(wsi.extent, wsi.image_count);
        }
        return result;
    }

    fn attach(self: *State, entry: *TargetImage, handles: WaylandSurface, seed: bool) Error!PresentationId {
        if (comptime !wsi_enabled) return error.PresentationUnavailable;
        if (!self.device.presentation_capable) return error.PresentationUnavailable;
        if (entry.wsi != null) return error.PresentationBound;
        try handles.limits.validate();
        if (self.next_wsi_serial == std.math.maxInt(u64)) return error.IdentityExhausted;
        const usage = try self.wsiUsage();
        if (handles.limits.max_live_payload_bytes > self.wsi_budget - usage.reserved_bytes) return error.SwapchainBudget;
        for (0..self.options.max_targets) |index| {
            const live = self.targetSlot(@intCast(index)).* orelse continue;
            const wsi = live.wsi orelse continue;
            if (wsi.handles.display != handles.display) return error.PresentationConnection;
            if (wsi.handles.surface == handles.surface) return error.PresentationBound;
        }
        const surface = if (seed) self.device.seed_surface else try self.device.createSurface(handles);
        errdefer if (!seed) vk.vkDestroySurfaceKHR(self.device.instance, surface, null);
        if (!seed) try self.device.admitSurface(handles, surface);
        const id: PresentationId = .{ .target = self.targetId(entry), .serial = self.next_wsi_serial };
        entry.wsi = try Wsi.init(&self.device, handles, id, surface);
        if (seed) self.device.seed_surface = null;
        self.next_wsi_serial += 1;
        return id;
    }

    fn targetPayload(self: *State, size: render.Extent) Error!usize {
        try size.validate();
        if (self.options.compute_tiles) {
            if (size.width > 4096 or size.height > 4096) return error.InvalidExtent;
            try Tiles.validateExtent(&self.device, size);
        }
        if (self.options.max_textures != 0 and (size.width > max_sample_side or size.height > max_sample_side))
            return error.InvalidExtent;
        const pixels = std.math.mul(usize, size.width, size.height) catch return error.ArithmeticOverflow;
        return std.math.mul(usize, pixels, 4) catch return error.ArithmeticOverflow;
    }

    fn textureAllocationCount(self: *const State) u64 {
        return if (self.texture_memory.capacity != 0) 1 else self.usage.textures;
    }

    fn imageAllocationCount(self: *const State) u64 {
        return self.textureAllocationCount() + self.target_count + self.export_count + @intFromBool(self.group_image != null);
    }

    fn invalidateExportSource(self: *State, source: vk.VkImage) void {
        if (comptime dmabuf_enabled) {
            for (self.exports) |*slot| {
                if (slot.*) |*entry| entry.invalidateSource(source);
            }
        }
    }

    fn checkExportResult(self: *State, result: vk.VkResult) Error!void {
        if (result == vk.VK_ERROR_DEVICE_LOST) self.failed = true;
        try checked(result);
    }

    fn lookupExport(self: *State, id: ExportId) Error!*export_image.Image {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        if (id.owner_identity != self.resources.identity) return error.WrongOwner;
        if (id.slot >= self.exports.len) return error.StaleExport;
        if (self.exports[id.slot]) |*entry| if (entry.generation == id.generation) return entry;
        return error.StaleExport;
    }

    // Other allocation classes can require driver-specific padding.
    // Release idle residency before computing their available budget.
    fn discardIdleImports(self: *State) void {
        if (comptime !dmabuf_enabled) return;
        while (self.idle_imports.first) |node| {
            const binding: *DmaBufBinding = @fieldParentPtr("link", node);
            var image = binding.take();
            image.deinit(self.device.logical);
        }
        std.debug.assert(self.idle_import_count == 0);
        std.debug.assert(self.idle_import_bytes == 0);
    }

    fn targetBudget(self: *const State) u64 {
        return self.options.max_allocation_bytes - self.target_bytes - self.transfer.bytes - self.texture_commitment - self.export_bytes - self.import_bytes - self.idle_import_bytes;
    }

    // The old allocation stays live and charged until its replacement
    // is bound. No recorded submission may still reference the old buffer.
    fn ensureTransfer(self: *State, required: u64) Error!void {
        if (required <= self.transfer.capacity) return;
        if (required > self.transfer_limit) return error.MemoryBudget;
        std.debug.assert(self.pending == .none);
        std.debug.assert(!self.wsiBusy());
        self.discardIdleImports();
        const count = self.imageAllocationCount() + 2;
        if (count > self.device.properties.limits.maxMemoryAllocationCount) return error.MemoryBudget;
        const budget = self.targetBudget();
        if (required > budget) return error.MemoryBudget;
        const rounded = @min(
            std.math.ceilPowerOfTwo(u64, required) catch required,
            self.transfer_limit,
        );
        const capacity = if (rounded <= budget) rounded else required;
        const mapped = self.options.mapping_coordinates != 0 or self.options.compute_tiles;
        const next = Transfer.init(&self.device, capacity, budget, mapped) catch |err| {
            if (err == error.DeviceLost) self.failed = true;
            return err;
        };
        self.bindTarget(self.target().image.view, next, true);
        self.transfer.deinit(self.device.logical);
        self.transfer = next;
    }

    fn checkTargetCapacity(self: *const State, size: render.Extent, bytes: usize) Error!void {
        if (transferRequiredCapacity(self.options, size, bytes) > self.transfer_limit) return error.MemoryBudget;
        if (self.options.compute_tiles and Tiles.workBytes(self.options, size) / 4 > self.tiles.work.len) return error.MappingBudget;
    }

    fn newTargetImage(self: *State, size: render.Extent, budget: u64) Error!Image {
        var image = Image.init(&self.device, size, budget, .{ .target = .{ .composite = self.options.composite, .sampled = self.options.sample_targets } }, self.options.compute_tiles, null) catch |err| {
            if (err == error.DeviceLost) self.failed = true;
            return err;
        };
        errdefer image.deinit(self.device.logical);
        if (!self.options.compute_tiles) {
            image.createFramebuffer(self.device.logical, size, self.pass) catch |err| {
                if (err == error.DeviceLost) self.failed = true;
                return err;
            };
        }
        return image;
    }

    fn bindTarget(self: *State, view: vk.VkImageView, transfer: Transfer, replace_transfer: bool) void {
        if (self.options.compute_tiles) {
            self.tiles.bindTarget(self.device.logical, view, transfer);
        } else if (self.options.composite or (replace_transfer and self.options.mapping_coordinates != 0)) {
            const coordinates: ?vk.VkDescriptorBufferInfo = if (self.options.mapping_coordinates != 0) .{
                .buffer = transfer.buffer,
                .range = @min(transfer.capacity, @as(u64, self.options.mapping_coordinates) * 4),
            } else null;
            self.sampling.bindFrame(self.device.logical, if (self.options.composite) view else null, coordinates);
            if (replace_transfer) if (self.group_image) |image| self.sampling.bindGroupFrame(self.device.logical, image.view, coordinates);
        }
    }

    fn deinit(self: *State) void {
        std.debug.assert(self.pending == .none and self.import_count == 0);
        self.discardIdleImports();
        const device = self.device.logical;
        if (wsi_enabled) {
            if (self.initial_target) |*entry| if (entry.wsi) |*wsi| wsi.deinit(&self.device);
            for (self.extra_targets) |*slot| {
                if (slot.*) |*entry| if (entry.wsi) |*wsi| wsi.deinit(&self.device);
            }
        }
        if (dmabuf_enabled) {
            std.debug.assert(self.export_count == 0);
            self.allocator.free(self.exports);
        }
        if (self.fence != null) vk.vkDestroyFence(device, self.fence, null);
        if (self.pool != null) vk.vkDestroyCommandPool(device, self.pool, null);
        self.sampling.deinit(device);
        self.tiles.deinit(self.allocator, device);
        self.cold.deinit(self.allocator);
        for (self.resources.slots) |*slot| {
            if (slot.*) |*resource| resource.image.deinit(device);
        }
        self.texture_memory.deinit(self.allocator, device);
        self.resources.deinit(self.allocator);
        self.allocator.free(self.axes);
        self.allocator.free(self.prepared);
        self.transfer.deinit(device);
        if (self.group_image) |*image| image.deinit(device);
        if (self.initial_target) |*entry| entry.image.deinit(device);
        for (self.extra_targets) |*slot| {
            if (slot.*) |*entry| entry.image.deinit(device);
        }
        self.allocator.free(self.extra_targets);
        if (self.preserve_pass != null) vk.vkDestroyRenderPass(device, self.preserve_pass, null);
        if (self.pass != null) vk.vkDestroyRenderPass(device, self.pass, null);
        self.device.deinit();
        self.allocator.destroy(self);
    }

    fn checkTileExtent(self: *State, size: render.Extent) Error!void {
        if (size.width > 4096 or size.height > 4096) return error.InvalidExtent;
        try Tiles.validateExtent(&self.device, size);
        if (Tiles.workBytes(self.options, size) / 4 > self.tiles.work.len) return error.CommandBudget;
    }

    fn openList(self: *State, owner: *Offscreen, overlap: bool, export_id: ?ExportId) Error!Recording {
        if (self.list != null) return error.FrameActive;
        if (self.next_list_serial == std.math.maxInt(u64)) return error.IdentityExhausted;
        const extent = if (export_id) |id| blk: {
            const entry = try self.lookupExport(id);
            if (entry.render_view == null) return error.PresentationUnavailable;
            if (self.options.compute_tiles) try self.checkTileExtent(entry.info.extent);
            break :blk entry.info.extent;
        } else self.target().extent;
        const serial = self.next_list_serial;
        self.next_list_serial += 1;
        self.list = .{ .serial = serial, .extent = extent, .export_id = export_id, .overlap = overlap };
        return .{ .owner = owner, .owner_identity = self.resources.identity, .serial = serial };
    }

    // Reserve only after all fallible validation. The caller initializes
    // the returned command before any other list operation.
    fn reserveCommand(self: *State) Error!usize {
        const active = &self.list.?;
        if (active.load == null) return error.ImageUnavailable;
        if (active.used == self.options.max_commands) return error.CommandBudget;
        const command = active.used;
        active.used += 1;
        return command;
    }

    inline fn putCommand(self: *State, index: usize, op: Prepared) void {
        if (compute_enabled and self.options.compute_tiles) {
            self.tiles.encode(index, op);
        } else {
            self.prepared[index] = op;
        }
    }

    fn admitFill(self: *State, fill: Fill) Error!void {
        try fill.rect.validate();
        const visible = fill.rect.intersect(self.list.?.extent.bounds()) orelse return;
        self.putCommand(try self.reserveCommand(), .{ .fill = .{ .rect = visible, .color = fill.color } });
    }

    const TargetSample = struct {
        target: TargetId,
        source: ?render.Rect,
        destination: Destination,
        clip: ?render.Rect = null,
        rounded_clip: ?render.RoundedClip = null,
        filter: render.Filter,
        opacity: u8,
        tint: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 },
    };

    // Both source kinds use the same geometry and painter-order admission.
    // The texture specialization retains the original pointer-based lookup.
    const SampleKind = enum { texture, target };
    fn admitSample(self: *State, comptime kind: SampleKind, sample: if (kind == .texture) Sample else TargetSample, mask: ?bool) Error!void {
        const resource = if (kind == .texture) try self.resources.lookup(sample.texture) else try self.lookupTarget(sample.target);
        if (kind == .texture) {
            if (!resource.ready and !resource.staged) return error.TextureUnavailable;
            if (mask) |expected| {
                if ((resource.format == .pixels and resource.format.pixels == .alpha8) != expected) return error.FormatMismatch;
            }
        } else {
            if (resource == self.target()) return error.TargetActive;
            if (!resource.ready) return error.ImageUnavailable;
        }
        if (!self.options.composite and sample.opacity != 255) return error.CompositeUnavailable;
        if (sample.clip) |clip| try clip.validate();
        const rounded_clip = if (sample.rounded_clip) |clip| blk: {
            if (!self.options.composite) return error.CompositeUnavailable;
            if (self.options.compute_tiles and !self.options.rounded_geometry) return error.BackendUnavailable;
            break :blk try clip.project(self.list.?.extent);
        } else null;
        const transform: SourceTransform = if (kind == .texture) sample.transform else .normal;
        const fractional_source = if (kind == .texture) sample.fractional_source else null;
        const normalized: ?FractionalCrop = if (fractional_source) |region| blk: {
            if (sample.source != null) return error.InvalidSourceRegion;
            break :blk try FractionalCrop.init(resource.extent, region, transform);
        } else null;
        const crop = if (normalized) |region| region.bounds else try resource.extent.crop(sample.source);
        const oriented = transform.oriented(crop);
        const fractional = if (normalized) |region| region.fractional() else false;
        if (fractional and self.options.mapping_coordinates == 0) return error.MappingUnavailable;
        var entry: PreparedSample = .{
            .rect = undefined,
            .slot = if (kind == .texture) sample.texture.slot else self.options.max_textures + resource.slot,
            .mapping = .{
                .source = .{ crop.x, crop.y, @intCast(crop.width), @intCast(crop.height) },
                .destination = undefined,
                .linear_filter = @as(u32, @intFromBool(sample.filter == .linear)) | (@as(u32, @backingInt(transform)) << 16),
                .source_format = if (kind == .target) 0 else resource.format.sampleCode(),
                .opacity = sample.opacity,
                .tint = sample.tint.word(),
            },
        };
        // Normalize representable integral physical destinations without
        // charging a coordinate-table budget for the existing direct path.
        const selected_destination: Destination = if (sample.destination == .physical_fractional) blk: {
            const physical = sample.destination.physical_fractional;
            const maximum: f64 = std.math.maxInt(i32);
            const minimum: f64 = std.math.minInt(i32);
            if (!std.math.isFinite(physical.x) or !std.math.isFinite(physical.y) or
                !std.math.isFinite(physical.width) or !std.math.isFinite(physical.height) or
                physical.x < minimum or physical.y < minimum or physical.x > maximum or physical.y > maximum or
                physical.width < 0 or physical.height < 0 or physical.width > max_sample_side or physical.height > max_sample_side or
                physical.x + physical.width > maximum or physical.y + physical.height > maximum)
                return error.InvalidGeometry;
            if (physical.x == @trunc(physical.x) and physical.y == @trunc(physical.y) and
                physical.width == @trunc(physical.width) and physical.height == @trunc(physical.height))
                break :blk .{ .physical = .{
                    .x = @intFromFloat(physical.x),
                    .y = @intFromFloat(physical.y),
                    .width = @intFromFloat(physical.width),
                    .height = @intFromFloat(physical.height),
                } };
            break :blk sample.destination;
        } else sample.destination;
        var projection_for_axes: ?render.SamplingProjection = null;
        switch (selected_destination) {
            .physical => |physical| {
                try physical.validate();
                if (physical.width > max_sample_side or physical.height > max_sample_side) return error.InvalidGeometry;
                entry.rect = physical.intersect(self.list.?.extent.bounds()) orelse return;
                if (sample.clip) |clip| entry.rect = entry.rect.intersect(clip) orelse return;
                entry.mapping.destination = .{ physical.x, physical.y, @intCast(physical.width), @intCast(physical.height) };
                if (fractional) {
                    const extent = self.list.?.extent;
                    projection_for_axes = .{
                        .viewport = .{ .logical = extent, .physical = extent.bounds() },
                        .absolute = render.FractionalRect.fromRect(physical),
                        .visible = entry.rect,
                    };
                }
            },
            .physical_fractional => |physical| {
                if (self.options.mapping_coordinates == 0) return error.MappingUnavailable;
                const extent = self.list.?.extent;
                const root = try render.Geometry.root(extent, null);
                var projection = (try root.samplingProjection(extent, physical)) orelse return;
                if (sample.clip) |clip| projection.visible = projection.visible.intersect(clip) orelse return;
                entry.rect = projection.visible;
                projection_for_axes = projection;
            },
            .logical => |logical| {
                if (self.options.mapping_coordinates == 0) return error.MappingUnavailable;
                var projection = (try logical.geometry.samplingProjection(self.list.?.extent, logical.rect)) orelse return;
                if (sample.clip) |clip| projection.visible = projection.visible.intersect(clip) orelse return;
                entry.rect = projection.visible;
                if (!fractional and projection.integral != null and
                    projection.integral.?.width == oriented.width and projection.integral.?.height == oriented.height)
                {
                    const rect = projection.integral.?;
                    entry.mapping.destination = .{ rect.x, rect.y, @intCast(rect.width), @intCast(rect.height) };
                } else {
                    projection_for_axes = projection;
                }
            },
        }
        if (sample.rounded_clip != null) {
            const rounded = rounded_clip orelse return;
            entry.rect = entry.rect.intersect(rounded.visible) orelse return;
            const box = rounded.shape.bounds;
            entry.mapping.clip_bounds = .{ box.x, box.y, @intCast(box.width), @intCast(box.height) };
            entry.mapping.clip_curve = rounded.shape.clipCurve();
        }
        if (sample.opacity == 0) return;
        const command = try self.reserveCommand();
        if (projection_for_axes) |projection| {
            const visible = entry.rect;
            entry.mapping.destination = .{
                visible.x,                                        visible.y,
                @bitCast(visible.width | (visible.height << 16)), @intCast(self.list.?.coordinates),
            };
            entry.mapping.linear_filter |= 2;
            // Preserve late aggregate MappingBudget refusal. Once over
            // budget no submission can observe the omitted axes until clear.
            comptime std.debug.assert(max_commands * 2 * max_sample_side <= std.math.maxInt(i32));
            const active = &self.list.?;
            active.coordinates += visible.width + visible.height;
            if (active.coordinates <= self.options.mapping_coordinates) {
                std.debug.assert(active.axis_count < self.axes.len);
                var mapping = render.sampling_mapping.Mapping.init(projection.viewport, projection.absolute, oriented);
                if (fractional) {
                    const region = normalized.?;
                    mapping.horizontal.source_window = .{ .start = region.start[0], .span = region.span[0] };
                    mapping.vertical.source_window = .{ .start = region.start[1], .span = region.span[1] };
                }
                self.axes[active.axis_count] = .{
                    .mapping = mapping,
                    .x = @intCast(visible.x - projection.viewport.physical.x),
                    .y = @intCast(visible.y - projection.viewport.physical.y),
                };
                active.axis_count += 1;
            }
        }
        self.putCommand(command, .{ .sample = entry });
        if (entry.mapping.clip_curve != 0) self.list.?.has_rounding = true;
        if (kind == .target) self.list.?.sampled_targets |= @as(u64, 1) << @as(u6, @intCast(resource.slot));
        if (comptime dmabuf_enabled and kind == .texture) {
            if (resource.foreign != null) {
                const count = self.list.?.imported_reads;
                if (std.mem.indexOfScalar(u32, self.import_slots[0..count], sample.texture.slot) == null) {
                    std.debug.assert(count < self.import_count and count < max_imports);
                    self.import_slots[count] = sample.texture.slot;
                    self.list.?.imported_reads += 1;
                }
            }
        }
    }

    fn transitionImportedReads(self: *State, acquire: bool) void {
        if (comptime !dmabuf_enabled) return;
        for (self.import_slots[0..self.list.?.imported_reads]) |slot| {
            const resource = &self.resources.slots[slot].?;
            const barrier: vk.VkImageMemoryBarrier = .{
                .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
                .srcAccessMask = if (acquire) 0 else vk.VK_ACCESS_SHADER_READ_BIT,
                .dstAccessMask = if (acquire) vk.VK_ACCESS_SHADER_READ_BIT else 0,
                .oldLayout = if (acquire) vk.VK_IMAGE_LAYOUT_GENERAL else vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                .newLayout = if (acquire) vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL else vk.VK_IMAGE_LAYOUT_GENERAL,
                .srcQueueFamilyIndex = if (acquire) vk.VK_QUEUE_FAMILY_FOREIGN_EXT else self.device.family,
                .dstQueueFamilyIndex = if (acquire) self.device.family else vk.VK_QUEUE_FAMILY_FOREIGN_EXT,
                .image = resource.image.handle,
                .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
            };
            vk.vkCmdPipelineBarrier(self.command, if (acquire) vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT else vk.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, if (acquire) vk.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT else vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, null, 0, null, 1, &barrier);
        }
    }

    const Waits = struct {
        count: u32 = 0,
        semaphores: [if (dmabuf_enabled) max_imports + 1 else 1]vk.VkSemaphore = undefined,
        stages: [if (dmabuf_enabled) max_imports + 1 else 1]vk.VkPipelineStageFlags = undefined,

        fn append(self: *Waits, semaphore: vk.VkSemaphore) void {
            self.semaphores[self.count] = semaphore;
            self.stages[self.count] = vk.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
            self.count += 1;
        }
    };

    fn readWaits(self: *State, destination: vk.VkSemaphore, sources: bool) Waits {
        var waits: Waits = .{};
        if (destination != null) waits.append(destination);
        if (comptime dmabuf_enabled) {
            if (sources) {
                for (self.import_slots[0..self.list.?.imported_reads]) |slot| {
                    const foreign = self.resources.slots[slot].?.foreign.?;
                    if (foreign.wait_pending) waits.append(foreign.acquire);
                }
            }
        }
        return waits;
    }

    fn readsQueued(self: *State) void {
        if (comptime !dmabuf_enabled) return;
        for (self.import_slots[0..self.list.?.imported_reads]) |slot|
            self.resources.slots[slot].?.foreign.?.wait_pending = false;
    }

    fn transitionSampledTargets(self: *State, to_sample: bool) void {
        var mask = self.list.?.sampled_targets;
        while (mask != 0) {
            const index: u32 = @intCast(@ctz(mask));
            mask &= mask - 1;
            const source = &self.targetSlot(index).*.?;
            std.debug.assert(source != self.target() and source.ready and source.image.sampled_view != null);
            if (to_sample) self.tiles.bindTexture(self.device.logical, self.options.max_textures + index, source.image.sampled_view);
            const barrier: vk.VkImageMemoryBarrier = .{
                .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
                .srcAccessMask = if (to_sample) vk.VK_ACCESS_MEMORY_READ_BIT | vk.VK_ACCESS_MEMORY_WRITE_BIT else vk.VK_ACCESS_SHADER_READ_BIT,
                .dstAccessMask = if (to_sample) vk.VK_ACCESS_SHADER_READ_BIT else vk.VK_ACCESS_TRANSFER_READ_BIT,
                .oldLayout = if (to_sample) vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL else vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                .newLayout = if (to_sample) vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL else vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
                .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
                .image = source.image.handle,
                .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
            };
            vk.vkCmdPipelineBarrier(self.command, if (to_sample) vk.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT else vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, if (to_sample) vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT else vk.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, &barrier);
        }
    }

    fn begin(self: *State) Error!void {
        if (self.failed) return error.BackendFailed;
        if (self.pending != .none) return error.GpuBusy;
        errdefer self.failed = true;
        try checked(vk.vkResetCommandBuffer(self.command, 0));
        const info: vk.VkCommandBufferBeginInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
            .flags = vk.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
        };
        try checked(vk.vkBeginCommandBuffer(self.command, &info));
    }

    fn recordUpload(self: *State, resource: *const Resource, origin: render.Offset, size: render.Extent, buffer_offset: u64) void {
        const before: vk.VkImageMemoryBarrier = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .srcAccessMask = if (resource.ready) vk.VK_ACCESS_SHADER_READ_BIT else 0,
            .dstAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT,
            .oldLayout = if (resource.ready) vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL else vk.VK_IMAGE_LAYOUT_UNDEFINED,
            .newLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
            .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .image = resource.image.handle,
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        const sample_stage: vk.VkPipelineStageFlags = if (self.options.compute_tiles) vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT else vk.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
        const previous_stage: vk.VkPipelineStageFlags = if (resource.ready) sample_stage else vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT;
        vk.vkCmdPipelineBarrier(self.command, previous_stage, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, &before);
        const copy: vk.VkBufferImageCopy = .{
            .bufferOffset = buffer_offset,
            .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
            .imageOffset = .{ .x = @intCast(origin.x), .y = @intCast(origin.y) },
            .imageExtent = .{ .width = size.width, .height = size.height, .depth = 1 },
        };
        vk.vkCmdCopyBufferToImage(self.command, self.transfer.buffer, resource.image.handle, vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &copy);
        var after = before;
        after.srcAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT;
        after.dstAccessMask = vk.VK_ACCESS_SHADER_READ_BIT;
        after.oldLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        after.newLayout = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        vk.vkCmdPipelineBarrier(self.command, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, sample_stage, 0, 0, null, 0, null, 1, &after);
    }

    fn recordCold(self: *State, offset: usize) void {
        std.debug.assert(offset % 4 == 0);
        for (self.cold.entries[0..self.cold.count]) |entry| {
            const resource = &self.resources.slots[entry.slot].?;
            std.debug.assert(resource.staged and !resource.ready);
            self.recordUpload(resource, .{ .x = 0, .y = 0 }, resource.extent, offset + entry.offset);
        }
    }

    fn queue(self: *State, kind: Pending) Error!void {
        std.debug.assert(self.pending == .none and kind != .none);
        errdefer self.failed = true;
        try checked(vk.vkEndCommandBuffer(self.command));
        try checked(vk.vkResetFences(self.device.logical, 1, &self.fence));
        const waits = self.readWaits(null, kind == .draw);
        const info: vk.VkSubmitInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .waitSemaphoreCount = waits.count,
            .pWaitSemaphores = &waits.semaphores,
            .pWaitDstStageMask = &waits.stages,
            .commandBufferCount = 1,
            .pCommandBuffers = &self.command,
        };
        try checked(vk.vkQueueSubmit(self.device.queue, 1, &info, self.fence));
        self.pending = kind;
        if (kind == .draw) self.readsQueued();
    }

    fn submit(self: *State, kind: Pending) Error!void {
        try self.queue(kind);
        try self.wait();
    }

    fn complete(self: *State, budget_ns: u64) Error!bool {
        if (self.pending == .none) return true;
        const result = vk.vkWaitForFences(self.device.logical, 1, &self.fence, vk.VK_TRUE, budget_ns);
        if (result == vk.VK_TIMEOUT) return false;
        if (result == vk.VK_ERROR_DEVICE_LOST) {
            self.failed = true;
            self.target().ready = false;
            self.pending = .none;
        }
        try checked(result);
        if (self.pending == .draw) self.target().ready = true;
        // The shared output descriptor stays bound through the exact producer fence.
        const direct = dmabuf_enabled and self.pending == .export_write and self.exports[self.pending.export_write].?.render_view != null;
        if (direct) self.bindTarget(self.target().image.view, self.transfer, false);
        if (self.pending == .upload) self.resources.slots[self.pending.upload].?.ready = true;
        if (self.pending == .draw or self.pending == .cold or (direct and self.options.compute_tiles)) {
            for (self.cold.entries[0..self.cold.count]) |entry| {
                const resource = &self.resources.slots[entry.slot].?;
                std.debug.assert(resource.staged and !resource.ready);
                resource.ready = true;
                resource.staged = false;
            }
            self.cold.count = 0;
            self.cold.used = 0;
        }
        self.pending = .none;
        return true;
    }

    fn wait(self: *State) Error!void {
        if (!try self.complete(timeout_ns)) return error.GpuTimeout;
    }
};

/// Own an offscreen image, bounded retained textures and explicit transfer buffer. Caller serializes
/// operations. A timeout retains ownership until the fence can be retired.
// zig-audit: acknowledge opaque_type
// reason: Keep device, image, command and allocation lifetimes singular.
pub const Offscreen = opaque {
    fn state(self: *Offscreen) *State {
        // zig-audit: acknowledge ptr_cast
        // reason: The owner denotes the exact State allocation returned by init.
        // zig-audit: acknowledge align_cast
        // reason: The original allocation supplies State alignment.
        return @ptrCast(@alignCast(self));
    }

    /// Admit one device, bounded extent, actual allocation bytes and commands.
    pub fn init(allocator: std.mem.Allocator, options: Options) Error!*Offscreen {
        if (options.compute_tiles and !compute_enabled) return error.BackendUnavailable;
        if (@import("builtin").cpu.arch.endian() != .little) return error.BackendUnavailable;
        const extent = options.extent;
        try extent.validate();
        if (options.dmabuf) |config| {
            if (!dmabuf_enabled or options.wayland != null) return error.PresentationUnavailable;
            if (config.max_images == 0 or config.max_images > 32) return error.ExportLimit;
            if (config.max_imports > max_imports or config.max_imports > options.max_textures) return error.ImportLimit;
            if (config.max_imports != 0 and (options.compute_tiles or options.texture_pool_bytes != 0)) return error.PresentationUnavailable;
        }
        if (wsi_enabled) {
            if (options.wayland) |surface| {
                try surface.limits.validate();
                if ((options.max_wsi_payload_bytes orelse surface.limits.max_live_payload_bytes) < surface.limits.max_live_payload_bytes)
                    return error.SwapchainBudget;
            } else if (options.max_wsi_payload_bytes != null) return error.PresentationUnavailable;
        } else if (options.wayland != null or options.max_wsi_payload_bytes != null) return error.PresentationUnavailable;
        const pixels = std.math.mul(usize, extent.width, extent.height) catch return error.ArithmeticOverflow;
        const bytes = std.math.mul(usize, pixels, 4) catch return error.ArithmeticOverflow;
        if (options.max_targets == 0 or options.max_targets > max_targets) return error.TargetLimit;
        if (options.max_textures > max_textures) return error.TextureLimit;
        if (options.sample_targets) {
            if (!options.compute_tiles or options.max_targets < 2) return error.BackendUnavailable;
            if (options.mapping_coordinates == 0) return error.MappingUnavailable;
            if (options.max_textures > Tiles.image_slots - options.max_targets) return error.TextureLimit;
        }
        if (options.group_extent) |size| {
            if (options.compute_tiles) return error.BackendUnavailable;
            if (!options.composite) return error.CompositeUnavailable;
            if (options.max_textures == 0) return error.TextureUnavailable;
            if (options.max_commands < 2) return error.CommandBudget;
            try size.validate();
            if (size.width > max_sample_side or size.height > max_sample_side) return error.InvalidExtent;
        }
        if (options.rounded_geometry and !options.composite) return error.CompositeUnavailable;
        if (options.max_textures == 0) {
            if ((options.composite and !options.rounded_geometry) or options.max_texture_bytes != 0 or options.mapping_coordinates != 0) return error.TextureUnavailable;
        } else {
            if (options.max_texture_bytes == 0 or options.max_texture_bytes > max_sample_side * max_sample_side * 4)
                return error.TextureBudget;
            if (extent.width > max_sample_side or extent.height > max_sample_side) return error.InvalidExtent;
        }
        if (options.mapping_coordinates > max_mapping_coordinates) return error.MappingBudget;
        if (options.max_commands > max_commands) return error.CommandBudget;
        const mapping_bytes = @as(usize, options.mapping_coordinates) * 4;
        if (options.compute_tiles and (extent.width > 4096 or extent.height > 4096 or options.max_textures > Tiles.image_slots))
            return error.DeviceUnavailable;
        if (options.reserve_tile_extent) |reserved| {
            if (!options.compute_tiles) return error.BackendUnavailable;
            try reserved.validate();
            if (reserved.width > 4096 or reserved.height > 4096) return error.InvalidExtent;
        }
        const tile_bytes = if (options.compute_tiles) Tiles.workBytes(options, extent) else 0;
        if (options.cold_upload_bytes > max_sample_side * max_sample_side * 4 or
            options.cold_upload_bytes % 4 != 0 or
            (options.cold_upload_bytes != 0 and options.max_textures == 0)) return error.TextureBudget;
        if (options.overlap_upload_bytes > options.max_texture_bytes or
            (options.overlap_upload_bytes != 0 and !options.compute_tiles)) return error.TextureBudget;
        const transfer_limit = transferRequiredCapacity(options, extent, bytes);
        const transfer_bytes = transferInitialCapacity(options, transfer_limit);
        if (options.texture_pool_bytes != 0 and options.max_textures == 0) return error.TextureBudget;
        if (options.texture_pool_bytes > options.max_allocation_bytes) return error.MemoryBudget;
        const initial_budget = options.max_allocation_bytes - options.texture_pool_bytes;
        if (bytes > initial_budget or transfer_bytes > initial_budget - bytes) return error.MemoryBudget;

        const impl = blk: {
            const allocation = try allocator.create(State);
            errdefer allocator.destroy(allocation);
            const resources = try Registry.init(allocator, options.max_textures);
            errdefer resources.deinit(allocator);
            allocation.* = .{ .allocator = allocator, .options = options, .resources = resources, .device = try Device.init(options.device_index, options.compute_tiles, options.wayland, options.dmabuf) };
            break :blk allocation;
        };
        errdefer impl.deinit();
        const texture_allocations: u64 = if (options.texture_pool_bytes != 0) 1 else options.max_textures;
        const export_limit = if (options.dmabuf) |config| config.max_images else 0;
        if (texture_allocations + options.max_targets + 1 + export_limit + @as(u32, @intFromBool(options.group_extent != null)) > impl.device.properties.limits.maxMemoryAllocationCount) return error.TextureLimit;
        if (dmabuf_enabled and export_limit != 0) {
            impl.exports = try allocator.alloc(?export_image.Image, export_limit);
            @memset(impl.exports, null);
        }
        if (options.max_targets > 1) {
            impl.extra_targets = try allocator.alloc(?TargetImage, options.max_targets - 1);
            @memset(impl.extra_targets, null);
        }
        if (mapping_bytes > impl.device.properties.limits.maxStorageBufferRange) return error.MappingBudget;
        if (options.compute_tiles) {
            try Tiles.validateExtent(&impl.device, extent);
            if (transfer_limit > impl.device.properties.limits.maxStorageBufferRange) return error.MappingBudget;
        }
        const axis_capacity = @min(options.max_commands, options.mapping_coordinates / 2);
        if (!options.compute_tiles) impl.prepared = try allocator.alloc(Prepared, options.max_commands);
        if (axis_capacity != 0) impl.axes = try allocator.alloc(MappedAxes, axis_capacity);
        impl.cold = try ColdUploads.init(allocator, options.cold_upload_bytes, options.max_textures);
        impl.texture_memory = try TextureMemory.init(allocator, options.texture_pool_bytes, options.max_textures);
        impl.texture_commitment = options.texture_pool_bytes;
        impl.initial_target = .{
            .slot = 0,
            .generation = 1,
            .extent = extent,
            .payload_bytes = bytes,
            .image = try Image.init(&impl.device, extent, initial_budget, .{ .target = .{ .composite = options.composite, .sampled = options.sample_targets } }, options.compute_tiles, null),
        };
        impl.selected_target = &impl.initial_target.?;
        impl.target_count = 1;
        impl.target_bytes = impl.target().image.bytes;
        if (!options.compute_tiles) {
            impl.pass = try Image.createPass(impl.device.logical, options.composite, false);
            impl.preserve_pass = try Image.createPass(impl.device.logical, options.composite, true);
            try impl.target().image.createFramebuffer(impl.device.logical, extent, impl.pass);
            if (options.group_extent) |size| {
                impl.group_image = try Image.init(&impl.device, size, initial_budget - impl.target_bytes, .{ .target = .{ .composite = true, .sampled = true } }, false, null);
                try impl.group_image.?.createFramebuffer(impl.device.logical, size, impl.pass);
                impl.target_bytes += impl.group_image.?.bytes;
            }
        }
        impl.transfer_limit = transfer_limit;
        impl.transfer = try Transfer.init(&impl.device, transfer_bytes, initial_budget - impl.target_bytes, mapping_bytes != 0 or options.compute_tiles);
        if (compute_enabled and options.compute_tiles) {
            const sampled_images = @max(1, options.max_textures + if (options.sample_targets) options.max_targets else 0);
            impl.tiles = try Tiles.init(allocator, &impl.device, impl.target().image.view, impl.transfer, tile_bytes / 4, options.overlap_upload_bytes, sampled_images, options.rounded_geometry);
            if (axis_capacity != 0) impl.tiles.centres = try allocator.alloc(f64, 2 * 4096);
        } else if (options.max_textures != 0 or options.rounded_geometry) {
            impl.sampling = try Raster.init(impl.device.logical, impl.pass, options.max_textures, options.composite, mapping_bytes != 0, options.rounded_geometry, if (options.dmabuf) |config| config.max_imports != 0 else false, if (impl.group_image) |image| image.view else null);
            impl.bindTarget(impl.target().image.view, impl.transfer, true);
        }
        const pool_info: vk.VkCommandPoolCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
            .flags = vk.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
            .queueFamilyIndex = impl.device.family,
        };
        var pool: vk.VkCommandPool = null;
        try checked(vk.vkCreateCommandPool(impl.device.logical, &pool_info, null, &pool));
        impl.pool = pool;
        const command_info: vk.VkCommandBufferAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = impl.pool,
            .level = vk.VK_COMMAND_BUFFER_LEVEL_PRIMARY,
            .commandBufferCount = 1,
        };
        try checked(vk.vkAllocateCommandBuffers(impl.device.logical, &command_info, &impl.command));
        const fence_info: vk.VkFenceCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
        var fence: vk.VkFence = null;
        try checked(vk.vkCreateFence(impl.device.logical, &fence_info, null, &fence));
        impl.fence = fence;
        if (wsi_enabled) if (options.wayland) |surface| {
            impl.wsi_budget = options.max_wsi_payload_bytes orelse surface.limits.max_live_payload_bytes;
            // zig-audit: acknowledge discard
            // reason: The initial exact occurrence is available via currentPresentation.
            _ = try impl.attach(impl.target(), surface, true);
            // The bootstrap pair is now owned only by the binding.
            impl.options.wayland = null;
        };
        // zig-audit: acknowledge ptr_cast
        // reason: Hide the stable allocation from callers.
        return @ptrCast(impl);
    }

    /// Destroy only after the exact fence retires. On timeout the owner
    /// remains live and the caller can retry. Device loss permits retirement.
    pub fn deinit(self: *Offscreen) Error!void {
        const impl = self.state();
        if (impl.export_count != 0) return error.ExportBusy;
        if (impl.import_count != 0) return error.ImportBusy;
        // Destruction may explicitly cancel a known acquired image or
        // finish an enqueued present. A timeout keeps this owner alive.
        if (wsi_enabled) if (impl.selectedWsi()) |wsi| {
            // zig-audit: acknowledge discard
            // reason: Terminal destruction consumes any recovered presentation receipt.
            _ = wsi.recover(impl) catch |err| blk: {
                wsi.noteError(impl, err);
                if (wsi.phase != .idle and wsi.phase != .lost) return err;
                break :blk null;
            };
        };
        impl.wait() catch |err| switch (err) {
            error.DeviceLost => {},
            else => return err,
        };
        impl.deinit();
    }

    /// Report device identity and actual Vulkan allocation sizes.
    pub fn info(self: *Offscreen) Info {
        const impl = self.state();
        return .{
            .name = impl.device.properties.deviceName,
            .vendor_id = impl.device.properties.vendorID,
            .device_id = impl.device.properties.deviceID,
            .driver_version = impl.device.properties.driverVersion,
            .api_version = impl.device.properties.apiVersion,
            .queue_family = impl.device.family,
            .image_bytes = impl.target_bytes,
            .target_count = impl.target_count,
            .export_count = impl.export_count,
            .export_bytes = impl.export_bytes,
            .import_count = impl.import_count,
            .import_bytes = impl.import_bytes,
            .idle_import_bytes = impl.idle_import_bytes,
            .idle_import_count = impl.idle_import_count,
            .transfer_bytes = impl.transfer.bytes,
            .texture_bytes = if (impl.texture_memory.capacity != 0 and impl.texture_memory.memory == null) 0 else impl.texture_commitment,
            .texture_pool_bytes = impl.texture_memory.capacity,
            .texture_pool_memory_type = if (impl.texture_memory.memory != null) impl.texture_memory.memory_type else null,
            .texture_count = impl.usage.textures,
            .texture_payload_bytes = impl.usage.texture_bytes,
        };
    }

    /// Current physical target extent, independent of texture residency.
    pub fn targetExtent(self: *Offscreen) render.Extent {
        return self.state().target().extent;
    }

    /// Exact current target; selection does not change its identity.
    pub fn currentTarget(self: *Offscreen) TargetId {
        const impl = self.state();
        return impl.targetId(impl.target());
    }

    /// Read-only metadata, without changing selection or consuming a fence.
    pub fn targetInfo(self: *Offscreen, id: TargetId) Error!TargetInfo {
        const entry = try self.state().lookupTarget(id);
        return .{ .extent = entry.extent, .image_bytes = entry.image.bytes, .ready = entry.ready };
    }

    /// Admit a new independent image without changing the selected target.
    /// Multi-target execution scratch is reserved once, never grown here.
    pub fn createTarget(self: *Offscreen, size: render.Extent) Error!TargetId {
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        if (impl.target_count == impl.options.max_targets) return error.TargetLimit;
        if (impl.next_target_generation == std.math.maxInt(u64)) return error.IdentityExhausted;
        const bytes = try impl.targetPayload(size);
        try impl.checkTargetCapacity(size, bytes);
        if (impl.imageAllocationCount() + 2 > impl.device.properties.limits.maxMemoryAllocationCount)
            return error.MemoryBudget;
        impl.discardIdleImports();
        const budget = impl.targetBudget();
        if (bytes > budget) return error.MemoryBudget;
        const index: u32 = for (0..impl.options.max_targets) |i| {
            const slot: u32 = @intCast(i);
            if (impl.targetSlot(slot).* == null) break slot;
        } else {
            // zig-audit: acknowledge unreachable
            // reason: Count admission guarantees one vacant slot.
            unreachable;
        };
        const image = try impl.newTargetImage(size, budget);
        const generation = impl.next_target_generation;
        impl.targetSlot(index).* = .{ .slot = index, .generation = generation, .extent = size, .payload_bytes = bytes, .image = image };
        impl.next_target_generation += 1;
        impl.target_count += 1;
        impl.target_bytes += image.bytes;
        return .{ .owner_identity = impl.resources.identity, .slot = index, .generation = generation };
    }

    /// Bind the exact idle target to the shared execution lane. No image
    /// copy, allocation, submission or redraw is implied.
    pub fn selectTarget(self: *Offscreen, id: TargetId) Error!void {
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const entry = try impl.lookupTarget(id);
        if (entry == impl.target()) return;
        impl.bindTarget(entry.image.view, impl.transfer, false);
        impl.selected_target = entry;
    }

    /// Retire an unselected exact target after the shared execution lane
    /// is idle. The selected target must be changed explicitly first.
    pub fn destroyTarget(self: *Offscreen, id: TargetId) Error!void {
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const entry = try impl.lookupTarget(id);
        if (entry == impl.target()) return error.TargetActive;
        if (wsi_enabled and entry.wsi != null) return error.PresentationBound;
        impl.target_bytes -= entry.image.bytes;
        impl.target_count -= 1;
        impl.invalidateExportSource(entry.image.handle);
        entry.image.deinit(impl.device.logical);
        impl.targetSlot(id.slot).* = null;
    }

    /// Replace the selected idle target. Single-target owners retain the
    /// existing transactional execution-scratch replacement contract.
    pub fn resize(self: *Offscreen, size: render.Extent) Error!void {
        try self.resizeTarget(self.currentTarget(), size);
    }

    /// Replace one exact target independently. Other targets, textures,
    /// and their completion state remain intact. In multi-target mode
    /// the shared execution reservation cannot be resized implicitly.
    pub fn resizeTarget(self: *Offscreen, id: TargetId, size: render.Extent) Error!void {
        try self.resizeTargetStorage(id, size, false);
    }

    /// Explicitly resize the sole live target and shared execution storage.
    /// Reserved target slots may remain available for later admission.
    /// The ordinary multi-target resize contract remains fixed-capacity.
    pub fn resizeWithExecution(self: *Offscreen, size: render.Extent) Error!void {
        try self.resizeTargetStorage(self.currentTarget(), size, true);
    }

    fn resizeTargetStorage(self: *Offscreen, id: TargetId, size: render.Extent, execution: bool) Error!void {
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const entry = try impl.lookupTarget(id);
        const bytes = try impl.targetPayload(size);
        if (std.meta.eql(size, entry.extent)) return;
        if (execution and impl.target_count != 1) return error.TargetActive;
        const compute = impl.options.compute_tiles;
        const fixed = impl.options.max_targets > 1 and !execution;
        if (fixed) try impl.checkTargetCapacity(size, bytes);
        const mapping_bytes = @as(u64, impl.options.mapping_coordinates) * 4;
        const tile_bytes = if (compute) Tiles.workBytes(impl.options, size) else 0;
        const limit = transferRequiredCapacity(impl.options, size, bytes);
        const capacity = @min(limit, @max(impl.transfer.capacity, transferInitialCapacity(impl.options, limit)));
        if (compute and limit > impl.device.properties.limits.maxStorageBufferRange) return error.MappingBudget;
        const replace_transfer = !fixed and capacity != impl.transfer.capacity;
        const allocation_count = impl.imageAllocationCount() + 2 + @intFromBool(replace_transfer);
        if (allocation_count > impl.device.properties.limits.maxMemoryAllocationCount) return error.MemoryBudget;
        impl.discardIdleImports();
        const budget = impl.targetBudget();
        if (bytes > budget or (replace_transfer and capacity > budget - bytes)) return error.MemoryBudget;

        var replacement = try impl.newTargetImage(size, budget);
        errdefer replacement.deinit(impl.device.logical);
        var transfer: Transfer = .{};
        errdefer transfer.deinit(impl.device.logical);
        if (replace_transfer) {
            transfer = Transfer.init(&impl.device, capacity, budget - replacement.bytes, mapping_bytes != 0 or compute) catch |err| {
                if (err == error.DeviceLost) impl.failed = true;
                return err;
            };
        }
        const replace_work = !fixed and compute and tile_bytes / 4 != impl.tiles.work.len;
        const work: []u32 = if (replace_work) try impl.allocator.alloc(u32, tile_bytes / 4) else &.{};
        errdefer impl.allocator.free(work);
        // All fallible admission is complete. Only the selected target
        // has bound descriptors; replacing a parked image does not touch
        // the selected execution state.
        if (entry == impl.target())
            impl.bindTarget(replacement.view, if (replace_transfer) transfer else impl.transfer, replace_transfer);
        impl.target_bytes -= entry.image.bytes;
        impl.invalidateExportSource(entry.image.handle);
        entry.image.deinit(impl.device.logical);
        entry.image = replacement;
        impl.target_bytes += replacement.bytes;
        if (replace_transfer) {
            impl.transfer.deinit(impl.device.logical);
            impl.transfer = transfer;
        }
        if (!fixed) impl.transfer_limit = limit;
        if (replace_work) {
            impl.allocator.free(impl.tiles.work);
            impl.tiles.work = work;
        }
        entry.extent = size;
        entry.payload_bytes = bytes;
        entry.ready = false;
    }

    /// Exact occurrence namespace shared with the CPU registry.
    pub fn identity(self: *Offscreen) u64 {
        return self.state().resources.identity;
    }

    /// Read-only retained image metadata, including an uninitialized image.
    pub const TextureInfo = struct {
        extent: render.Extent,
        format: TextureFormat,
        ready: bool,
        imported: bool,
    };

    /// Resolve an exact handle without accessing or mutating GPU memory.
    pub fn textureInfo(self: *Offscreen, texture: render.Texture) render.Error!TextureInfo {
        const resource = try self.state().resources.lookup(texture);
        return .{ .extent = resource.extent, .format = resource.format, .ready = resource.ready, .imported = if (dmabuf_enabled) resource.foreign != null else false };
    }

    /// Refuse pending or failed GPU work. A live host-only list may
    /// admit an initial upload into a newly allocated image.
    pub fn requireIdle(self: *Offscreen) Error!void {
        const impl = self.state();
        if (impl.failed) return error.BackendFailed;
        if (impl.pending != .none or impl.wsiBusy()) return error.GpuBusy;
    }

    /// Observe the exact current submission without blocking. A signaled
    /// fence is consumed here; false retains every pending resource.
    pub fn poll(self: *Offscreen) Error!bool {
        const impl = self.state();
        if (impl.failed) return error.BackendFailed;
        if (impl.wsiBusy() or impl.pending == .export_write) return error.GpuBusy;
        return impl.complete(0);
    }

    /// Retry retirement of the current submission.
    pub fn wait(self: *Offscreen) Error!void {
        const impl = self.state();
        if (impl.wsiBusy() or impl.pending == .export_write) return error.GpuBusy;
        try impl.wait();
    }

    /// Query exact foreign-source sampling capability.
    pub fn supportsImport(self: *Offscreen, pixel_format: DmaBufFormat, extent: render.Extent, modifier: u64) Error!bool {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        const config = impl.options.dmabuf orelse return false;
        if (config.max_imports == 0 or (pixel_format != .xrgb8888 and !impl.options.composite)) return false;
        try extent.validate();
        return export_image.supportsImport(impl.device.physical, gpu_allocations.imageFormat(pixel_format), extent, modifier);
    }

    /// Report exact one-plane external sampling modifiers into caller
    /// storage. No retention or admission of a particular allocation.
    pub fn importModifiers(self: *Offscreen, pixel_format: DmaBufFormat, extent: render.Extent, destination: []u64) Error![]const u64 {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        const config = impl.options.dmabuf orelse return destination[0..0];
        if (config.max_imports == 0 or (pixel_format != .xrgb8888 and !impl.options.composite)) return destination[0..0];
        try extent.validate();
        return export_image.importModifiers(impl.device.physical, gpu_allocations.imageFormat(pixel_format), extent, destination);
    }

    fn checkImportLayout(self: *Offscreen, layout: DmaBufLayout) Error!u64 {
        const impl = self.state();
        if (layout.format != .xrgb8888 and !impl.options.composite) return error.CompositeUnavailable;
        if (layout.render_device != (try self.dmabufDevice()).render) return error.WrongOwner;
        try layout.extent.validate();
        if (layout.extent.width > max_sample_side or layout.extent.height > max_sample_side) return error.InvalidExtent;
        const payload = @as(usize, layout.extent.width) * layout.extent.height * 4;
        if (payload > impl.options.max_texture_bytes) return error.TextureBudget;
        if (layout.stride < @as(u64, layout.extent.width) * 4) return error.InvalidStride;
        const linux = std.os.linux;
        const bytes = linux.lseek(layout.memory_fd, 0, linux.SEEK.END);
        if (linux.errno(bytes) != .SUCCESS or bytes == 0) return error.DescriptorFailure;
        if (layout.offset >= bytes or @as(u64, layout.stride) * layout.extent.height > bytes - layout.offset) return error.InvalidStorage;
        return bytes;
    }

    /// Validate the real driver image, allocation/bind and sample view.
    /// This borrows a descriptor and creates only a transient duplicate
    /// binding to existing storage: no GPU commands, fences, descriptor
    /// sets, slot eviction or sampling authority. It may run during independent
    /// submitted work. The caller still needs an acquire for every grant.
    pub fn validateImport(self: *Offscreen, layout: DmaBufLayout) Error!void {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        if (impl.failed) return error.BackendFailed;
        const bytes = try self.checkImportLayout(layout);
        // zig-audit: acknowledge discard
        // reason: Verify the borrowed descriptor has a kernel backing identity.
        _ = try render.dmabuf.storageIdentity(layout.memory_fd);
        if (!try self.supportsImport(layout.format, layout.extent, layout.modifier)) return error.FormatUnavailable;
        // Charge the temporary memory object against the same actual
        // aggregate budget, including idle bindings and the transfer
        // allocation. No slot limit, eviction, wait or grant is involved.
        const allocations = impl.imageAllocationCount() + impl.idle_import_count + 2;
        if (bytes > impl.targetBudget() or allocations > impl.device.properties.limits.maxMemoryAllocationCount) return error.MemoryBudget;
        var image = Image.importDmaBuf(&impl.device, layout, bytes) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        image.deinit(impl.device.logical);
    }

    /// Borrow one committed packed image without uploading its pixels.
    /// The caller retains the exclusive immutable grant until
    /// releaseImportedTexture succeeds. An unready acquire never queues.
    pub fn importDmaBuf(self: *Offscreen, source: DmaBufSource) Error!render.Texture {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const config = impl.options.dmabuf orelse return error.PresentationUnavailable;
        if (config.max_imports == 0 or impl.import_count == config.max_imports) return error.ImportLimit;
        const bytes = try self.checkImportLayout(source.layout());
        const payload = @as(usize, source.extent.width) * source.extent.height * 4;
        if (payload > std.math.maxInt(usize) - impl.usage.texture_bytes) return error.TextureBudget;
        if (!try render.dmabuf.syncFileReady(source.acquire_fd)) return error.SourceNotReady;
        const storage = try render.dmabuf.storageIdentity(source.memory_fd);
        for (impl.resources.slots) |slot| {
            if (slot) |resource| if (resource.foreign) |foreign| {
                if (std.meta.eql(foreign.storage, storage)) return error.AliasedStorage;
            };
        }
        for (impl.exports) |slot| {
            if (slot) |entry| if (std.meta.eql(entry.storage, storage)) return error.AliasedStorage;
        }
        const layout: DmaBufBinding.Layout = .{
            .storage = storage,
            .extent = source.extent,
            .format = source.format,
            .modifier = source.modifier,
            .stride = source.stride,
            .offset = source.offset,
        };
        const handle = try impl.resources.next();
        var image = acquire: {
            if (source.binding) |binding| {
                if (binding.owner) |owner| {
                    if (owner != impl) return error.WrongOwner;
                    if (binding.active()) return error.ImportBusy;
                    if (binding.idle.?.bytes != bytes or !std.meta.eql(binding.layout, layout)) return error.InvalidStorage;
                    break :acquire binding.take();
                }
            }
            if (!try self.supportsImport(source.format, source.extent, source.modifier)) return error.FormatUnavailable;
            // An independently admitted wrapper may name a former backing.
            // Never keep two Vulkan bindings to the same DMA-BUF.
            var next = impl.idle_imports.first;
            while (next) |node| {
                const prior: *DmaBufBinding = @fieldParentPtr("link", node);
                next = node.next;
                if (std.meta.eql(prior.layout.storage, storage) or
                    impl.import_count + impl.idle_import_count >= config.max_imports or
                    impl.usage.textures + impl.idle_import_count >= impl.options.max_textures or
                    bytes > impl.targetBudget())
                    try prior.deinit();
            }
            if (bytes > impl.targetBudget()) return error.MemoryBudget;
            break :acquire Image.importDmaBuf(&impl.device, source.layout(), bytes) catch |err| {
                if (err == error.DeviceLost) impl.failed = true;
                return err;
            };
        };
        errdefer image.deinit(impl.device.logical);
        const semaphore_info: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
        var acquire: vk.VkSemaphore = null;
        try impl.checkExportResult(vk.vkCreateSemaphore(impl.device.logical, &semaphore_info, null, &acquire));
        errdefer vk.vkDestroySemaphore(impl.device.logical, acquire, null);
        export_image.importSyncFile(impl.device.logical, acquire, source.acquire_fd) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        const set = impl.sampling.allocateSet(impl.device.logical, image.view) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        if (source.binding) |binding| binding.* = .{ .owner = impl, .layout = layout };
        impl.resources.insert(handle, .{
            .generation = handle.generation,
            .extent = source.extent,
            .format = .{ .dmabuf = source.format },
            .image = image,
            .set = set,
            .ready = true,
            .foreign = .{ .storage = storage, .acquire = acquire, .binding = source.binding },
        });
        impl.import_count += 1;
        impl.import_bytes += bytes;
        impl.usage.textures += 1;
        impl.usage.texture_bytes += payload;
        return handle;
    }

    /// Allocate one image and descriptor with an explicit identity. Its
    /// first full upload is separate so even a timed-out upload leaves a
    /// caller-visible owner. No uninitialized texture may be sampled.
    pub fn allocateTexture(self: *Offscreen, extent: render.Extent, pixel_format: render.PixelFormat) Error!render.Texture {
        const impl = self.state();
        if (impl.failed) return error.BackendFailed;
        if (impl.pending != .none or impl.wsiBusy()) return error.GpuBusy;
        if (impl.list) |active| {
            if (active.work != null) return error.FrameActive;
        }
        try extent.validate();
        if (extent.width > max_sample_side or extent.height > max_sample_side) return error.InvalidExtent;
        if (!impl.options.composite and pixel_format != .xrgb8888) return error.CompositeUnavailable;
        const handle = try impl.resources.next();
        const payload = @as(usize, extent.width) * extent.height * pixel_format.bytesPerPixel();
        if (payload > impl.options.max_texture_bytes or payload > std.math.maxInt(usize) - impl.usage.texture_bytes)
            return error.TextureBudget;
        const shared: ?*TextureMemory = if (impl.texture_memory.capacity != 0) &impl.texture_memory else null;
        const first_commit = shared != null and impl.texture_memory.memory == null;
        // Roll back a newly committed arena after image/descriptor cleanup
        // if the first texture cannot be published. Established arenas stay.
        errdefer if (first_commit) impl.texture_memory.uncommit(impl.device.logical);
        impl.discardIdleImports();
        const budget = if (shared) |arena| arena.capacity else impl.targetBudget();
        if (payload > budget) return error.MemoryBudget;
        var image = Image.init(&impl.device, extent, budget, .{ .texture = pixel_format }, false, shared) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        errdefer image.deinit(impl.device.logical);
        const set = if (impl.options.compute_tiles) blk: {
            impl.tiles.bindTexture(impl.device.logical, handle.slot, image.view);
            break :blk null;
        } else impl.sampling.allocateSet(impl.device.logical, image.view) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        impl.resources.insert(handle, .{ .generation = handle.generation, .extent = extent, .format = .{ .pixels = pixel_format }, .image = image, .set = set });
        if (shared == null) impl.texture_commitment += image.bytes;
        impl.usage.textures += 1;
        impl.usage.texture_bytes += payload;
        return handle;
    }

    /// Allocate an exact image with a copied, queued first upload.
    /// Its bytes belong to the resource, not the recording lease. The
    /// next draw or explicit flush initializes it before any GPU use.
    pub fn createStagedTexture(self: *Offscreen, source: render.PixelView) Error!render.Texture {
        const impl = self.state();
        try self.requireIdle();
        if (impl.options.cold_upload_bytes == 0) return error.BackendUnavailable;
        const active = impl.list orelse return error.StaleFrame;
        if (active.work != null) return error.FrameActive;
        const aligned = try impl.cold.admit(source);
        const texture = try self.allocateTexture(source.extent, source.format);
        impl.cold.append(texture.slot, source, aligned);
        impl.resources.slots[texture.slot].?.staged = true;
        return texture;
    }

    /// Complete independently staged initializations without drawing.
    /// A timeout retains the exact batch and fence for wait/recover.
    pub fn flushUploads(self: *Offscreen) Error!void {
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        if (impl.cold.count == 0) return;
        try impl.ensureTransfer(impl.cold.used);
        {
            // zig-audit: acknowledge anyopaque
            // reason: Map the exact bounded first-upload byte payload.
            var mapped: ?*anyopaque = null;
            checked(vk.vkMapMemory(impl.device.logical, impl.transfer.memory, 0, impl.cold.used, 0, &mapped)) catch |err| {
                if (err == error.DeviceLost) impl.failed = true;
                return err;
            };
            defer vk.vkUnmapMemory(impl.device.logical, impl.transfer.memory);
            // zig-audit: acknowledge ptr_cast
            // reason: The admitted mapped span is exactly cold.used bytes.
            const bytes: [*]u8 = @ptrCast(mapped orelse return error.VulkanFailure);
            @memcpy(bytes[0..impl.cold.used], impl.cold.bytes[0..impl.cold.used]);
        }
        try impl.begin();
        impl.recordCold(0);
        try impl.submit(.cold);
    }

    /// Retire an exact texture only with no live list or pending submission. No slot
    /// or descriptor is reused before the GPU has completed its last use.
    pub fn destroyTexture(self: *Offscreen, texture: render.Texture) Error!void {
        return self.retireTexture(texture, false);
    }

    /// Return the exclusive source grant only after all GPU reads retire.
    /// Success is the exact completed-release receipt for this occurrence.
    /// No generic texture retirement or frame abort releases the grant.
    pub fn releaseImportedTexture(self: *Offscreen, texture: render.Texture) Error!void {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        return self.retireTexture(texture, true);
    }

    fn retireTexture(self: *Offscreen, texture: render.Texture, imported: bool) Error!void {
        const impl = self.state();
        if (impl.failed) return error.BackendFailed;
        if (impl.pending != .none or impl.wsiBusy()) return error.GpuBusy;
        if (impl.list != null) return error.FrameActive;
        const resource = try impl.resources.lookup(texture);
        if (imported != (if (dmabuf_enabled) resource.foreign != null else false)) return error.InvalidStorage;
        if (!impl.options.compute_tiles) checked(vk.vkFreeDescriptorSets(impl.device.logical, impl.sampling.pool, 1, &resource.set)) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        if (resource.staged) impl.cold.cancel(texture.slot);
        impl.usage.textures -= 1;
        impl.usage.texture_bytes -= resource.payload();
        defer impl.resources.remove(texture);
        if (dmabuf_enabled and imported) {
            const foreign = resource.foreign.?;
            vk.vkDestroySemaphore(impl.device.logical, foreign.acquire, null);
            impl.import_count -= 1;
            impl.import_bytes -= resource.image.bytes;
            if (foreign.binding) |binding| {
                std.debug.assert(binding.owner == impl and binding.active());
                binding.idle = resource.image;
                impl.idle_imports.append(&binding.link);
                impl.idle_import_bytes += resource.image.bytes;
                impl.idle_import_count += 1;
                return;
            }
        } else if (resource.image.shared == null) impl.texture_commitment -= resource.image.bytes;
        resource.image.deinit(impl.device.logical);
    }

    /// Replace a contained region of one retained texture. The first
    /// upload initializes the whole image. Only first uploads are allowed
    /// during list admission. Source padding is not copied.
    pub fn updateTexture(self: *Offscreen, texture: render.Texture, origin: render.Offset, source: render.PixelView) Error!void {
        const impl = self.state();
        if (impl.failed) return error.BackendFailed;
        if (impl.pending != .none or impl.wsiBusy()) return error.GpuBusy;
        const resource = try impl.resources.lookup(texture);
        if (resource.staged) return error.TextureUnavailable;
        if (comptime dmabuf_enabled) {
            if (resource.foreign != null) return error.InvalidStorage;
        }
        // Only first upload of an unreferenced image can occur during
        // admission. Existing prepared sources remain immutable.
        if (impl.list) |active| {
            if (resource.ready or active.work != null) return error.FrameActive;
        }
        const extent = resource.extent;
        try source.validate();
        if (resource.format != .pixels or source.format != resource.format.pixels) return error.FormatMismatch;
        if (@as(u64, origin.x) + source.extent.width > extent.width or
            @as(u64, origin.y) + source.extent.height > extent.height) return error.InvalidSourceRegion;
        if (!resource.ready and (origin.x != 0 or origin.y != 0 or
            !std.meta.eql(extent, source.extent))) return error.TextureUnavailable;

        const row_bytes = @as(usize, source.extent.width) * source.format.bytesPerPixel();
        const size = row_bytes * source.extent.height;
        try impl.ensureTransfer(size);
        {
            // zig-audit: acknowledge anyopaque
            // reason: Vulkan maps the coherent transfer allocation through void**.
            var mapped: ?*anyopaque = null;
            checked(vk.vkMapMemory(impl.device.logical, impl.transfer.memory, 0, size, 0, &mapped)) catch |err| {
                if (err == error.DeviceLost) impl.failed = true;
                return err;
            };
            defer vk.vkUnmapMemory(impl.device.logical, impl.transfer.memory);
            // zig-audit: acknowledge ptr_cast
            // reason: The admitted coherent mapping contains exactly the uploaded bytes.
            const bytes: [*]u8 = @ptrCast(mapped orelse return error.VulkanFailure);
            for (0..source.extent.height) |row| {
                @memcpy(bytes[row * row_bytes ..][0..row_bytes], source.pixels[row * source.stride_bytes ..][0..row_bytes]);
            }
        }
        try impl.begin();
        impl.recordUpload(resource, origin, source.extent, 0);
        try impl.submit(.{ .upload = texture.slot });
    }

    /// Clear, then execute the complete painter-ordered list on the GPU.
    /// Admit every operation before recording and wait for the exact fence.
    pub fn draw(self: *Offscreen, background: render.Rgb, commands: []const Command) Error!void {
        try self.submitDraw(background, commands);
        try self.wait();
    }

    /// Admit, record and submit a single draw without waiting. The direct
    /// and retained-frame paths use the same owner-private command list.
    pub fn submitDraw(self: *Offscreen, background: render.Rgb, commands: []const Command) Error!void {
        const impl = self.state();
        const list = try self.beginList();
        errdefer list.abort() catch |err| std.debug.panic("direct list retirement: {t}", .{err});
        if (commands.len > impl.options.max_commands) return error.CommandBudget;
        try list.clear(background);
        for (commands) |operation| {
            switch (operation) {
                .fill => |fill| try impl.admitFill(fill),
                .sample => |sample| try impl.admitSample(.texture, sample, null),
            }
            if (impl.list.?.coordinates > impl.options.mapping_coordinates) return error.MappingBudget;
        }
        try list.submit();
    }

    /// Start an empty owner-private command list. The exact lease is the
    /// only authority to append, clear, submit or abort it.
    pub fn beginList(self: *Offscreen) Error!Recording {
        const impl = self.state();
        try self.requireIdle();
        return impl.openList(self, false, null);
    }

    /// Record directly into an exact export allocation's own extent.
    /// No selected internal target is resized, rebound or allocated.
    pub fn beginExportList(self: *Offscreen, id: ExportId) Error!Recording {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        try self.requireIdle();
        return impl.openList(self, false, id);
    }

    /// Allow one cached host list while a prior compute dispatch is pending.
    /// No GPU buffer, descriptor or image changes until that fence retires.
    pub fn beginOverlapList(self: *Offscreen) Error!Recording {
        const impl = self.state();
        if (impl.failed) return error.BackendFailed;
        if (impl.options.overlap_upload_bytes == 0) return error.BackendUnavailable;
        if (impl.wsiBusy() or (impl.pending != .none and impl.pending != .draw)) return error.GpuBusy;
        return impl.openList(self, true, null);
    }

    /// Exact current presentation occurrence, if the selected target is bound.
    pub fn currentPresentation(self: *Offscreen) ?PresentationId {
        const wsi = self.state().selectedWsi() orelse return null;
        return wsi.id;
    }

    /// Attach one exact idle target without changing selection.
    /// Caller holds the exact Wayland pin and exclusive foreign turn.
    pub fn attachWsi(self: *Offscreen, target: TargetId, handles: WaylandSurface) Error!PresentationId {
        if (comptime !wsi_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const entry = try impl.lookupTarget(target);
        return impl.attach(entry, handles, false) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
    }

    /// Retire an exact idle binding without destroying its render target.
    /// Caller must retire the corresponding Wayland lifetime pin afterward.
    pub fn detachWsi(self: *Offscreen, id: PresentationId) Error!void {
        if (comptime !wsi_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const wsi = try impl.lookupWsi(id);
        wsi.deinit(&impl.device);
        const entry = try impl.lookupTarget(id.target);
        entry.wsi = null;
    }

    /// Aggregate logical reservations for all independently bound surfaces.
    pub fn presentationUsage(self: *Offscreen) Error!PresentationUsage {
        return self.state().wsiUsage();
    }

    /// Selected physical DRM identity, never an implicit render-node fallback.
    pub fn dmabufDevice(self: *Offscreen) Error!DmaBufDevice {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        return self.state().device.export_device orelse error.PresentationUnavailable;
    }

    /// Validate an exact external image against actual Vulkan capabilities.
    pub fn supportsExport(self: *Offscreen, size: render.Extent, modifier: u64) Error!bool {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        if (impl.device.export_device == null) return error.PresentationUnavailable;
        try size.validate();
        return export_image.supports(impl.device.physical, size, modifier);
    }

    /// Check direct writes for the selected executor and modifier.
    pub fn supportsRenderExport(self: *Offscreen, size: render.Extent, modifier: u64) Error!bool {
        return self.supportsRenderExportFormat(size, modifier, .xrgb8888);
    }

    fn admitsRenderExportFormat(self: *Offscreen, pixel_format: DmaBufFormat, size: render.Extent) Error!bool {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        if (impl.device.export_device == null) return false;
        if (impl.options.compute_tiles) {
            if (pixel_format != .xrgb8888) return false;
            try size.validate();
            try impl.checkTileExtent(size);
            return true;
        }
        if (pixel_format == .abgr8888_premultiplied or (pixel_format == .argb8888_premultiplied and !impl.options.composite)) return false;
        try size.validate();
        if (size.width > max_sample_side or size.height > max_sample_side) return error.InvalidExtent;
        return true;
    }

    /// ARGB export is admitted only by the source-over raster executor.
    pub fn supportsRenderExportFormat(self: *Offscreen, size: render.Extent, modifier: u64, pixel_format: DmaBufFormat) Error!bool {
        if (!try self.admitsRenderExportFormat(pixel_format, size)) return false;
        const impl = self.state();
        if (impl.options.compute_tiles) return export_image.supportsCompute(impl.device.physical, size, modifier);
        return export_image.supportsRender(impl.device.physical, size, modifier, impl.options.composite);
    }

    /// Report exact exportable direct-write modifiers into caller storage, without
    /// requiring sampling import capability or allocating an image.
    pub fn renderExportModifiers(self: *Offscreen, pixel_format: DmaBufFormat, size: render.Extent, destination: []u64) Error![]const u64 {
        if (!try self.admitsRenderExportFormat(pixel_format, size)) return destination[0..0];
        const impl = self.state();
        if (impl.options.compute_tiles) return export_image.computeModifiers(impl.device.physical, size, destination);
        return export_image.renderExportModifiers(impl.device.physical, size, impl.options.composite, destination);
    }

    /// Query exact writable external-image attachment import capability.
    pub fn supportsRenderImport(self: *Offscreen, size: render.Extent, modifier: u64) Error!bool {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        if (impl.device.export_device == null or impl.options.compute_tiles) return false;
        try size.validate();
        if (size.width > max_sample_side or size.height > max_sample_side) return error.InvalidExtent;
        return export_image.supportsRenderImport(impl.device.physical, size, modifier, impl.options.composite);
    }

    /// Admit a caller-allocated direct raster destination. Preserve its
    /// exact storage identity and use the same export/write lifecycle.
    pub fn importRenderExport(self: *Offscreen, destination: DmaBufDestination) Error!ExportId {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        try self.requireIdle();
        const impl = self.state();
        if (impl.list != null) return error.FrameActive;
        if (destination.format != .xrgb8888) return error.FormatUnavailable;
        if (destination.render_device != (try self.dmabufDevice()).render) return error.WrongOwner;
        if (!try self.supportsRenderImport(destination.extent, destination.modifier)) return error.FormatUnavailable;
        if (destination.stride < @as(u64, destination.extent.width) * 4) return error.InvalidStride;
        try self.checkDestinationStorage(destination.memory_fd);
        return self.createExportImage(destination.extent, destination.modifier, .{ .raster = impl.pass }, destination, .xrgb8888, .external);
    }

    /// Allocate an independently sized export image
    /// for full redraws.
    pub fn createRenderExport(self: *Offscreen, size: render.Extent, modifier: u64) Error!ExportId {
        return self.createRenderExportFormat(size, modifier, .xrgb8888);
    }

    /// Allocate a typed direct export in the existing owner.
    pub fn createRenderExportFormat(self: *Offscreen, size: render.Extent, modifier: u64, pixel_format: DmaBufFormat) Error!ExportId {
        try self.requireIdle();
        if (self.state().list != null) return error.FrameActive;
        if (!try self.supportsRenderExportFormat(size, modifier, pixel_format)) return error.FormatUnavailable;
        return self.createExportImage(size, modifier, if (self.state().options.compute_tiles) .compute else .{ .raster = self.state().pass }, null, pixel_format, .external);
    }

    /// Allocate one GPU copy destination with the requested layout and placement.
    pub fn createExport(self: *Offscreen, size: render.Extent, options: ExportOptions) Error!ExportId {
        return self.createExportImage(size, options.modifier, .{ .copy = options.memory }, null, .xrgb8888, .external);
    }

    /// Allocate an explicitly local paired capture source in the same
    /// direct raster slot owner. Its storage is never published externally.
    pub fn createLocalCaptureSource(self: *Offscreen, size: render.Extent, modifier: u64, pixel_format: DmaBufFormat) Error!ExportId {
        if (!try self.supportsRenderExportFormat(size, modifier, pixel_format)) return error.FormatUnavailable;
        if (self.state().options.compute_tiles) return error.FormatUnavailable;
        return self.createExportImage(size, modifier, .{ .raster = self.state().pass }, null, pixel_format, .local_capture_source);
    }

    /// Admit the exact transfer-destination modifier for an existing
    /// caller-owned packed DMA-BUF. No rendering capability is required.
    pub fn supportsCaptureDestination(self: *Offscreen, pixel_format: DmaBufFormat, size: render.Extent, modifier: u64) Error!bool {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        if (impl.device.export_device == null or impl.options.compute_tiles or pixel_format == .abgr8888_premultiplied) return false;
        try size.validate();
        if (size.width > max_sample_side or size.height > max_sample_side) return error.InvalidExtent;
        return export_image.supportsCaptureDestination(impl.device.physical, size, modifier);
    }

    /// Import a one-shot writable capture destination. Unlike fresh raster
    /// imports, this backing already belongs to FOREIGN and retains pixels.
    /// Caller holds exclusive write admission; queueCaptureCopy requires
    /// the actual borrowed destination reservation sync-file.
    pub fn importCaptureDestination(self: *Offscreen, destination: DmaBufDestination) Error!ExportId {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        if (destination.render_device != (try self.dmabufDevice()).render) return error.WrongOwner;
        if (!try self.supportsCaptureDestination(destination.format, destination.extent, destination.modifier)) return error.FormatUnavailable;
        if (destination.stride < @as(u64, destination.extent.width) * 4) return error.InvalidStride;
        try self.checkDestinationStorage(destination.memory_fd);
        return self.createExportImage(destination.extent, destination.modifier, .{ .copy = .device_local }, destination, destination.format, .capture_destination);
    }

    fn checkDestinationStorage(self: *Offscreen, memory_fd: i32) Error!void {
        const impl = self.state();
        const storage = try render.dmabuf.storageIdentity(memory_fd);
        for (impl.resources.slots) |slot| {
            if (slot) |resource| if (resource.foreign) |foreign| {
                if (std.meta.eql(foreign.storage, storage)) return error.AliasedStorage;
            };
        }
        for (impl.exports) |slot| {
            if (slot) |entry| if (std.meta.eql(entry.storage, storage)) return error.AliasedStorage;
        }
    }

    fn createExportImage(self: *Offscreen, size: render.Extent, modifier: u64, writer: export_image.Image.Writer, imported: ?DmaBufDestination, pixel_format: DmaBufFormat, role: export_image.Image.Role) Error!ExportId {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        if (impl.device.export_device == null) return error.PresentationUnavailable;
        if (impl.export_count == impl.exports.len) return error.ExportLimit;
        if (impl.next_export_generation == std.math.maxInt(u64)) return error.IdentityExhausted;
        if (writer == .copy and imported == null and !try self.supportsExport(size, modifier)) return error.FormatUnavailable;
        if (impl.imageAllocationCount() + 2 > impl.device.properties.limits.maxMemoryAllocationCount) return error.MemoryBudget;
        const slot: u32 = for (impl.exports, 0..) |entry, i| {
            if (entry == null) break @intCast(i);
        } else return error.ExportLimit;
        const generation = impl.next_export_generation;
        impl.discardIdleImports();
        var entry = export_image.Image.init(impl.device.logical, impl.pool, impl.device.memory, size, modifier, impl.targetBudget(), generation, writer, impl.options.composite, imported, role) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        errdefer entry.deinit(impl.device.logical, impl.pool);
        if (compute_enabled and writer == .compute and impl.tiles.export_pipeline == null) {
            impl.tiles.export_pipeline = impl.tiles.createPipeline(impl.device.logical, @embedFile("tile-export.comp.spv")) catch |err| {
                if (err == error.DeviceLost) impl.failed = true;
                return err;
            };
        }
        if (writer == .raster and pixel_format == .argb8888_premultiplied) {
            impl.sampling.admitAlpha(impl.device.logical, impl.pass, impl.options.mapping_coordinates != 0) catch |err| {
                if (err == error.DeviceLost) impl.failed = true;
                return err;
            };
        }
        entry.info.format = pixel_format;
        impl.exports[slot] = entry;
        impl.next_export_generation += 1;
        impl.export_count += 1;
        impl.export_bytes += entry.info.allocation_bytes;
        return .{ .owner_identity = impl.resources.identity, .slot = slot, .generation = generation };
    }

    /// Borrow metadata for an exact live allocation.
    pub fn exportInfo(self: *Offscreen, id: ExportId) Error!ExportInfo {
        return (try self.state().lookupExport(id)).info;
    }

    /// Export the memory descriptor. Successful return transfers fd ownership.
    pub fn exportMemory(self: *Offscreen, id: ExportId) Error!ExportMemory {
        const impl = self.state();
        const entry = try impl.lookupExport(id);
        if (entry.role != .external) return error.PresentationUnavailable;
        return .{ .info = entry.info, .fd = try entry.memoryFd() };
    }

    /// Queue an exact GPU copy from the selected completed target.
    /// A reused image requires the preceding exact external release.
    /// The fd is borrowed; only a duplicate can be consumed by Vulkan.
    pub fn queueExport(self: *Offscreen, id: ExportId, release: ?ExportRelease) Error!ExportWrite {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const entry = try impl.lookupExport(id);
        if (entry.role != .external or entry.render_view != null) return error.PresentationUnavailable;
        if (!impl.target().ready) return error.ImageUnavailable;
        if (!std.meta.eql(entry.info.extent, impl.target().extent)) return error.InvalidExtent;
        try entry.checkRelease(id, release);
        if (release) |receipt| {
            // zig-audit: acknowledge discard
            // reason: Both pending and completed valid release fences may be imported.
            _ = try render.dmabuf.syncFileReady(receipt.fd);
        }
        if (impl.next_export_serial == std.math.maxInt(u64)) return error.IdentityExhausted;
        const serial = impl.next_export_serial;
        // Constructor and recording failures enqueue no work. No live
        // temporary import exists until the complete command is recorded.
        entry.ensureSemaphores(impl.device.logical, release != null) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        entry.prepareCopy(impl.device.family, impl.target().image.handle) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        return self.queueExportWrite(id, entry, if (release) |receipt| receipt.fd else null, entry.copy_command, serial);
    }

    fn captureFormat(source: DmaBufFormat, destination: DmaBufFormat) Error!void {
        if (source == .abgr8888_premultiplied or destination == .abgr8888_premultiplied or
            (source == .xrgb8888 and destination == .argb8888_premultiplied)) return error.FormatMismatch;
    }

    fn captureRegions(extent: render.Extent, regions: []const render.Rect) Error!void {
        if (regions.len == 0) return error.InvalidSourceRegion;
        if (regions.len > max_capture_regions) return error.CommandBudget;
        for (regions, 0..) |region, i| {
            // zig-audit: acknowledge discard
            // reason: Validate the exact nonempty crop; no clipping is implied.
            _ = try extent.crop(region);
            for (regions[0..i]) |prior| if (region.intersect(prior) != null) return error.InvalidSourceRegion;
        }
    }

    fn captureSource(self: *Offscreen, write: ExportWrite) Error!*export_image.Image {
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const entry = try impl.lookupExport(write.image);
        try entry.checkWrite(write);
        if (entry.role != .local_capture_source) return error.PresentationUnavailable;
        // requireIdle proves the exact producer fence already retired;
        // the local-only image remains in TRANSFER_SRC_OPTIMAL.
        return entry;
    }

    /// Copy an exact completed local capture occurrence into an existing
    /// client allocation. A real signaled implicit-reservation sync-file
    /// is required. No queue wait on an unresolved producer/consumer.
    /// Both source and destination stay owned until the exact write retires.
    pub fn queueCaptureCopy(self: *Offscreen, source: ExportWrite, destination: ExportId, acquire_fd: i32, regions: []const render.Rect) Error!ExportWrite {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        const input = try self.captureSource(source);
        const entry = try impl.lookupExport(destination);
        if (std.meta.eql(input.storage, entry.storage)) return error.AliasedStorage;
        if (entry.role != .capture_destination or entry.serial != null or entry.phase != .idle) return error.PresentationUnavailable;
        if (!std.meta.eql(input.info.extent, entry.info.extent)) return error.InvalidExtent;
        try captureFormat(input.info.format, entry.info.format);
        try captureRegions(input.info.extent, regions);
        if (acquire_fd < 0) return error.DescriptorFailure;
        try render.dmabuf.requireSignaled(acquire_fd);
        if (impl.next_export_serial == std.math.maxInt(u64)) return error.IdentityExhausted;
        const serial = impl.next_export_serial;
        entry.ensureSemaphores(impl.device.logical, true) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        entry.prepareCaptureCopy(impl.device.family, input.image, regions) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        return self.queueExportWrite(destination, entry, acquire_fd, entry.copy_command, serial);
    }

    fn queueExportWrite(self: *Offscreen, id: ExportId, entry: *export_image.Image, acquire_fd: ?i32, command: vk.VkCommandBuffer, serial: u64) Error!ExportWrite {
        const impl = self.state();
        try impl.checkExportResult(vk.vkResetFences(impl.device.logical, 1, &impl.fence));
        if (acquire_fd) |fd| entry.importRelease(impl.device.logical, fd) catch |err| {
            entry.discardReuse(impl.device.logical);
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        const waits = impl.readWaits(if (acquire_fd != null) entry.reuse else null, impl.list != null);
        const submission: vk.VkSubmitInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .waitSemaphoreCount = waits.count,
            .pWaitSemaphores = &waits.semaphores,
            .pWaitDstStageMask = &waits.stages,
            .commandBufferCount = 1,
            .pCommandBuffers = &command,
            .signalSemaphoreCount = 1,
            .pSignalSemaphores = &entry.completion,
        };
        checked(vk.vkQueueSubmit(impl.device.queue, 1, &submission, impl.fence)) catch |err| {
            switch (err) {
                // vkQueueSubmit guarantees no queued use and unchanged
                // resources on allocation refusal. Retire only the
                // unused temporary semaphore payload, not the image.
                error.HostMemoryExhausted, error.DeviceMemoryExhausted => if (acquire_fd != null) entry.discardReuse(impl.device.logical),
                // Unknown enqueue: preserve the objects and refuse
                // future execution. No blind destruction.
                else => impl.failed = true,
            }
            return err;
        };
        impl.pending = .{ .export_write = id.slot };
        if (impl.list != null) impl.readsQueued();
        entry.serial = serial;
        entry.phase = .submitted;
        impl.next_export_serial += 1;
        return .{ .image = id, .serial = serial };
    }

    /// Export the exact write's completion signal once, before or after
    /// its producer fence completes. Failure retains the write identity.
    pub fn exportCompletion(self: *Offscreen, write: ExportWrite) Error!i32 {
        const impl = self.state();
        const entry = try impl.lookupExport(write.image);
        try entry.checkWrite(write);
        if (entry.phase != .submitted) return error.StaleExport;
        if (impl.failed) return error.BackendFailed;
        return entry.completionFd(impl.device.logical) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
    }

    /// Observe this exact producer fence without waiting. The caller
    /// may drive this from its existing completion event loop.
    pub fn pollExport(self: *Offscreen, write: ExportWrite) Error!bool {
        return self.retireExport(write, 0);
    }

    /// Consume the producer fence only for this exact write.
    pub fn finishExport(self: *Offscreen, write: ExportWrite) Error!void {
        if (!try self.retireExport(write, timeout_ns)) return error.GpuTimeout;
    }

    fn retireExport(self: *Offscreen, write: ExportWrite, budget_ns: u64) Error!bool {
        const impl = self.state();
        const entry = try impl.lookupExport(write.image);
        try entry.checkWrite(write);
        if (impl.failed) return error.BackendFailed;
        if (impl.pending == .none) return true;
        if (impl.pending != .export_write or impl.pending.export_write != write.image.slot) return error.GpuBusy;
        return impl.complete(budget_ns);
    }

    /// Consume a completion receipt into external ownership after the
    /// caller queues the complete commit, before any foreign dispatch/flush.
    /// There is no implicit publication on successful FD extraction.
    pub fn publishExport(self: *Offscreen, write: ExportWrite) Error!void {
        const impl = self.state();
        const entry = try impl.lookupExport(write.image);
        try entry.checkWrite(write);
        if (entry.role != .external) return error.PresentationUnavailable;
        if (entry.phase != .ready) return error.ExportCompletionRequired;
        entry.phase = .published;
    }

    /// Retire an unpublished write, without fabricating a compositor
    /// release. The caller guarantees no queued commit references it.
    /// Timeout retains the exact write and semaphore for another attempt.
    pub fn cancelExport(self: *Offscreen, write: ExportWrite) Error!void {
        const impl = self.state();
        const entry = try impl.lookupExport(write.image);
        try entry.checkWrite(write);
        if (entry.phase == .published) return error.ExportReleaseRequired;
        if (impl.failed) return error.BackendFailed;
        if (impl.list != null) return error.FrameActive;
        try self.finishExport(write);
        entry.cancel(impl.device.logical);
    }

    /// Inspect the exact published write's borrowed external release.
    /// No wait, ownership transfer or state change. A valid pending
    /// sync-file returns false; an invalid or failed fence refuses.
    pub fn releaseReady(self: *Offscreen, receipt: ExportRelease) Error!bool {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        if (impl.failed) return error.BackendFailed;
        const entry = try impl.lookupExport(receipt.write.image);
        try entry.checkRelease(receipt.write.image, receipt);
        return render.dmabuf.syncFileReady(receipt.fd);
    }

    /// Retire unused storage or storage whose exact external release is
    /// already signalled. GPU completion is independently required.
    /// Caller has retired every external import/borrow of this storage.
    pub fn destroyExport(self: *Offscreen, id: ExportId, release: ?ExportRelease) Error!void {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const entry = try impl.lookupExport(id);
        try entry.checkRelease(id, release);
        if (release) |receipt| try render.dmabuf.requireSignaled(receipt.fd);
        impl.export_bytes -= entry.info.allocation_bytes;
        impl.export_count -= 1;
        entry.deinit(impl.device.logical, impl.pool);
        impl.exports[id.slot] = null;
    }

    /// Snapshot an exact binding without selecting or mutating it.
    pub fn presentationInfo(self: *Offscreen, id: PresentationId) Error!SwapchainInfo {
        const wsi = try self.state().lookupWsi(id);
        return .{
            .limits = wsi.handles.limits,
            .extent = wsi.extent,
            .image_count = wsi.image_count,
            .payload_bytes = try swapchainPayload(wsi.extent, wsi.image_count),
            .generation = wsi.generation,
            .peak_reserved_payload_bytes = wsi.peak_reserved_payload_bytes,
            .surface_lost = wsi.surface_lost,
        };
    }

    /// Snapshot the selected binding's separate logical WSI admission.
    pub fn swapchainInfo(self: *Offscreen) Error!SwapchainInfo {
        return self.presentationInfo(self.currentPresentation() orelse return error.PresentationUnavailable);
    }

    /// Present the exact selected binding and completed image.
    /// The copy and presentation-resource fences retire before the receipt.
    pub fn presentSurface(self: *Offscreen, id: PresentationId) Error!PresentOutcome {
        if (comptime !wsi_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        try self.requireIdle();
        if (impl.list != null) return error.FrameActive;
        const wsi = try impl.lookupWsi(id);
        if (impl.selectedWsi() != wsi) return error.PresentationNotSelected;
        if (!impl.target().ready) return error.ImageUnavailable;
        return wsi.present(impl) catch |err| {
            wsi.noteError(impl, err);
            return err;
        };
    }

    /// Present the selected completed target's attached surface.
    pub fn presentWsi(self: *Offscreen) Error!PresentOutcome {
        return self.presentSurface(self.currentPresentation() orelse return error.PresentationUnavailable);
    }

    /// Retire the exact selected binding's outstanding phase. Null means
    /// no completed enqueue; timeout retains the original obligations.
    pub fn recoverSurface(self: *Offscreen, id: PresentationId) Error!?PresentOutcome {
        if (comptime !wsi_enabled) return error.PresentationUnavailable;
        const impl = self.state();
        if (impl.list != null or impl.pending != .none) return error.GpuBusy;
        const wsi = try impl.lookupWsi(id);
        if (impl.selectedWsi() != wsi) return error.PresentationNotSelected;
        return wsi.recover(impl) catch |err| {
            wsi.noteError(impl, err);
            return err;
        };
    }

    /// Explicitly retire the selected binding's outstanding presentation.
    pub fn recoverWsi(self: *Offscreen) Error!?PresentOutcome {
        return self.recoverSurface(self.currentPresentation() orelse return error.PresentationUnavailable);
    }

    /// Explicit diagnostic GPU-to-host transfer, preserving target padding.
    /// Caller bytes change only after successful transfer completion and map.
    pub fn readback(self: *Offscreen, target: render.Target) Error!void {
        const impl = self.state();
        try target.validate();
        const extent = impl.target().extent;
        if (target.width_px != extent.width or target.height_px != extent.height) return error.InvalidExtent;
        if (impl.list != null) return error.FrameActive;
        if (impl.failed) return error.BackendFailed;
        if (impl.pending != .none or impl.wsiBusy()) return error.GpuBusy;
        if (!impl.target().ready) return error.ImageUnavailable;
        return self.readCaptureImage(impl.target().image.handle, target, &.{extent.bounds()});
    }

    /// Read the exact completed local capture occurrence into caller-owned
    /// packed XR24 or AR24 rows. Only the admitted damage and no padding is
    /// written. AR24 to XR24 ignores X; XR24 to AR24 is not a conversion.
    pub fn captureExport(self: *Offscreen, source: ExportWrite, target: render.Target, pixel_format: DmaBufFormat, regions: []const render.Rect) Error!void {
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const entry = try self.captureSource(source);
        try captureFormat(entry.info.format, pixel_format);
        try captureRegions(entry.info.extent, regions);
        try target.validate();
        if (target.width_px != entry.info.extent.width or target.height_px != entry.info.extent.height) return error.InvalidExtent;
        return self.readCaptureImage(entry.image, target, regions);
    }

    fn readCaptureImage(self: *Offscreen, image: vk.VkImage, target: render.Target, regions: []const render.Rect) Error!void {
        const impl = self.state();
        std.debug.assert(regions.len != 0);
        std.debug.assert(regions.len <= max_capture_regions);
        // The caller admitted disjoint nonempty regions within the validated
        // target. Pack each into tight rows, bounded by its full pixel span.
        var copies: [max_capture_regions]vk.VkBufferImageCopy = undefined;
        var bytes: usize = 0;
        for (regions, copies[0..regions.len]) |region, *copy| {
            copy.* = .{
                .bufferOffset = bytes,
                .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
                .imageOffset = .{ .x = region.x, .y = region.y, .z = 0 },
                .imageExtent = .{ .width = region.width, .height = region.height, .depth = 1 },
            };
            bytes += @as(usize, region.width) * region.height * 4;
        }
        std.debug.assert(bytes <= target.pixels.len);
        try impl.ensureTransfer(bytes);
        try impl.begin();
        vk.vkCmdCopyImageToBuffer(impl.command, image, vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, impl.transfer.buffer, @intCast(regions.len), &copies);
        const barrier: vk.VkBufferMemoryBarrier = .{
            .sType = vk.VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER,
            .srcAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT,
            .dstAccessMask = vk.VK_ACCESS_HOST_READ_BIT,
            .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .buffer = impl.transfer.buffer,
            .size = bytes,
        };
        vk.vkCmdPipelineBarrier(impl.command, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, vk.VK_PIPELINE_STAGE_HOST_BIT, 0, 0, null, 1, &barrier, 0, null);
        try impl.submit(.readback);
        // zig-audit: acknowledge anyopaque
        // reason: Vulkan returns the host-visible allocation through its void** ABI.
        var mapped: ?*anyopaque = null;
        checked(vk.vkMapMemory(impl.device.logical, impl.transfer.memory, 0, bytes, 0, &mapped)) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        defer vk.vkUnmapMemory(impl.device.logical, impl.transfer.memory);
        // zig-audit: acknowledge ptr_cast
        // reason: The mapped coherent range is exactly bytes readable bytes.
        const source: [*]const u8 = @ptrCast(mapped orelse return error.VulkanFailure);
        for (regions, copies[0..regions.len]) |region, copy| {
            const x = @as(usize, @intCast(region.x)) * 4;
            const y: usize = @intCast(region.y);
            const count = @as(usize, region.width) * 4;
            const start: usize = @intCast(copy.bufferOffset);
            for (0..region.height) |row| {
                @memcpy(target.pixels[(y + row) * target.stride_bytes + x ..][0..count], source[start + row * count ..][0..count]);
            }
        }
    }
};

/// Exact lease on the owner's admitted draw list. It never exposes
/// prepared records or caller-forgeable admission metadata.
pub const Recording = struct {
    owner: *Offscreen,
    owner_identity: u64,
    serial: u64,

    fn live(self: Recording) render.Error!*State {
        const impl = self.owner.state();
        if (self.owner_identity != impl.resources.identity) return error.WrongOwner;
        const active = impl.list orelse return error.StaleFrame;
        if (active.serial != self.serial) return error.StaleFrame;
        return impl;
    }

    fn writable(self: Recording) Error!*State {
        const impl = try self.live();
        if (impl.failed) return error.BackendFailed;
        if (!impl.list.?.overlap or (impl.pending != .none and impl.pending != .draw)) try self.owner.requireIdle();
        if (impl.list.?.work != null) return error.FrameActive;
        return impl;
    }

    /// Discard earlier admitted commands and start from a complete clear.
    pub fn clear(self: Recording, color: render.Rgb) Error!void {
        const impl = try self.writable();
        impl.list.?.used = 0;
        impl.list.?.coordinates = 0;
        impl.list.?.axis_count = 0;
        impl.list.?.has_rounding = false;
        impl.list.?.load = .{ .clear = color };
        impl.list.?.transparent = false;
        impl.list.?.upload = null;
        impl.list.?.sampled_targets = 0;
        impl.list.?.imported_reads = 0;
        impl.list.?.group_space = .{};
    }

    /// Clear to transparent black, only on an explicit ARGB export.
    pub fn clearTransparent(self: Recording) Error!void {
        const impl = try self.writable();
        const id = impl.list.?.export_id orelse return error.PresentationUnavailable;
        if ((try impl.lookupExport(id)).info.format != .argb8888_premultiplied) return error.FormatUnavailable;
        try self.clear(.{ .red = 0, .green = 0, .blue = 0 });
        impl.list.?.transparent = true;
    }

    /// Retain the selected completed image and discard earlier unsubmitted
    /// operations. Both GPU executors admit idle preservation.
    /// Overlapping preserve recordings are not yet admitted.
    pub fn preserve(self: Recording) Error!void {
        const impl = try self.writable();
        if (impl.list.?.overlap or impl.list.?.export_id != null) return error.BackendUnavailable;
        if (!impl.target().ready) return error.ImageUnavailable;
        impl.list.?.used = 0;
        impl.list.?.coordinates = 0;
        impl.list.?.axis_count = 0;
        impl.list.?.has_rounding = false;
        impl.list.?.load = .preserve;
        impl.list.?.upload = null;
        impl.list.?.sampled_targets = 0;
        impl.list.?.imported_reads = 0;
        impl.list.?.group_space = .{};
    }

    /// Admit a command already expressed in physical target coordinates.
    /// This is the same physical vocabulary as submitDraw; a logical
    /// destination must instead enter through the geometry API.
    pub fn drawPhysical(self: Recording, operation: Command) Error!void {
        const impl = try self.writable();
        switch (operation) {
            .fill => |fill| try impl.admitFill(fill),
            .sample => |value| {
                if (value.destination == .logical) return error.InvalidGeometry;
                try impl.admitSample(.texture, value, null);
            },
        }
    }

    /// Composite painter-ordered physical layers inside one region, then
    /// sample their premultiplied result through the original curve once.
    /// Admission is atomic and consumes one command plus visible layers.
    pub fn drawRoundedGroup(self: Recording, region: render.Rect, clip: render.RoundedClip, layers: []const Command) Error!void {
        const impl = try self.writable();
        const extent = impl.options.group_extent orelse return error.BackendUnavailable;
        const active = &impl.list.?;
        try region.validate();
        const projected = try clip.project(active.extent);
        const visible = if (projected) |p| p.visible.intersect(region) else null;
        if (layers.len > impl.options.max_commands) return error.CommandBudget;
        if (layers.len == 0) return;
        const before = active.*;
        errdefer active.* = before;
        const first = if (visible != null) try impl.reserveCommand() else active.used;
        const bounds = visible orelse render.Rect{ .x = 0, .y = 0, .width = 0, .height = 0 };
        for (layers) |layer| switch (layer) {
            .fill => |fill| {
                try fill.rect.validate();
                if (fill.rect.intersect(bounds)) |rect| try impl.admitFill(.{ .rect = rect, .color = fill.color });
            },
            .sample => |value| {
                if (value.destination == .logical or value.rounded_clip != null) return error.InvalidGeometry;
                var clipped_sample = value;
                if (clipped_sample.clip) |scissor| {
                    try scissor.validate();
                    clipped_sample.clip = bounds.intersect(scissor) orelse .{ .x = 0, .y = 0, .width = 0, .height = 0 };
                } else clipped_sample.clip = bounds;
                try impl.admitSample(.texture, clipped_sample, null);
            },
        };
        if (visible == null or active.used == first + 1) {
            active.* = before;
            return;
        }
        const shape = projected.?.shape;
        const placement = try active.group_space.reserve(extent, bounds.width, bounds.height);
        const shift: render.Rect = .{ .x = placement.x - bounds.x, .y = placement.y - bounds.y, .width = 0, .height = 0 };
        for (impl.prepared[first + 1 .. active.used]) |*operation| {
            switch (operation.*) {
                .fill => |*fill| fill.rect = try fill.rect.translated(shift),
                .sample => |*entry| {
                    entry.rect = try entry.rect.translated(shift);
                    entry.mapping.destination[0] = std.math.add(i32, entry.mapping.destination[0], shift.x) catch return error.InvalidGeometry;
                    entry.mapping.destination[1] = std.math.add(i32, entry.mapping.destination[1], shift.y) catch return error.InvalidGeometry;
                },
                // zig-audit: acknowledge unreachable
                // reason: Only physical fill and sample layers are admitted above.
                .rounded, .group => unreachable,
            }
        }
        impl.prepared[first] = .{ .group = .{
            .rect = bounds,
            .layers = @intCast(active.used - first - 1),
            .mapping = .{
                .source = .{ placement.x, placement.y, @intCast(placement.width), @intCast(placement.height) },
                .destination = .{ bounds.x, bounds.y, @intCast(bounds.width), @intCast(bounds.height) },
                .linear_filter = 0,
                .source_format = 3,
                .opacity = 255,
                .tint = 0xffffff,
                .clip_bounds = .{ shape.bounds.x, shape.bounds.y, @intCast(shape.bounds.width), @intCast(shape.bounds.height) },
                .clip_curve = shape.clipCurve(),
            },
        } };
    }

    /// Project and admit a logical fill without a second validation pass.
    pub fn fillLogical(self: Recording, geometry: render.Geometry, local: render.FractionalRect, color: render.Rgb) Error!void {
        const impl = try self.writable();
        const rect = (try geometry.project(impl.list.?.extent, local)) orelse return;
        impl.putCommand(try impl.reserveCommand(), .{ .fill = .{ .rect = rect, .color = color } });
    }

    /// Project one rounded fill or inset border and admit exactly one
    /// ordinary painter-order record. No texture or axis table.
    pub fn roundedRect(self: Recording, geometry: render.Geometry, local: render.FractionalRect, style: render.RoundedPaint) Error!void {
        const impl = try self.writable();
        if (!impl.options.rounded_geometry) return error.BackendUnavailable;
        const p = (try geometry.roundedProjection(impl.list.?.extent, local, style)) orelse return;
        if (style.opacity == 0) return;
        const shape = p.shape;
        if (style.opacity == 255 and style.stroke == null and (shape.rx == 0 or shape.ry == 0)) {
            impl.putCommand(try impl.reserveCommand(), .{ .fill = .{ .rect = p.visible, .color = style.color } });
            return;
        }
        const m: draw_records.Mapping = .{ .source = .{ shape.bounds.x, shape.bounds.y, @intCast(shape.bounds.width), @intCast(shape.bounds.height) }, .destination = .{ @intCast(shape.rx), @intCast(shape.ry), @intCast(shape.inset_x), @intCast(shape.inset_y) }, .linear_filter = @backingInt(shape.corner_style), .source_format = 0, .opacity = style.opacity, .tint = style.color.word() };
        impl.putCommand(try impl.reserveCommand(), .{ .rounded = .{ .rect = p.visible, .mapping = m } });
        impl.list.?.has_rounding = true;
    }

    /// One nearest one-to-one retained coverage sample.
    pub const Mask = render.Mask;

    /// Append an ordered atlas run. No borrowed storage survives the call.
    /// Restore all list counters on failure, including mapped fallback axes.
    pub fn masks(self: Recording, texture: render.Texture, geometry: render.Geometry, items: []const Mask) Error!void {
        const impl = try self.writable();
        const active = &impl.list.?;
        const resource = try impl.resources.lookup(texture);
        if (!resource.ready and !resource.staged) return error.TextureUnavailable;
        if (resource.format != .pixels or resource.format.pixels != .alpha8) return error.FormatMismatch;
        if (impl.options.mapping_coordinates == 0) return error.MappingUnavailable;
        try geometry.validate(active.extent);
        const vp = geometry.viewport;
        const unit = vp.logical.width == vp.physical.width and vp.logical.height == vp.physical.height;
        const saved = active.*;
        errdefer active.* = saved;
        for (items) |item| {
            if (!impl.options.composite and item.opacity != 255) return error.CompositeUnavailable;
            const src = try resource.extent.crop(item.source);
            const local: render.Rect = .{ .x = item.x, .y = item.y, .width = src.width, .height = src.height };
            const absolute = try local.translated(geometry.bounds);
            const clipped = absolute.intersect(geometry.clip orelse continue) orelse continue;
            if (item.opacity == 0) continue;
            // A clipped draw may fit even if its uncut physical edge does not.
            const integral = if (unit) absolute.translated(vp.physical) catch null else null;
            const dest = integral orelse {
                try self.sample(texture, geometry, .{
                    .source = src,
                    .destination = render.FractionalRect.fromRect(local),
                    .filter = .nearest,
                    .opacity = item.opacity,
                }, item.tint, true);
                continue;
            };
            const visible = try clipped.translated(vp.physical);
            impl.putCommand(try impl.reserveCommand(), .{ .sample = .{
                .rect = visible,
                .slot = texture.slot,
                .mapping = .{
                    .source = .{ src.x, src.y, @intCast(src.width), @intCast(src.height) },
                    .destination = .{ dest.x, dest.y, @intCast(src.width), @intCast(src.height) },
                    .linear_filter = 0,
                    .source_format = resource.format.sampleCode(),
                    .opacity = item.opacity,
                    .tint = item.tint.word(),
                },
            } });
        }
    }

    /// Admit a logical retained draw once. Geometry is validated here;
    /// no geometry borrow or raw command survives the append.
    pub fn sample(self: Recording, texture: render.Texture, geometry: render.Geometry, options: render.Sample, tint: render.Rgb, mask: bool) Error!void {
        const impl = try self.writable();
        const logical: LogicalDestination = .{ .geometry = geometry, .rect = options.destination };
        try impl.admitSample(.texture, .{
            .texture = texture,
            .source = options.source,
            .destination = .{ .logical = &logical },
            .rounded_clip = options.rounded_clip,
            .filter = options.filter,
            .opacity = options.opacity,
            .tint = tint,
        }, mask);
    }

    /// Borrow the current completed backing of an unselected target
    /// for this exact ordinary recording and its eventual fence.
    pub fn sampleTarget(self: Recording, id: TargetId, geometry: render.Geometry, options: render.Sample) Error!void {
        const impl = try self.writable();
        if (!impl.options.sample_targets or impl.list.?.overlap) return error.BackendUnavailable;
        const logical: LogicalDestination = .{ .geometry = geometry, .rect = options.destination };
        try impl.admitSample(.target, .{
            .target = id,
            .source = options.source,
            .destination = .{ .logical = &logical },
            .rounded_clip = options.rounded_clip,
            .filter = options.filter,
            .opacity = options.opacity,
        }, null);
    }

    /// Copy one full update into bounded cached staging. It defines the
    /// texture contents for every draw in this list; no caller borrow.
    pub fn stageTexture(self: Recording, texture: render.Texture, source: render.PixelView) Error!void {
        const impl = try self.writable();
        if (!impl.list.?.overlap and !(impl.options.compute_tiles and impl.list.?.export_id != null and impl.options.overlap_upload_bytes != 0)) return error.BackendUnavailable;
        if (impl.list.?.load == null) return error.ImageUnavailable;
        if (impl.list.?.upload != null) return error.CommandBudget;
        const resource = try impl.resources.lookup(texture);
        if (!resource.ready) return error.TextureUnavailable;
        try source.validate();
        if (resource.format != .pixels or source.format != resource.format.pixels) return error.FormatMismatch;
        if (!std.meta.eql(source.extent, resource.extent)) return error.InvalidSourceRegion;
        const row_bytes = @as(usize, source.extent.width) * source.format.bytesPerPixel();
        const size = row_bytes * source.extent.height;
        if (size > impl.tiles.upload.len) return error.TextureBudget;
        for (0..source.extent.height) |row|
            @memcpy(impl.tiles.upload[row * row_bytes ..][0..row_bytes], source.pixels[row * source.stride_bytes ..][0..row_bytes]);
        impl.list.?.upload = .{ .slot = texture.slot, .bytes = size };
    }

    /// Seal the host-only list and build its tile tables in cached RAM.
    /// No GPU wait or change to the previously submitted image.
    pub fn prepare(self: Recording) Error!void {
        const impl = try self.writable();
        if (!impl.list.?.overlap) return error.BackendUnavailable;
        const active = impl.list.?;
        const load = active.load orelse return error.ImageUnavailable;
        if (active.coordinates > impl.options.mapping_coordinates) return error.MappingBudget;
        impl.list.?.work = try impl.prepareTiles(active.used, active.coordinates, load);
    }

    /// Abandon the list even after a failed or pending cold upload.
    /// This does not retire outstanding GPU work or change the last image.
    pub fn abort(self: Recording) render.Error!void {
        const impl = try self.live();
        impl.list = null;
    }

    /// Submit the owned prepared list, consuming the lease on success.
    /// All capacity checks precede target mutation; refusal retains the
    /// lease so the caller can explicitly abort or clear it.
    pub fn submit(self: Recording) Error!void {
        const impl = try self.live();
        try self.owner.requireIdle();
        const active = impl.list.?;
        if (active.export_id != null) return error.PresentationUnavailable;
        const load = active.load orelse return error.ImageUnavailable;
        if (load == .preserve and !impl.target().ready) return error.ImageUnavailable;
        const coordinate_count = active.coordinates;
        if (coordinate_count > impl.options.mapping_coordinates) return error.MappingBudget;
        if (compute_enabled and impl.options.compute_tiles) {
            const work = active.work orelse try impl.prepareTiles(active.used, coordinate_count, load);
            try impl.recordDispatch(work, null);
        } else try recordRaster(impl, null);
        try impl.queue(.draw);
        impl.list = null;
    }

    /// Render the same admitted list directly into externally shareable
    /// storage. No intermediate image, copy command or readback. A
    /// pending consumer release refuses instead of blocking our queue.
    pub fn submitExport(self: Recording, id: ExportId, release: ?ExportRelease) Error!ExportWrite {
        return self.submitDirect(id, release, .external);
    }

    /// Submit a paired local capture occurrence without external storage
    /// publication or ownership transfer. Completion may still be exported
    /// to the implicit reservations of the sampled inputs.
    pub fn submitLocalExport(self: Recording, id: ExportId) Error!ExportWrite {
        return self.submitDirect(id, null, .local_capture_source);
    }

    fn submitDirect(self: Recording, id: ExportId, release: ?ExportRelease, role: export_image.Image.Role) Error!ExportWrite {
        const impl = try self.live();
        try self.owner.requireIdle();
        if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
        const active = impl.list.?;
        if (active.load == null or active.load.? != .clear) return error.ImageUnavailable;
        if (!impl.options.compute_tiles and (impl.cold.used != 0 or active.upload != null)) return error.ImageUnavailable;
        if (active.coordinates > impl.options.mapping_coordinates) return error.MappingBudget;
        const entry = try impl.lookupExport(id);
        if (entry.render_view == null or entry.role != role) return error.PresentationUnavailable;
        const selected = active.export_id orelse return error.PresentationUnavailable;
        if (!std.meta.eql(selected, id)) return error.StaleExport;
        if (!std.meta.eql(entry.info.extent, active.extent)) return error.InvalidExtent;
        try entry.checkRelease(id, release);
        if (release) |receipt| try render.dmabuf.requireSignaled(receipt.fd);
        if (impl.next_export_serial == std.math.maxInt(u64)) return error.IdentityExhausted;
        const serial = impl.next_export_serial;
        entry.ensureSemaphores(impl.device.logical, release != null) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        // Only the idle shared descriptor set is rebound. On refusal
        // with known no enqueue restore it; unknown work stays owned.
        errdefer if (!impl.failed) impl.bindTarget(impl.target().image.view, impl.transfer, false);
        if (compute_enabled and impl.options.compute_tiles) {
            const work = try impl.prepareTiles(active.used, active.coordinates, active.load.?);
            try impl.recordDispatch(work, entry);
        } else try recordRaster(impl, entry);
        try impl.checkExportResult(vk.vkEndCommandBuffer(impl.command));
        const write = try self.owner.queueExportWrite(id, entry, if (release) |receipt| receipt.fd else null, impl.command, serial);
        impl.list = null;
        return write;
    }

    fn recordRaster(impl: *State, destination: ?*export_image.Image) Error!void {
        const active = impl.list.?;
        const load = active.load.?;
        const coordinate_count = active.coordinates;
        const commands = impl.prepared[0..active.used];
        const coordinate_bytes = @as(usize, coordinate_count) * 4;
        const payload_bytes = coordinate_bytes + impl.cold.used;
        try impl.ensureTransfer(payload_bytes);
        if (destination) |entry| impl.bindTarget(entry.render_view, impl.transfer, false);
        if (payload_bytes != 0) {
            // zig-audit: acknowledge anyopaque
            // reason: Vulkan maps the coherent transfer allocation through void**.
            var mapped: ?*anyopaque = null;
            checked(vk.vkMapMemory(impl.device.logical, impl.transfer.memory, 0, payload_bytes, 0, &mapped)) catch |err| {
                if (err == error.DeviceLost) impl.failed = true;
                return err;
            };
            // Coherent host writes are complete before queue submission;
            // the exact fence protects reuse by upload/readback/next draw.
            defer vk.vkUnmapMemory(impl.device.logical, impl.transfer.memory);
            // zig-audit: acknowledge ptr_cast
            // reason: The admitted coherent mapping contains coordinate_count u32s.
            // zig-audit: acknowledge align_cast
            // reason: Vulkan offset-zero mapping alignment is sufficient for u32.
            const coordinates: [*]u32 = @ptrCast(@alignCast(mapped orelse return error.VulkanFailure));
            // zig-audit: acknowledge ptr_cast
            // reason: The admitted mapping contains the aligned coordinate prefix and copied cold bytes.
            const payload: [*]u8 = @ptrCast(coordinates);
            @memcpy(payload[coordinate_bytes..][0..impl.cold.used], impl.cold.bytes[0..impl.cold.used]);
            var axis_index: usize = 0;
            for (commands) |*operation| {
                if (operation.* != .sample) continue;
                const entry = &operation.sample;
                if (entry.mapping.linear_filter & 2 == 0) continue;
                const axes = impl.axes[axis_index];
                axis_index += 1;
                const visible = entry.rect;
                const start: usize = @intCast(entry.mapping.destination[3]);
                axes.mapping.horizontal.writeCoordinates(axes.x, coordinates[start..][0..visible.width]);
                axes.mapping.vertical.writeCoordinates(axes.y, coordinates[start + visible.width ..][0..visible.height]);
            }
            std.debug.assert(axis_index == active.axis_count);
        }
        try impl.begin();
        if (destination) |entry| {
            entry.acquireRender(impl.command, impl.device.family);
        } else {
            impl.target().ready = false;
        }
        impl.recordCold(coordinate_bytes);
        impl.transitionImportedReads(true);
        if (active.group_space.height != 0) {
            const group = impl.group_image.?;
            const size = impl.options.group_extent.?;
            const transparent = std.mem.zeroes(vk.VkClearValue);
            const group_begin: vk.VkRenderPassBeginInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
                .renderPass = impl.pass,
                .framebuffer = group.framebuffer,
                .renderArea = .{ .extent = .{ .width = size.width, .height = active.group_space.y + active.group_space.height } },
                .clearValueCount = 1,
                .pClearValues = &transparent,
            };
            vk.vkCmdBeginRenderPass(impl.command, &group_begin, vk.VK_SUBPASS_CONTENTS_INLINE);
            var index: usize = 0;
            while (index < commands.len) : (index += 1) {
                if (commands[index] != .group) continue;
                const end = index + 1 + commands[index].group.layers;
                impl.sampling.record(impl.command, impl.options, size, impl.resources.slots, commands[index + 1 .. end], true, impl.sampling.group_frame_set);
                index = end - 1;
            }
            vk.vkCmdEndRenderPass(impl.command);
            const barrier: vk.VkImageMemoryBarrier = .{
                .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
                .srcAccessMask = vk.VK_ACCESS_MEMORY_WRITE_BIT,
                .dstAccessMask = vk.VK_ACCESS_SHADER_READ_BIT,
                .oldLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                .newLayout = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
                .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
                .image = group.handle,
                .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
            };
            vk.vkCmdPipelineBarrier(impl.command, vk.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, vk.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0, null, 0, null, 1, &barrier);
        }
        const extent = active.extent;
        const alpha = if (destination) |entry| entry.info.format == .argb8888_premultiplied else false;
        const clear_value = if (load == .clear) raster_executor.clearColor(load.clear, alpha and !active.transparent) else std.mem.zeroes(vk.VkClearValue);
        const begin: vk.VkRenderPassBeginInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
            .renderPass = if (load == .preserve) impl.preserve_pass else impl.pass,
            .framebuffer = if (destination) |entry| entry.framebuffer else impl.target().image.framebuffer,
            .renderArea = .{ .extent = .{ .width = extent.width, .height = extent.height } },
            .clearValueCount = @intFromBool(load == .clear),
            .pClearValues = if (load == .clear) &clear_value else null,
        };
        vk.vkCmdBeginRenderPass(impl.command, &begin, vk.VK_SUBPASS_CONTENTS_INLINE);
        impl.sampling.record(impl.command, impl.options, extent, impl.resources.slots, commands, alpha, impl.sampling.frame_set);
        vk.vkCmdEndRenderPass(impl.command);
        impl.transitionImportedReads(false);
        if (destination) |entry| entry.releaseRender(impl.command, impl.device.family);
    }
};

test "compute descriptor admission uses exact admitted image capacity" {
    if (comptime !compute_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var options: Options = .{
        .extent = .{ .width = 8, .height = 8 },
        .max_targets = 3,
        .max_textures = 2,
        .max_texture_bytes = 4,
        .max_commands = 4,
        .mapping_coordinates = 32,
        .composite = true,
        .compute_tiles = true,
        .max_allocation_bytes = 1024 * 1024,
    };
    const ordinary = try Offscreen.init(allocator, options);
    defer ordinary.deinit() catch |err| std.debug.panic("ordinary descriptor retirement: {t}", .{err});
    try std.testing.expectEqual(@as(u32, 2), ordinary.state().tiles.sampled_images);
    options.sample_targets = true;
    const sampled = try Offscreen.init(allocator, options);
    defer sampled.deinit() catch |err| std.debug.panic("sampled descriptor retirement: {t}", .{err});
    const impl = sampled.state();
    try std.testing.expectEqual(@as(u32, 5), impl.tiles.sampled_images);

    // Borrow the actual device handles with deliberately narrowed reported
    // descriptor ceilings. The real layout/pipeline must fit that admission.
    var narrow = impl.device;
    narrow.properties.limits.maxPerStageDescriptorSamplers = 5;
    narrow.properties.limits.maxPerStageDescriptorSampledImages = 5;
    narrow.properties.limits.maxDescriptorSetSamplers = 5;
    narrow.properties.limits.maxDescriptorSetSampledImages = 5;
    narrow.properties.limits.maxPerStageResources = 7;
    var exact = try Tiles.init(allocator, &narrow, impl.target().image.view, impl.transfer, impl.tiles.work.len, 0, 5, false);
    defer exact.deinit(allocator, narrow.logical);
    try std.testing.expectEqual(@as(u32, 5), exact.sampled_images);
    try std.testing.expectError(error.DeviceUnavailable, Tiles.init(allocator, &narrow, impl.target().image.view, impl.transfer, impl.tiles.work.len, 0, 6, false));
}

test "WSI present results preserve exact enqueue obligations" {
    const cases = [_]struct { result: vk.VkResult, expected: Wsi.Enqueue }{
        .{ .result = vk.VK_SUCCESS, .expected = .accepted },
        .{ .result = vk.VK_SUBOPTIMAL_KHR, .expected = .accepted },
        .{ .result = vk.VK_ERROR_OUT_OF_DATE_KHR, .expected = .rejected },
        .{ .result = vk.VK_ERROR_SURFACE_LOST_KHR, .expected = .rejected },
        .{ .result = vk.VK_ERROR_FULL_SCREEN_EXCLUSIVE_MODE_LOST_EXT, .expected = .rejected },
        .{ .result = vk.VK_ERROR_PRESENT_TIMING_QUEUE_FULL_EXT, .expected = .rejected },
        .{ .result = vk.VK_ERROR_OUT_OF_HOST_MEMORY, .expected = .refused },
        .{ .result = vk.VK_ERROR_OUT_OF_DEVICE_MEMORY, .expected = .refused },
        .{ .result = vk.VK_ERROR_DEVICE_LOST, .expected = .lost },
        .{ .result = vk.VK_ERROR_UNKNOWN, .expected = .unknown },
        .{ .result = vk.VK_ERROR_VALIDATION_FAILED, .expected = .unknown },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, Wsi.classifyPresent(case.result));
}

test "logical swapchain reservation bounds both generations and returned image count" {
    const extent: render.Extent = .{ .width = 1280, .height = 720 };
    const old = try swapchainPayload(.{ .width = 640, .height = 480 }, 3);
    const next = try swapchainPayload(extent, 4);
    const exact = old + next;
    const limits: SwapchainLimits = .{ .max_images = 4, .max_live_payload_bytes = exact };
    const plan = try limits.admit(old, extent, 2, 0);
    try std.testing.expectEqual(@as(u32, 3), plan.requested);
    try std.testing.expectEqual(@as(u32, 4), plan.maximum);
    try std.testing.expectEqual(exact, plan.reserved_bytes);
    try plan.accept(3);
    try plan.accept(4);
    try std.testing.expectError(error.SwapchainBudget, plan.accept(2));
    try std.testing.expectError(error.SwapchainBudget, plan.accept(5));
    const capped = try limits.admit(old, extent, 2, 2);
    try std.testing.expectEqual(@as(u32, 2), capped.requested);
    try std.testing.expectEqual(@as(u32, 2), capped.maximum);
    try std.testing.expectError(error.SwapchainBudget, limits.admit(old, extent, 5, 0));
    try std.testing.expectError(error.SwapchainBudget, limits.admit(old, extent, 0, 0));
    const smaller: SwapchainLimits = .{ .max_images = 4, .max_live_payload_bytes = exact - 1 };
    try std.testing.expectError(error.SwapchainBudget, smaller.admit(old, extent, 2, 0));
    try std.testing.expectError(error.SwapchainBudget, limits.admit(exact + 1, extent, 2, 0));
    try std.testing.expectError(error.ArithmeticOverflow, swapchainPayload(.{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32) }, 8));
}

fn directExportProofAdmission(extent: render.Extent, imports: bool) !struct { config: DmaBufOptions, modifier: u64 } {
    var device = try Device.init(0, false, null, null);
    defer device.deinit();
    const identity = (try export_image.deviceIdentity(device.physical)) orelse return error.SkipZigTest;
    const config: DmaBufOptions = .{
        .render_major = @intCast(((identity.render >> 8) & 0xfff) | ((identity.render >> 32) & ~@as(u64, 0xfff))),
        .render_minor = @intCast((identity.render & 0xff) | ((identity.render >> 12) & ~@as(u64, 0xff))),
        .max_images = 1,
    };
    const admitted = export_image.admitDevice(device.physical);
    const modifier: ?u64 = blk: {
        admitted catch break :blk null;
        var properties: vk.VkDrmFormatModifierPropertiesListEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT };
        // zig-audit: acknowledge ptr_cast
        // reason: Query the actual physical device's explicit modifier table.
        var query: vk.VkFormatProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext = @ptrCast(&properties) };
        vk.vkGetPhysicalDeviceFormatProperties2(device.physical, gpu_allocations.format, &query);
        var available: [256]vk.VkDrmFormatModifierPropertiesEXT = undefined;
        if (properties.drmFormatModifierCount > available.len) break :blk null;
        properties.pDrmFormatModifierProperties = &available;
        vk.vkGetPhysicalDeviceFormatProperties2(device.physical, gpu_allocations.format, &query);
        if (properties.drmFormatModifierCount > available.len) break :blk null;
        for (available[0..properties.drmFormatModifierCount]) |entry| {
            if (try export_image.supportsRender(device.physical, extent, entry.drmFormatModifier, true) and
                (!imports or try export_image.supportsImport(device.physical, gpu_allocations.imageFormat(.xrgb8888), extent, entry.drmFormatModifier)))
                break :blk entry.drmFormatModifier;
        }
        break :blk null;
    };
    return .{ .config = config, .modifier = modifier orelse return error.SkipZigTest };
}

// Hardware qualification uses the same physical-device capabilities as
// the runtime. No fixed GPU model, node number or modifier in the test.
test "direct raster export retains exact image and fence ownership" {
    if (comptime !dmabuf_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    const linux = std.os.linux;
    const extent: render.Extent = .{ .width = 64, .height = 48 };
    var admission = try directExportProofAdmission(extent, false);
    admission.config.max_images = 2;
    const owner = try Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .max_allocation_bytes = 16 * 1024 * 1024,
        .max_commands = 4,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .composite = true,
        .mapping_coordinates = 128,
        .dmabuf = admission.config,
    });
    defer owner.deinit() catch |err| std.debug.panic("export proof retirement: {t}", .{err});
    const texture = try owner.allocateTexture(.{ .width = 1, .height = 1 }, .rgba8);
    defer owner.destroyTexture(texture) catch |err| std.debug.panic("texture proof retirement: {t}", .{err});
    try owner.updateTexture(texture, .{ .x = 0, .y = 0 }, try render.PixelView.init(&.{ 255, 0, 0, 128 }, .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .rgba8,
    }));
    const clear: render.Rgb = .{ .red = 0, .green = 0, .blue = 255 };
    try owner.draw(clear, &.{});
    const target = owner.currentTarget();
    const id = try owner.createRenderExport(extent, admission.modifier);
    const memory = try owner.exportMemory(id);
    // zig-audit: acknowledge discard
    // reason: Close consumes the owned descriptor even on error.
    defer _ = linux.close(memory.fd);
    const small = try owner.createRenderExport(.{ .width = 23, .height = 19 }, admission.modifier);
    try std.testing.expectError(error.ExportLimit, owner.createRenderExport(extent, admission.modifier));
    try std.testing.expectError(error.PresentationUnavailable, owner.queueExport(id, null));
    try std.testing.expectError(error.ExportBusy, owner.deinit());
    const list = try owner.beginExportList(id);
    try list.clear(.{ .red = 0, .green = 255, .blue = 0 });
    const sample: Command = .{ .sample = .{
        .texture = texture,
        .destination = .{ .physical = .{ .x = 0, .y = 0, .width = extent.width, .height = extent.height } },
    } };
    try list.drawPhysical(sample);
    try std.testing.expectError(error.PresentationUnavailable, list.submit());
    try std.testing.expectError(error.BackendUnavailable, list.preserve());
    try std.testing.expectError(error.StaleExport, list.submitExport(small, null));
    try std.testing.expectError(error.FrameActive, owner.destroyExport(small, null));
    const write = try list.submitExport(id, null);
    try std.testing.expectError(error.StaleFrame, list.clear(clear));
    try std.testing.expectError(error.ExportCompletionRequired, owner.publishExport(write));
    try std.testing.expectError(error.GpuBusy, owner.beginList());
    var stale = write;
    stale.serial += 1;
    try std.testing.expectError(error.StaleExport, owner.pollExport(stale));
    const acquire = try owner.exportCompletion(write);
    defer if (acquire >= 0) {
        // zig-audit: acknowledge discard
        // reason: The fixture never publishes the owned completion descriptor.
        _ = linux.close(acquire);
    };
    try owner.publishExport(write);
    try std.testing.expect(try owner.releaseReady(.{ .write = write, .fd = -1 }));
    try std.testing.expectError(error.StaleExport, owner.releaseReady(.{ .write = stale, .fd = -1 }));
    try std.testing.expectError(error.DescriptorFailure, owner.releaseReady(.{ .write = write, .fd = memory.fd }));
    if (!try owner.pollExport(write)) try owner.finishExport(write);
    try std.testing.expect(try owner.pollExport(write));
    try std.testing.expectEqualDeep(target, owner.currentTarget());
    var bytes: [64 * 48 * 4]u8 = undefined;
    const actual = try render.Target.init(&bytes, .{
        .width_px = 64,
        .height_px = 48,
        .stride_bytes = 64 * 4,
        .max_bytes = bytes.len,
    });
    try owner.readback(actual);
    for (0..64 * 48) |i| try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0 }, bytes[i * 4 ..][0..4]);
    // A normal composite draw after the export exercises restoration of
    // the shared input attachment, not a different descriptor owner.
    try owner.draw(clear, &.{sample});
    try owner.readback(actual);
    for (0..64 * 48) |i| try std.testing.expectEqualSlices(u8, &.{ 127, 0, 128, 0 }, bytes[i * 4 ..][0..4]);
    const next = try owner.beginExportList(id);
    try next.clear(clear);
    try std.testing.expectError(error.ExportReleaseRequired, next.submitExport(id, null));
    try std.testing.expectError(error.StaleExport, next.submitExport(id, .{ .write = stale, .fd = -1 }));
    try std.testing.expectError(error.DescriptorFailure, next.submitExport(id, .{ .write = write, .fd = memory.fd }));
    // No external reader was given this image. The fixture can attest
    // that the consumer is finished; -1 is the defined completed sentinel.
    const reused = try next.submitExport(id, .{ .write = write, .fd = -1 });
    try std.testing.expectError(error.StaleExport, owner.pollExport(write));
    try owner.cancelExport(reused);
    try std.testing.expectError(error.StaleExport, owner.releaseReady(.{ .write = reused, .fd = -1 }));
    try owner.destroyExport(id, null);
    const small_list = try owner.beginExportList(small);
    try small_list.clear(clear);
    try small_list.drawPhysical(sample);
    const small_write = try small_list.submitExport(small, null);
    try owner.cancelExport(small_write);
    try owner.destroyExport(small, null);
    try std.testing.expectError(error.StaleExport, owner.beginExportList(small));
    try std.testing.expectEqualDeep(target, owner.currentTarget());
    try std.testing.expectEqualDeep(extent, owner.targetExtent());
}

test "raster export pressure preserves sibling writes and returns released capacity" {
    if (comptime !dmabuf_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    try proveExportPressure(false);
}

test "compute export pressure preserves sibling writes and returns released capacity" {
    if (comptime !compute_enabled or !dmabuf_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    try proveExportPressure(true);
}

fn proveExportPressure(compute: bool) !void {
    const size: render.Extent = .{ .width = 64, .height = 48 };
    var admission = try directExportProofAdmission(size, false);
    admission.config.max_images = 3;
    var options: Options = .{
        .extent = size,
        .compute_tiles = compute,
        .composite = true,
        .max_commands = 4,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .mapping_coordinates = 128,
        .max_allocation_bytes = 16 * 1024 * 1024,
        .dmabuf = admission.config,
    };
    // Measure device alignment and modifier costs. Leave one free slot
    // so the third allocation must hit the byte limit, not ExportLimit.
    const modifier = measured: {
        const probe = try Offscreen.init(std.testing.allocator, options);
        defer probe.deinit() catch |err| std.debug.panic("pressure probe retirement: {t}", .{err});
        var choices: [256]u64 = undefined;
        const supported = try probe.renderExportModifiers(.xrgb8888, size, &choices);
        if (supported.len == 0) return error.SkipZigTest;
        const image = try probe.createRenderExport(size, supported[0]);
        const usage = probe.info();
        options.max_allocation_bytes = usage.image_bytes + usage.transfer_bytes + 2 * usage.export_bytes;
        try probe.destroyExport(image, null);
        break :measured supported[0];
    };
    const owner = try Offscreen.init(std.testing.allocator, options);
    defer owner.deinit() catch |err| std.debug.panic("pressure proof retirement: {t}", .{err});
    const initial = owner.info();
    const first = try owner.createRenderExport(size, modifier);
    const sibling = try owner.createRenderExport(size, modifier);
    const frame = try owner.beginExportList(first);
    try frame.clear(.{ .red = 0, .green = 0, .blue = 255 });
    const write = try frame.submitExport(first, null);
    const fd = try owner.exportCompletion(write);
    defer if (fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: The fixture owns the completion descriptor.
        _ = std.os.linux.close(fd);
    };
    try owner.publishExport(write);
    try owner.finishExport(write);
    const full = owner.info();
    try std.testing.expectError(error.MemoryBudget, owner.createRenderExport(size, modifier));
    try std.testing.expectEqual(full, owner.info());
    try std.testing.expectError(error.ExportReleaseRequired, owner.destroyExport(first, null));

    const next = try owner.beginExportList(sibling);
    try next.clear(.{ .red = 255, .green = 0, .blue = 0 });
    try owner.cancelExport(try next.submitExport(sibling, null));
    // No external reader was given the first image.
    try owner.destroyExport(first, .{ .write = write, .fd = -1 });
    const replacement = try owner.createRenderExport(size, modifier);
    try std.testing.expectError(error.StaleExport, owner.destroyExport(first, null));
    try std.testing.expectEqual(full, owner.info());
    try owner.destroyExport(sibling, null);
    try owner.destroyExport(replacement, null);
    try std.testing.expectEqual(initial, owner.info());
}

test "fresh writable external destination retains one backing and exact release authority" {
    if (comptime !dmabuf_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    const linux = std.os.linux;
    const size: render.Extent = .{ .width = 64, .height = 48 };
    var admission = try directExportProofAdmission(size, true);
    admission.config.max_images = 2;
    admission.config.max_imports = 1;
    const options: Options = .{
        .extent = size,
        .max_allocation_bytes = 16 * 1024 * 1024,
        .max_commands = 4,
        .max_textures = 1,
        .max_texture_bytes = 64 * 48 * 4,
        .composite = true,
        .mapping_coordinates = 128,
        .dmabuf = admission.config,
    };
    const allocator = try Offscreen.init(std.testing.allocator, options);
    defer allocator.deinit() catch |err| std.debug.panic("allocation proof retirement: {t}", .{err});
    const owner = try Offscreen.init(std.testing.allocator, options);
    defer owner.deinit() catch |err| std.debug.panic("destination proof retirement: {t}", .{err});
    if (!try owner.supportsRenderImport(size, admission.modifier)) return error.SkipZigTest;
    // Fresh, never submitted allocation from an independent owner.
    const original = try allocator.createRenderExport(size, admission.modifier);
    defer allocator.destroyExport(original, null) catch |err| std.debug.panic("backing proof retirement: {t}", .{err});
    const memory = try allocator.exportMemory(original);
    // zig-audit: acknowledge discard
    // reason: Close consumes the caller-owned backing descriptor.
    defer _ = linux.close(memory.fd);
    const destination: DmaBufDestination = .{
        .render_device = (try owner.dmabufDevice()).render,
        .extent = size,
        .modifier = admission.modifier,
        .stride = memory.info.stride,
        .offset = memory.info.offset,
        .memory_fd = memory.fd,
    };
    var invalid = destination;
    invalid.render_device ^= 1;
    try std.testing.expectError(error.WrongOwner, owner.importRenderExport(invalid));
    invalid = destination;
    invalid.stride = 1;
    try std.testing.expectError(error.InvalidStride, owner.importRenderExport(invalid));
    invalid = destination;
    invalid.memory_fd = -1;
    try std.testing.expectError(error.DescriptorFailure, owner.importRenderExport(invalid));
    try std.testing.expectError(error.AliasedStorage, allocator.importRenderExport(destination));
    const id = try owner.importRenderExport(destination);
    try std.testing.expectError(error.AliasedStorage, owner.importRenderExport(destination));
    try std.testing.expectEqual(memory.info.fd_bytes, owner.info().export_bytes);
    const duplicate = try owner.exportMemory(id);
    // zig-audit: acknowledge discard
    // reason: Close consumes the exact owner-issued duplicate.
    defer _ = linux.close(duplicate.fd);
    try std.testing.expectEqualDeep(try render.dmabuf.storageIdentity(memory.fd), try render.dmabuf.storageIdentity(duplicate.fd));
    try std.testing.expectEqual(memory.info.stride, duplicate.info.stride);
    try std.testing.expectEqual(memory.info.offset, duplicate.info.offset);
    const reader = try Offscreen.init(std.testing.allocator, options);
    defer reader.deinit() catch |err| std.debug.panic("reader proof retirement: {t}", .{err});
    // One byte less than the exact transient allocation budget must
    // refuse before touching the backing or any retained resource.
    var tight_options = options;
    const initial = reader.info();
    tight_options.max_allocation_bytes = initial.image_bytes + initial.transfer_bytes + memory.info.fd_bytes - 1;
    const tight = try Offscreen.init(std.testing.allocator, tight_options);
    defer tight.deinit() catch |err| std.debug.panic("tight proof retirement: {t}", .{err});
    const tight_before = tight.info();
    const layout: DmaBufLayout = .{ .format = .xrgb8888, .render_device = destination.render_device, .extent = size, .modifier = destination.modifier, .stride = destination.stride, .offset = destination.offset, .memory_fd = duplicate.fd };
    try std.testing.expectError(error.MemoryBudget, tight.validateImport(layout));
    try std.testing.expectEqualDeep(tight_before, tight.info());
    var previous: ?ExportRelease = null;
    var pixels: [64 * 48 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{ .width_px = size.width, .height_px = size.height, .stride_bytes = size.width * 4, .max_bytes = pixels.len });
    for ([_]render.Rgb{ .{ .red = 23, .green = 75, .blue = 147 }, .{ .red = 194, .green = 80, .blue = 23 } }) |color| {
        const list = try owner.beginExportList(id);
        try list.clear(color);
        if (previous != null) try std.testing.expectError(error.ExportReleaseRequired, list.submitExport(id, null));
        const write = try list.submitExport(id, previous);
        const acquire = try owner.exportCompletion(write);
        defer if (acquire >= 0) {
            // zig-audit: acknowledge discard
            // reason: Exact completion descriptor is borrowed by the reader.
            _ = linux.close(acquire);
        };
        try owner.finishExport(write);
        try owner.publishExport(write);
        try waitSyncFileForTest(acquire);
        try std.testing.expectError(error.ExportReleaseRequired, owner.destroyExport(id, null));
        const source: DmaBufSource = .{ .format = .xrgb8888, .render_device = destination.render_device, .extent = size, .modifier = destination.modifier, .stride = destination.stride, .offset = destination.offset, .memory_fd = duplicate.fd, .acquire_fd = acquire };
        try std.testing.expectError(error.AliasedStorage, owner.importDmaBuf(source));
        const texture = try reader.importDmaBuf(source);
        // max_imports is exactly one, now fully committed. Allocation
        // validation only needs real transient memory, not a second grant.
        try reader.validateImport(source.layout());
        try std.testing.expectEqual(@as(u32, 1), reader.info().import_count);
        try reader.submitDraw(color, &.{.{ .sample = .{ .texture = texture, .destination = .{ .physical = .{ .x = 0, .y = 0, .width = size.width, .height = size.height } } } }});
        try reader.wait();
        try reader.readback(target);
        for (0..size.width * size.height) |i| try std.testing.expectEqualSlices(u8, &.{ color.blue, color.green, color.red, 0 }, pixels[i * 4 ..][0..4]);
        try reader.releaseImportedTexture(texture);
        if (previous) |stale| try std.testing.expectError(error.StaleExport, owner.releaseReady(stale));
        previous = .{ .write = write, .fd = -1 };
    }
    try owner.destroyExport(id, previous);
    try std.testing.expectEqual(@as(u64, 0), owner.info().export_bytes);
    try std.testing.expectEqualDeep(try render.dmabuf.storageIdentity(memory.fd), try render.dmabuf.storageIdentity(duplicate.fd));
}

test "foreign raster grant retains original backing until exact read retirement" {
    if (comptime !dmabuf_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    try proveForeignGrant(false);
}

test "direct compute export shares exact XRGB pixels across release and reuse" {
    if (comptime !compute_enabled or !dmabuf_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    try proveForeignGrant(true);
}

fn proveForeignGrant(compute: bool) !void {
    const linux = std.os.linux;
    const extent: render.Extent = .{ .width = 64, .height = 48 };
    const admission = try directExportProofAdmission(extent, true);
    const internal_extent: render.Extent = .{ .width = 17, .height = 13 };
    const producer = try Offscreen.init(std.testing.allocator, .{
        .extent = internal_extent,
        .compute_tiles = compute,
        .reserve_tile_extent = if (compute) extent else null,
        .reserve_transfer_bytes = 16,
        .max_allocation_bytes = 16 * 1024 * 1024,
        .max_commands = 4,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .composite = true,
        .rounded_geometry = true,
        .group_extent = if (compute) null else .{ .width = 24, .height = 18 },
        .mapping_coordinates = 128,
        .dmabuf = admission.config,
    });
    defer producer.deinit() catch |err| std.debug.panic("source proof retirement: {t}", .{err});
    var config = admission.config;
    config.max_imports = 2;
    const consumer = try Offscreen.init(std.testing.allocator, .{
        .extent = extent,
        .max_allocation_bytes = 16 * 1024 * 1024,
        .max_commands = 4,
        .max_textures = 2,
        .max_texture_bytes = 64 * 48 * 4,
        .composite = true,
        .group_extent = .{ .width = 16, .height = 16 },
        .mapping_coordinates = 128,
        .dmabuf = config,
    });
    defer consumer.deinit() catch |err| std.debug.panic("reader proof retirement: {t}", .{err});
    if (producer.state().group_image) |group| {
        try std.testing.expectEqual(producer.state().target().image.bytes + group.bytes, producer.info().image_bytes);
        std.debug.print("raster groups: producer atlas 24x18 actual={d} bytes; reader atlas 16x16 actual={d} bytes\n", .{ group.bytes, consumer.state().group_image.?.bytes });
    }
    var choices: [256]u64 = undefined;
    const chosen = for (try producer.renderExportModifiers(.xrgb8888, extent, &choices)) |candidate| {
        if (try consumer.supportsImport(.xrgb8888, extent, candidate)) break candidate;
    } else return error.SkipZigTest;
    try std.testing.expect(try producer.supportsRenderExport(extent, chosen));
    if (compute) {
        try std.testing.expectError(error.CommandBudget, producer.createRenderExport(.{ .width = 4096, .height = 4096 }, chosen));
        try std.testing.expectError(error.FormatUnavailable, producer.createRenderExportFormat(extent, chosen, .argb8888_premultiplied));
    }
    const id = try producer.createRenderExport(extent, chosen);
    const entry = try producer.state().lookupExport(id);
    try std.testing.expect(entry.copy_command == null);
    try std.testing.expect((entry.framebuffer == null) == compute);
    try std.testing.expectError(error.PresentationUnavailable, producer.queueExport(id, null));
    const memory = try producer.exportMemory(id);
    // zig-audit: acknowledge discard
    // reason: Close consumes the owned descriptor even on error.
    defer _ = linux.close(memory.fd);
    const duplicate = try producer.exportMemory(id);
    // zig-audit: acknowledge discard
    // reason: Close consumes the owned descriptor even on error.
    defer _ = linux.close(duplicate.fd);
    try std.testing.expectEqualDeep(try render.dmabuf.storageIdentity(memory.fd), try render.dmabuf.storageIdentity(duplicate.fd));
    // Enumeration is a capability, not a claim that every backing
    // is valid. It shares exact capability queries and cannot truncate
    // silently when the caller's bounded storage is too small.
    var modifiers: [256]u64 = undefined;
    const supported = try consumer.importModifiers(.xrgb8888, extent, &modifiers);
    try std.testing.expect(std.mem.indexOfScalar(u64, supported, chosen) != null);
    for (supported, 0..) |modifier, i| {
        try std.testing.expect(try consumer.supportsImport(.xrgb8888, extent, modifier));
        try std.testing.expect(std.mem.indexOfScalar(u64, supported[0..i], modifier) == null);
    }
    var insufficient: [256]u64 = @splat(0x123456789abcdef);
    try std.testing.expectError(error.ModifierCapacity, consumer.importModifiers(.xrgb8888, extent, insufficient[0 .. supported.len - 1]));
    for (insufficient) |untouched| try std.testing.expectEqual(@as(u64, 0x123456789abcdef), untouched);
    const layout: DmaBufLayout = .{
        .format = .xrgb8888,
        .render_device = (try producer.dmabufDevice()).render,
        .extent = extent,
        .modifier = chosen,
        .stride = memory.info.stride,
        .offset = memory.info.offset,
        .memory_fd = duplicate.fd,
    };
    // A fresh, never submitted allocation carries no producer fence.
    // Validating it cannot invent an immutable texture occurrence.
    try consumer.validateImport(layout);
    try std.testing.expectEqual(@as(u32, 0), consumer.info().texture_count);
    try std.testing.expectEqual(@as(u32, 0), consumer.info().import_count);
    try std.testing.expectEqual(@as(u64, 0), consumer.info().import_bytes);
    var invalid_layout = layout;
    invalid_layout.render_device ^= 1;
    try std.testing.expectError(error.WrongOwner, consumer.validateImport(invalid_layout));
    invalid_layout = layout;
    invalid_layout.stride = 1;
    try std.testing.expectError(error.InvalidStride, consumer.validateImport(invalid_layout));
    invalid_layout = layout;
    invalid_layout.offset = @intCast(memory.info.fd_bytes);
    try std.testing.expectError(error.InvalidStorage, consumer.validateImport(invalid_layout));
    invalid_layout = layout;
    invalid_layout.memory_fd = -1;
    try std.testing.expectError(error.DescriptorFailure, consumer.validateImport(invalid_layout));
    invalid_layout = layout;
    invalid_layout.modifier = 0x00ff_ffff_ffff_ffff;
    try std.testing.expectError(error.FormatUnavailable, consumer.validateImport(invalid_layout));
    try std.testing.expectEqualDeep(try render.dmabuf.storageIdentity(memory.fd), try render.dmabuf.storageIdentity(duplicate.fd));
    const fringe_texture = try producer.allocateTexture(.{ .width = 1, .height = 1 }, .rgba8);
    defer producer.destroyTexture(fringe_texture) catch |err|
        std.debug.panic("fringe retirement: {t}", .{err});
    try producer.updateTexture(fringe_texture, .{ .x = 0, .y = 0 }, try render.PixelView.init(
        &.{ 7, 181, 93, 128 },
        .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 4, .max_bytes = 4, .format = .rgba8 },
    ));
    const initial_capacity = producer.state().transfer.capacity;
    try std.testing.expectEqual(@as(u64, 16), initial_capacity);
    const list = try producer.beginExportList(id);
    const red: render.Rgb = .{ .red = 231, .green = 17, .blue = 5 };
    try list.clear(red);
    // Growth and rebinding must preserve the export's own input attachment.
    const fringe: render.Rect = .{ .x = 40, .y = 30, .width = 24, .height = 18 };
    try list.sample(
        fringe_texture,
        try render.Geometry.root(extent, null),
        .{ .destination = render.FractionalRect.fromRect(fringe), .filter = .nearest },
        .{ .red = 255, .green = 255, .blue = 255 },
        false,
    );
    const write = try list.submitExport(id, null);
    try std.testing.expect(producer.state().transfer.capacity > initial_capacity);
    const acquire = try producer.exportCompletion(write);
    defer if (acquire >= 0) {
        // zig-audit: acknowledge discard
        // reason: Import borrows rather than consumes this descriptor.
        _ = linux.close(acquire);
    };
    try producer.publishExport(write);
    try producer.finishExport(write);
    try waitSyncFileForTest(acquire);
    var binding: DmaBufBinding = .{};
    const source: DmaBufSource = .{
        .binding = &binding,
        .format = .xrgb8888,
        .render_device = (try producer.dmabufDevice()).render,
        .extent = extent,
        .modifier = chosen,
        .stride = memory.info.stride,
        .offset = memory.info.offset,
        .memory_fd = memory.fd,
        .acquire_fd = acquire,
    };
    const texture = try consumer.importDmaBuf(source);
    try std.testing.expectError(error.ImportBusy, binding.deinit());
    const original = (try consumer.state().resources.lookup(texture)).image.handle;
    var alias = source;
    alias.memory_fd = duplicate.fd;
    try std.testing.expectError(error.AliasedStorage, consumer.importDmaBuf(alias));
    try std.testing.expectError(error.ImportBusy, consumer.deinit());
    try std.testing.expectError(error.InvalidStorage, consumer.destroyTexture(texture));
    try std.testing.expectEqual(@as(u32, 1), consumer.info().import_count);
    try std.testing.expectEqual(memory.info.fd_bytes, consumer.info().import_bytes);
    const sample: Command = .{ .sample = .{
        .texture = texture,
        .destination = .{ .physical = .{ .x = 0, .y = 0, .width = extent.width, .height = extent.height } },
    } };
    const abandoned = try consumer.beginList();
    try abandoned.clear(red);
    try abandoned.drawPhysical(sample);
    // A layout probe neither consumes recorded draws nor steals a
    // grant. This is also an exact alias of the existing imported image.
    try consumer.validateImport(layout);
    try std.testing.expectEqual(original, (try consumer.state().resources.lookup(texture)).image.handle);
    try std.testing.expectEqual(@as(u32, 1), consumer.info().import_count);
    try std.testing.expectError(error.FrameActive, consumer.releaseImportedTexture(texture));
    try abandoned.abort();
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    var pixels: [64 * 48 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{
        .width_px = extent.width,
        .height_px = extent.height,
        .stride_bytes = extent.width * 4,
        .max_bytes = pixels.len,
    });
    // The second draw uses the same immutable grant, not a second
    // consumption of its binary acquire semaphore.
    for (0..2) |_| {
        try consumer.submitDraw(black, &.{ sample, sample });
        try consumer.validateImport(layout);
        try std.testing.expectEqual(@as(u32, 1), consumer.info().import_count);
        try std.testing.expectEqual(memory.info.fd_bytes, consumer.info().import_bytes);
        try std.testing.expectError(error.GpuBusy, consumer.releaseImportedTexture(texture));
        try consumer.wait();
        try consumer.readback(target);
        for (0..64 * 48) |i| {
            const expected: []const u8 = if (i % 64 >= 40 and i / 64 >= 30)
                &.{ 49, 99, 119, 0 }
            else
                &.{ 5, 17, 231, 0 };
            try std.testing.expectEqualSlices(u8, expected, pixels[i * 4 ..][0..4]);
        }
    }
    try std.testing.expectEqualDeep(try render.dmabuf.storageIdentity(memory.fd), try render.dmabuf.storageIdentity(duplicate.fd));
    try consumer.releaseImportedTexture(texture);
    try std.testing.expectError(error.StaleTexture, consumer.textureInfo(texture));
    try std.testing.expectEqual(@as(u32, 0), consumer.info().texture_count);
    try std.testing.expectEqual(@as(u32, 0), consumer.info().import_count);
    try std.testing.expectEqual(memory.info.fd_bytes, consumer.info().idle_import_bytes);
    try std.testing.expectEqual(original, binding.idle.?.handle);
    var invalid = alias;
    invalid.acquire_fd = -2;
    try std.testing.expectError(error.DescriptorFailure, consumer.importDmaBuf(invalid));
    invalid = alias;
    invalid.format = .argb8888_premultiplied;
    try std.testing.expectError(error.InvalidStorage, consumer.importDmaBuf(invalid));
    try std.testing.expectEqual(original, binding.idle.?.handle);

    // A new producer write changes every pixel. The binding survives,
    // but the former texture and binary acquire must never be reused.
    const next = try producer.beginExportList(id);
    const green: render.Rgb = .{ .red = 23, .green = 149, .blue = 79 };
    try next.clear(green);
    const curve: render.Sample = .{
        .destination = render.FractionalRect.fromRect(fringe),
        .filter = .linear,
        .opacity = 173,
        .rounded_clip = .{ .bounds = .{ .x = 38, .y = 28, .width = 26, .height = 20 }, .radius = 8 },
    };
    if (compute) {
        try next.sample(fringe_texture, try render.Geometry.root(extent, null), curve, .{ .red = 255, .green = 255, .blue = 255 }, false);
    } else {
        try next.drawRoundedGroup(fringe, curve.rounded_clip.?, &.{
            .{ .fill = .{ .rect = fringe, .color = green } },
            .{ .sample = .{ .texture = fringe_texture, .destination = .{ .physical_fractional = .{ .x = 39.75, .y = 29.75, .width = 24.5, .height = 18.5 } }, .filter = .linear, .opacity = 173 } },
        });
    }
    try std.testing.expectError(error.ExportReleaseRequired, next.submitExport(id, null));
    const reused = try next.submitExport(id, .{ .write = write, .fd = -1 });
    const second = try producer.exportCompletion(reused);
    defer if (second >= 0) {
        // zig-audit: acknowledge discard
        // reason: The caller owns the new producer sync-file.
        _ = linux.close(second);
    };
    try producer.publishExport(reused);
    try producer.finishExport(reused);
    try waitSyncFileForTest(second);
    alias.acquire_fd = second;
    const fresh = try consumer.importDmaBuf(alias);
    try std.testing.expectEqual(original, (try consumer.state().resources.lookup(fresh)).image.handle);
    try std.testing.expectEqual(@as(u64, 0), consumer.info().idle_import_bytes);
    try std.testing.expectError(error.StaleTexture, consumer.releaseImportedTexture(texture));
    var expected: [pixels.len]u8 = undefined;
    const reference = try render.Target.init(&expected, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = expected.len });
    try reference.clear(green);
    const fringe_view = try render.PixelView.init(&.{ 7, 181, 93, 128 }, .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 4, .max_bytes = 4, .format = .rgba8 });
    const reference_canvas = try render.Canvas.root(reference);
    if (compute) {
        try reference_canvas.drawImage(fringe_view, curve);
    } else {
        var blended_bytes: [4]u8 = undefined;
        const blended = try render.Target.init(&blended_bytes, .{ .width_px = 1, .height_px = 1, .stride_bytes = 4, .max_bytes = 4 });
        try blended.clear(green);
        try (try render.Canvas.root(blended)).drawImage(fringe_view, .{ .destination = .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .filter = .linear, .opacity = 173 });
        const view = try render.PixelView.init(&blended_bytes, .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 4, .max_bytes = 4, .format = .xrgb8888 });
        var clipped = curve;
        clipped.opacity = 255;
        try reference_canvas.drawImage(view, clipped);
    }
    var fresh_sample = sample;
    fresh_sample.sample.texture = fresh;
    const imported_clip: render.RoundedClip = .{ .bounds = extent.bounds(), .radius = 9 };
    const group_region: render.Rect = .{ .x = 0, .y = 0, .width = 12, .height = 12 };
    const grouped = try consumer.beginList();
    try grouped.clear(red);
    try grouped.drawRoundedGroup(group_region, imported_clip, &.{ fresh_sample, fresh_sample });
    try grouped.submit();
    try std.testing.expectError(error.GpuBusy, consumer.releaseImportedTexture(fresh));
    try consumer.wait();
    try consumer.readback(target);
    const imported_view = try render.PixelView.init(&expected, .{ .extent = extent, .stride_bytes = extent.width * 4, .max_bytes = expected.len, .format = .xrgb8888 });
    var clipped_pixels: [pixels.len]u8 = undefined;
    const clipped_target = try render.Target.init(&clipped_pixels, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = clipped_pixels.len });
    try clipped_target.clear(red);
    try (try (try render.Canvas.root(clipped_target)).child(group_region)).drawImage(imported_view, .{ .destination = render.FractionalRect.fromRect(extent.bounds()), .filter = .nearest, .rounded_clip = imported_clip });
    try std.testing.expectEqualSlices(u8, &clipped_pixels, &pixels);
    try consumer.draw(red, &.{fresh_sample});
    try consumer.readback(target);
    try std.testing.expectEqualSlices(u8, &expected, &pixels);

    // Raster sampling of a foreign backing shares the same physical clip.
    fresh_sample.sample.rounded_clip = imported_clip;
    try consumer.draw(red, &.{fresh_sample});
    try consumer.readback(target);
    try clipped_target.clear(red);
    try (try render.Canvas.root(clipped_target)).drawImage(imported_view, .{ .destination = render.FractionalRect.fromRect(extent.bounds()), .filter = .nearest, .rounded_clip = imported_clip });
    try std.testing.expectEqualSlices(u8, &clipped_pixels, &pixels);
    try consumer.releaseImportedTexture(fresh);
    try std.testing.expectEqual(@as(u32, 1), consumer.info().idle_import_count);
    // An owned allocation can reclaim idle residency without a client release.
    const owned = try consumer.allocateTexture(extent, .xrgb8888);
    try std.testing.expectEqual(@as(u64, 0), consumer.info().idle_import_bytes);
    try std.testing.expect(binding.owner == null);
    try binding.deinit();
    try consumer.destroyTexture(owned);

    // Another wrapper for this allocation can replace an idle binding.
    // It cannot inherit a prior interpretation of the same bytes.
    const last = try consumer.importDmaBuf(alias);
    try consumer.releaseImportedTexture(last);
    try std.testing.expectEqual(@as(u32, 1), consumer.info().idle_import_count);
    // Exported XRGB storage has ignored alpha bytes set to zero. This
    // deliberately malformed ARGB declaration exercises deterministic
    // clamp/zero coverage, never treats XRGB's ignored X as opaque alpha.
    var transparent = alias;
    transparent.binding = null;
    transparent.format = .argb8888_premultiplied;
    const alpha = try consumer.importDmaBuf(transparent);
    try std.testing.expect(binding.owner == null);
    try std.testing.expectEqual(@as(u32, 0), consumer.info().idle_import_count);
    try std.testing.expectEqualDeep(TextureFormat{ .dmabuf = .argb8888_premultiplied }, (try consumer.textureInfo(alpha)).format);
    var alpha_sample = sample;
    alpha_sample.sample.texture = alpha;
    try consumer.draw(red, &.{alpha_sample});
    try consumer.readback(target);
    for (0..64 * 48) |i| try std.testing.expectEqualSlices(u8, &.{ 5, 17, 231, 0 }, pixels[i * 4 ..][0..4]);
    try consumer.releaseImportedTexture(alpha);
    try std.testing.expectEqual(@as(u32, 0), consumer.info().import_count);
    try std.testing.expectEqual(@as(u64, 0), consumer.info().import_bytes);
    try std.testing.expectError(error.StaleTexture, consumer.releaseImportedTexture(texture));
    try std.testing.expectEqual(@as(u32, 0), consumer.info().idle_import_count);
    const transfer_growth = proveIdleTransferGrowth(alias, config);
    const final = try producer.beginExportList(id);
    try final.clear(black);
    try std.testing.expectError(error.StaleExport, final.submitExport(id, .{ .write = write, .fd = -1 }));
    const cancelled = try final.submitExport(id, .{ .write = reused, .fd = -1 });
    try producer.cancelExport(cancelled);
    try producer.destroyExport(id, null);
    try std.testing.expectEqualDeep(internal_extent, producer.targetExtent());
    try transfer_growth;
}

fn proveIdleTransferGrowth(source: DmaBufSource, config: DmaBufOptions) !void {
    const allocator = std.testing.allocator;
    const extent: render.Extent = .{ .width = 256, .height = 256 };
    var options: Options = .{
        .extent = extent,
        .max_allocation_bytes = 16 * 1024 * 1024,
        .max_commands = 4,
        .max_textures = 2,
        .max_texture_bytes = @as(usize, source.extent.width) * source.extent.height * 4,
        .reserve_transfer_bytes = 1024,
        .dmabuf = config,
    };
    const pixels = try allocator.alloc(u8, @as(usize, extent.width) * extent.height * 4);
    defer allocator.free(pixels);
    const target = try render.Target.init(pixels, .{
        .width_px = extent.width,
        .height_px = extent.height,
        .stride_bytes = extent.width * 4,
        .max_bytes = pixels.len,
    });
    const ink: render.Rgb = .{ .red = 19, .green = 47, .blue = 93 };
    // Obtain exact allocation requirements from the real driver rather
    // than assuming its buffer or image alignment.
    const grown = blk: {
        const probe = try Offscreen.init(allocator, options);
        defer probe.deinit() catch |err| std.debug.panic("transfer probe retirement: {t}", .{err});
        const initial = probe.info();
        try probe.draw(ink, &.{});
        try probe.readback(target);
        const bytes = probe.info().transfer_bytes;
        try std.testing.expect(bytes > initial.transfer_bytes);
        options.max_allocation_bytes = initial.image_bytes + initial.transfer_bytes + bytes;
        break :blk bytes;
    };

    const owner = try Offscreen.init(allocator, options);
    defer owner.deinit() catch |err| std.debug.panic("tight transfer retirement: {t}", .{err});
    var binding: DmaBufBinding = .{};
    defer binding.deinit() catch |err| std.debug.panic("binding retirement: {t}", .{err});
    var bound = source;
    bound.binding = &binding;
    const texture = try owner.importDmaBuf(bound);
    var active = true;
    defer if (active) owner.releaseImportedTexture(texture) catch |err| std.debug.panic("grant retirement: {t}", .{err});
    try owner.draw(ink, &.{});
    const admitted = owner.info();
    try std.testing.expect(admitted.import_bytes > 0);
    try std.testing.expect(admitted.import_bytes <= grown);
    @memset(pixels, 0x5a);
    // Active grants are never evictable. The replacement must fit
    // alongside the old transfer and every live allocation.
    try std.testing.expectError(error.MemoryBudget, owner.readback(target));
    try std.testing.expectEqual(admitted, owner.info());
    for (pixels) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
    try std.testing.expectError(error.ImportBusy, binding.deinit());

    try owner.releaseImportedTexture(texture);
    active = false;
    const cached = owner.info();
    try std.testing.expectEqual(@as(u32, 1), cached.idle_import_count);
    try std.testing.expectEqual(admitted.import_bytes, cached.idle_import_bytes);
    // The same bounded request now fits by retiring the optional image
    // binding, without reallocating or mutating the external backing.
    try owner.readback(target);
    const retired = owner.info();
    try std.testing.expectEqual(grown, retired.transfer_bytes);
    try std.testing.expectEqual(@as(u32, 0), retired.idle_import_count);
    try std.testing.expectEqual(@as(u64, 0), retired.idle_import_bytes);
    try std.testing.expect(binding.owner == null);
    std.debug.print("idle import transfer growth: reclaimed={d} old_transfer={d} new_transfer={d} budget={d}\n", .{
        cached.idle_import_bytes, cached.transfer_bytes, retired.transfer_bytes, options.max_allocation_bytes,
    });
    for (0..@as(usize, extent.width) * extent.height) |index| {
        try std.testing.expectEqualSlices(u8, &.{ ink.blue, ink.green, ink.red, 0 }, pixels[index * 4 ..][0..4]);
    }
}

// Test consumers must observe the actual external receipt, independently
// of the producer's local Vulkan fence.
fn waitSyncFileForTest(fd: i32) Error!void {
    if (try render.dmabuf.syncFileReady(fd)) return;
    const linux = std.os.linux;
    var polls = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&polls, polls.len, 5000);
    if (linux.errno(rc) != .SUCCESS) return error.DescriptorFailure;
    if (rc == 0 or !try render.dmabuf.syncFileReady(fd)) return error.GpuTimeout;
}

// An independent device waits on a host-signalled timeline point. Some
// drivers defer sync-file export until that point becomes available; the
// worker lets the test release the gate and explicitly skip that witness.
// No GPU work or host scheduling interval can accidentally signal the gate.
const GatedCaptureFence = struct {
    device: vk.VkDevice = null,
    queue: vk.VkQueue = null,
    gate: vk.VkSemaphore = null,
    fence: vk.VkFence = null,
    fd: i32 = -1,
    result: vk.VkResult = vk.VK_SUCCESS,
    exported: std.atomic.Value(bool) = .init(false),
    submitted: bool = false,
    released: bool = false,

    fn open(self: *GatedCaptureFence, device: *const Device) !void {
        const fence_query: vk.VkPhysicalDeviceExternalFenceInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_FENCE_INFO, .handleType = vk.VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT };
        var fence_properties: vk.VkExternalFenceProperties = .{ .sType = vk.VK_STRUCTURE_TYPE_EXTERNAL_FENCE_PROPERTIES };
        vk.vkGetPhysicalDeviceExternalFenceProperties(device.physical, &fence_query, &fence_properties);
        if (fence_properties.externalFenceFeatures & vk.VK_EXTERNAL_FENCE_FEATURE_EXPORTABLE_BIT == 0) return error.SkipZigTest;
        var timeline: vk.VkPhysicalDeviceTimelineSemaphoreFeatures = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES };
        var features: vk.VkPhysicalDeviceFeatures2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &timeline };
        vk.vkGetPhysicalDeviceFeatures2(device.physical, &features);
        if (timeline.timelineSemaphore != vk.VK_TRUE) return error.SkipZigTest;
        const priority: f32 = 0;
        const queue_info: vk.VkDeviceQueueCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = device.family, .queueCount = 1, .pQueuePriorities = &priority };
        const extensions = [_][*c]const u8{vk.VK_KHR_EXTERNAL_FENCE_FD_EXTENSION_NAME};
        const device_info: vk.VkDeviceCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            .pNext = &timeline,
            .queueCreateInfoCount = 1,
            .pQueueCreateInfos = &queue_info,
            .enabledExtensionCount = extensions.len,
            .ppEnabledExtensionNames = &extensions,
        };
        try checked(vk.vkCreateDevice(device.physical, &device_info, null, &self.device));
        vk.vkGetDeviceQueue(self.device, device.family, 0, &self.queue);
        const gate_type: vk.VkSemaphoreTypeCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO, .semaphoreType = vk.VK_SEMAPHORE_TYPE_TIMELINE, .initialValue = 0 };
        const gate_info: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &gate_type };
        try checked(vk.vkCreateSemaphore(self.device, &gate_info, null, &self.gate));
        const export_info: vk.VkExportFenceCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_EXPORT_FENCE_CREATE_INFO, .handleTypes = vk.VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT };
        const fence_info: vk.VkFenceCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, .pNext = &export_info };
        try checked(vk.vkCreateFence(self.device, &fence_info, null, &self.fence));
        // zig-audit: acknowledge ptr_cast
        // reason: Resolve only this independent device's actual fence export.
        const export_fd: vk.PFN_vkGetFenceFdKHR = @ptrCast(vk.vkGetDeviceProcAddr(self.device, "vkGetFenceFdKHR"));
        if (export_fd == null) return error.SkipZigTest;
        const worker = try std.Thread.spawn(.{}, submitAndExport, .{ self, export_fd });
        var joined = false;
        defer if (!joined) {
            self.release() catch |err| std.debug.panic("capture gate release: {t}", .{err});
            worker.join();
        };
        for (0..100) |_| {
            if (self.exported.load(.acquire)) break;
            try std.testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        const pending_available = self.exported.load(.acquire);
        if (!pending_available) try self.release();
        worker.join();
        joined = true;
        try checked(self.result);
        if (!pending_available) {
            std.debug.print("pending capture witness unavailable: export did not return before gate release\n", .{});
            return error.SkipZigTest;
        }
        if (self.fd < 0 or try render.dmabuf.syncFileReady(self.fd)) return error.SourceNotReady;
    }

    fn submitAndExport(self: *GatedCaptureFence, export_fd: vk.PFN_vkGetFenceFdKHR) void {
        defer self.exported.store(true, .release);
        const point: u64 = 1;
        const stage: vk.VkPipelineStageFlags = vk.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
        const timeline: vk.VkTimelineSemaphoreSubmitInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO, .waitSemaphoreValueCount = 1, .pWaitSemaphoreValues = &point };
        const submission: vk.VkSubmitInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO, .pNext = &timeline, .waitSemaphoreCount = 1, .pWaitSemaphores = &self.gate, .pWaitDstStageMask = &stage };
        self.result = vk.vkQueueSubmit(self.queue, 1, &submission, self.fence);
        if (self.result != vk.VK_SUCCESS) return;
        self.submitted = true;
        const get: vk.VkFenceGetFdInfoKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_FENCE_GET_FD_INFO_KHR, .fence = self.fence, .handleType = vk.VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT };
        self.result = export_fd.?(self.device, &get, &self.fd);
    }

    fn release(self: *GatedCaptureFence) Error!void {
        if (self.released) return;
        const signal: vk.VkSemaphoreSignalInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_SIGNAL_INFO, .semaphore = self.gate, .value = 1 };
        try checked(vk.vkSignalSemaphore(self.device, &signal));
        self.released = true;
    }

    fn wait(self: *GatedCaptureFence) Error!void {
        try self.release();
        if (self.fd >= 0) {
            try waitSyncFileForTest(self.fd);
        } else if (self.result != vk.VK_SUCCESS) {
            const rc = vk.vkWaitForFences(self.device, 1, &self.fence, vk.VK_TRUE, timeout_ns);
            if (rc == vk.VK_TIMEOUT) return error.GpuTimeout;
            try checked(rc);
        }
        try checked(vk.vkQueueWaitIdle(self.queue));
        self.submitted = false;
    }

    fn deinit(self: *GatedCaptureFence) void {
        const linux = std.os.linux;
        if (self.submitted) self.wait() catch |err| std.debug.panic("gated capture fence retirement: {t}", .{err});
        if (self.fd >= 0) {
            // zig-audit: acknowledge discard
            // reason: Close the test's actual producer sync-file descriptor.
            _ = linux.close(self.fd);
        }
        if (self.fence != null) vk.vkDestroyFence(self.device, self.fence, null);
        if (self.gate != null) vk.vkDestroySemaphore(self.device, self.gate, null);
        if (self.device != null) vk.vkDestroyDevice(self.device, null);
        self.* = .{};
    }
};

fn captureReservationForTest(memory_fd: i32, completion: i32) !i32 {
    const linux = std.os.linux;
    const Sync = extern struct { flags: u32, fd: i32 };
    // Attach the actual producer write fence, when it was an owned FD.
    // A Vulkan -1 completion is the driver's already-signaled result.
    if (completion >= 0) {
        var imported: Sync = .{ .flags = 2, .fd = completion };
        const rc = linux.ioctl(memory_fd, linux.IOCTL.IOW('b', 3, Sync), @intFromPtr(&imported));
        if (linux.errno(rc) != .SUCCESS) return error.DescriptorFailure;
    }
    var exported: Sync = .{ .flags = 3, .fd = -1 };
    const rc = linux.ioctl(memory_fd, linux.IOCTL.IOWR('b', 2, Sync), @intFromPtr(&exported));
    if (linux.errno(rc) != .SUCCESS or exported.fd < 0) return error.DescriptorFailure;
    return exported.fd;
}

test "paired capture refuses a pending reservation and retries after its producer completes" {
    if (comptime !dmabuf_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    const linux = std.os.linux;
    const extent: render.Extent = .{ .width = 64, .height = 48 };
    var admission = try directExportProofAdmission(extent, false);
    admission.config.max_images = 2;
    admission.config.max_imports = 1;
    const options: Options = .{
        .extent = extent,
        .max_allocation_bytes = 16 * 1024 * 1024,
        .max_commands = 4,
        .max_textures = 1,
        .max_texture_bytes = 4,
        .composite = true,
        .mapping_coordinates = 128,
        .dmabuf = admission.config,
    };
    const capture = try Offscreen.init(std.testing.allocator, options);
    defer capture.deinit() catch |err| std.debug.panic("capture owner retirement: {t}", .{err});
    const client = try Offscreen.init(std.testing.allocator, options);
    defer client.deinit() catch |err| std.debug.panic("client owner retirement: {t}", .{err});
    const modifier = admission.modifier;
    if (!try capture.supportsCaptureDestination(.xrgb8888, extent, modifier)) return error.SkipZigTest;
    const local = try capture.createLocalCaptureSource(extent, modifier, .xrgb8888);
    defer capture.destroyExport(local, null) catch |err| std.debug.panic("local capture retirement: {t}", .{err});
    const list = try capture.beginExportList(local);
    try list.clear(.{ .red = 149, .green = 73, .blue = 19 });
    const source = try list.submitLocalExport(local);
    defer capture.cancelExport(source) catch |err| std.debug.panic("local occurrence retirement: {t}", .{err});
    try capture.finishExport(source);

    const original = try client.createRenderExport(extent, modifier);
    var release: ?ExportRelease = null;
    defer client.destroyExport(original, release) catch |err| std.debug.panic("client export retirement: {t}", .{err});
    const producer = try client.beginExportList(original);
    try producer.clear(.{ .red = 17, .green = 67, .blue = 137 });
    const previous = try producer.submitExport(original, null);
    defer if (release == null) client.cancelExport(previous) catch |err| std.debug.panic("client write retirement: {t}", .{err});
    const completion = try client.exportCompletion(previous);
    defer if (completion >= 0) {
        // zig-audit: acknowledge discard
        // reason: Retire the client's owned producer completion descriptor.
        _ = linux.close(completion);
    };
    try client.finishExport(previous);
    try client.publishExport(previous);
    release = .{ .write = previous, .fd = -1 };
    const memory = try client.exportMemory(original);
    defer {
        // zig-audit: acknowledge discard
        // reason: Retire the exact caller-owned destination descriptor.
        _ = linux.close(memory.fd);
    }
    const destination = try capture.importCaptureDestination(.{
        .format = .xrgb8888,
        .render_device = (try capture.dmabufDevice()).render,
        .extent = extent,
        .modifier = modifier,
        .stride = memory.info.stride,
        .offset = memory.info.offset,
        .memory_fd = memory.fd,
    });
    defer capture.destroyExport(destination, null) catch |err| std.debug.panic("capture destination retirement: {t}", .{err});

    var work: GatedCaptureFence = .{};
    defer work.deinit();
    try work.open(&capture.state().device);
    const pending = try captureReservationForTest(memory.fd, work.fd);
    defer {
        // zig-audit: acknowledge discard
        // reason: Retire the borrowed reservation after rejection and retry.
        _ = linux.close(pending);
    }
    try std.testing.expect(!try render.dmabuf.syncFileReady(pending));
    const before = capture.info();
    const regions = [_]render.Rect{.{ .x = 11, .y = 7, .width = 23, .height = 13 }};
    try std.testing.expectError(error.ExportBusy, capture.queueCaptureCopy(source, destination, pending, &regions));
    try std.testing.expectEqualDeep(before, capture.info());
    try work.wait();
    try waitSyncFileForTest(pending);
    const write = try capture.queueCaptureCopy(source, destination, pending, &regions);
    defer capture.cancelExport(write) catch |err| std.debug.panic("capture write retirement: {t}", .{err});
    try capture.finishExport(write);
}

test "local paired capture uses exact completed source and preserves destination damage and alpha" {
    if (comptime !dmabuf_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    const linux = std.os.linux;
    const extent: render.Extent = .{ .width = 64, .height = 48 };
    var admission = try directExportProofAdmission(extent, true);
    admission.config.max_images = 4;
    admission.config.max_imports = 1;
    const options: Options = .{
        .extent = extent,
        .max_allocation_bytes = 32 * 1024 * 1024,
        .max_commands = 8,
        .max_textures = 2,
        .max_texture_bytes = 64 * 48 * 4,
        .composite = true,
        .mapping_coordinates = 128,
        .reserve_transfer_bytes = 2048,
        .dmabuf = admission.config,
    };
    const capture = try Offscreen.init(std.testing.allocator, options);
    defer capture.deinit() catch |err| std.debug.panic("capture owner retirement: {t}", .{err});
    const transfer = &capture.state().transfer;
    const device = &capture.state().device;
    var transfer_requirements: vk.VkMemoryRequirements = undefined;
    vk.vkGetBufferMemoryRequirements(device.logical, transfer.buffer, &transfer_requirements);
    const transfer_flags = device.memory.memoryTypes[transfer.memory_type_index].propertyFlags;
    const coherent: vk.VkMemoryPropertyFlags = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    try std.testing.expectEqual(coherent, transfer_flags & coherent);
    try std.testing.expectEqual(try Transfer.selectType(device, transfer_requirements.memoryTypeBits), transfer.memory_type_index);
    try std.testing.expect(transfer_requirements.memoryTypeBits & (@as(u32, 1) << @as(u5, @intCast(transfer.memory_type_index))) != 0);
    const client = try Offscreen.init(std.testing.allocator, options);
    defer client.deinit() catch |err| std.debug.panic("client owner retirement: {t}", .{err});
    const reader = try Offscreen.init(std.testing.allocator, options);
    defer reader.deinit() catch |err| std.debug.panic("capture reader retirement: {t}", .{err});
    var modifiers: [256]u64 = undefined;
    const supported = try capture.renderExportModifiers(.argb8888_premultiplied, extent, &modifiers);
    const modifier = for (supported) |candidate| {
        if (try capture.supportsCaptureDestination(.argb8888_premultiplied, extent, candidate) and
            try capture.supportsImport(.argb8888_premultiplied, extent, candidate) and
            try capture.supportsImport(.xrgb8888, extent, candidate)) break candidate;
    } else return error.SkipZigTest;
    const full = [_]render.Rect{extent.bounds()};
    const damaged: render.Rect = .{ .x = 11, .y = 7, .width = 23, .height = 13 };
    // Two disjoint nonadjacent rectangles leave a canary-filled gap.
    const damage = [_]render.Rect{ damaged, .{ .x = 43, .y = 30, .width = 9, .height = 8 } };
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const background: render.Rgb = .{ .red = 17, .green = 67, .blue = 137 };
    const screen: render.Rgb = .{ .red = 149, .green = 73, .blue = 19 };
    const accent: render.Rgb = .{ .red = 9, .green = 183, .blue = 41 };
    const visible = try capture.createRenderExport(extent, modifier);
    const visible_list = try capture.beginExportList(visible);
    try visible_list.clear(black);
    const visible_write = try visible_list.submitExport(visible, null);
    const visible_completion = try capture.exportCompletion(visible_write);
    defer if (visible_completion >= 0) {
        // zig-audit: acknowledge discard
        // reason: Close retires this owned producer completion.
        _ = linux.close(visible_completion);
    };
    try capture.finishExport(visible_write);
    try capture.publishExport(visible_write);
    // The fixture keeps this published occurrence held throughout all
    // captures, like a scanout slot. It never actually gives a foreign
    // reader the backing, so the final explicit release is locally known.
    defer capture.destroyExport(visible, .{ .write = visible_write, .fd = -1 }) catch |err| std.debug.panic("visible retirement: {t}", .{err});

    const local = try capture.createLocalCaptureSource(extent, modifier, .argb8888_premultiplied);
    defer capture.destroyExport(local, null) catch |err| std.debug.panic("local slot retirement: {t}", .{err});
    try std.testing.expectError(error.PresentationUnavailable, capture.exportMemory(local));
    // Private fixture access to the owner's exact duplicate demonstrates
    // refusal by DMA-BUF storage identity rather than merely ExportId.
    const local_info = try capture.exportInfo(local);
    const alias_fd = try (try capture.state().lookupExport(local)).memoryFd();
    defer {
        // zig-audit: acknowledge discard
        // reason: The fixture-owned alias is never passed to a foreign reader.
        _ = linux.close(alias_fd);
    }
    try std.testing.expectError(error.AliasedStorage, capture.importCaptureDestination(.{
        .format = .argb8888_premultiplied,
        .render_device = (try capture.dmabufDevice()).render,
        .extent = extent,
        .modifier = modifier,
        .stride = local_info.stride,
        .offset = local_info.offset,
        .memory_fd = alias_fd,
    }));
    var local_list = try capture.beginExportList(local);
    try local_list.clear(screen);
    try local_list.drawPhysical(.{ .fill = .{ .rect = damage[1], .color = accent } });
    try std.testing.expectError(error.PresentationUnavailable, local_list.submitExport(local, null));
    const local_write = try local_list.submitLocalExport(local);
    var current: ?ExportWrite = local_write;
    defer if (current) |write| capture.cancelExport(write) catch |err| std.debug.panic("local occurrence retirement: {t}", .{err});

    var padded: [64 * 48 * 4 + 48 * 4]u8 = @splat(0x55);
    const host = try render.Target.init(&padded, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4 + 4, .max_bytes = padded.len });
    try std.testing.expectError(error.GpuBusy, capture.captureExport(local_write, host, .argb8888_premultiplied, &full));
    const local_completion = try capture.exportCompletion(local_write);
    defer if (local_completion >= 0) {
        // zig-audit: acknowledge discard
        // reason: This real producer fence is independent of storage publication.
        _ = linux.close(local_completion);
    };
    try capture.finishExport(local_write);
    try waitSyncFileForTest(local_completion);
    try std.testing.expectError(error.PresentationUnavailable, capture.publishExport(local_write));
    const before_capture = capture.info();
    try std.testing.expectError(error.InvalidSourceRegion, capture.captureExport(local_write, host, .argb8888_premultiplied, &.{ damaged, damaged }));
    try std.testing.expectEqual(before_capture, capture.info());
    for (&padded) |byte| try std.testing.expectEqual(@as(u8, 0x55), byte);
    // Admitted damage occupies 1484 bytes, fits the 2048-byte transfer,
    // and may be supplied in either order.
    try capture.captureExport(local_write, host, .argb8888_premultiplied, &.{ damage[1], damage[0] });
    try std.testing.expectEqual(before_capture.transfer_bytes, capture.info().transfer_bytes);
    for (0..extent.height) |y| {
        const row = padded[y * host.stride_bytes ..][0..host.stride_bytes];
        for (0..extent.width) |x| {
            const expected: []const u8 = if (x >= 11 and x < 34 and y >= 7 and y < 20) &.{ screen.blue, screen.green, screen.red, 255 } else if (x >= 43 and x < 52 and y >= 30 and y < 38) &.{ accent.blue, accent.green, accent.red, 255 } else &.{ 0x55, 0x55, 0x55, 0x55 };
            try std.testing.expectEqualSlices(u8, expected, row[x * 4 ..][0..4]);
        }
        try std.testing.expectEqualSlices(u8, &.{ 0x55, 0x55, 0x55, 0x55 }, row[extent.width * 4 ..]);
    }

    // A second local writer uses true premultiplied alpha. Its source
    // is separately retained; neither the opaque pair nor visible
    // published image changes identity.
    const cursor = try capture.createLocalCaptureSource(extent, modifier, .argb8888_premultiplied);
    defer capture.destroyExport(cursor, null) catch |err| std.debug.panic("cursor slot retirement: {t}", .{err});
    const cursor_word: [1]u32 = .{0x80402010};
    const texture = try capture.allocateTexture(.{ .width = 1, .height = 1 }, .argb8888_premultiplied);
    defer capture.destroyTexture(texture) catch |err| std.debug.panic("cursor texture retirement: {t}", .{err});
    try capture.updateTexture(texture, .{ .x = 0, .y = 0 }, try render.PixelView.init(std.mem.sliceAsBytes(&cursor_word), .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .argb8888_premultiplied,
    }));
    const cursor_list = try capture.beginExportList(cursor);
    try cursor_list.clearTransparent();
    try cursor_list.drawPhysical(.{ .sample = .{ .texture = texture, .destination = .{ .physical = extent.bounds() } } });
    const cursor_write = try cursor_list.submitLocalExport(cursor);
    defer capture.cancelExport(cursor_write) catch |err| std.debug.panic("cursor occurrence retirement: {t}", .{err});
    try capture.finishExport(cursor_write);
    try capture.captureExport(cursor_write, host, .argb8888_premultiplied, &full);
    for (0..extent.height) |y| for (0..extent.width) |x| {
        try std.testing.expectEqualSlices(u8, &.{ 16, 32, 64, 128 }, padded[y * host.stride_bytes + x * 4 ..][0..4]);
    };

    // The same external allocation starts with known pixels and an
    // actual kernel reservation. Test opaque AR24/XR24 and cursor AR24,
    // including exact unchanged pixels outside damage.
    var pixels: [64 * 48 * 4]u8 = undefined;
    const read_target = try render.Target.init(&pixels, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = pixels.len });
    for ([_]DmaBufFormat{ .argb8888_premultiplied, .xrgb8888, .argb8888_premultiplied }, 0..) |destination_format, index| {
        const original = try client.createRenderExportFormat(extent, modifier, destination_format);
        const memory = try client.exportMemory(original);
        defer {
            // zig-audit: acknowledge discard
            // reason: Close the exact caller-owned destination descriptor.
            _ = linux.close(memory.fd);
        }
        const producer = try client.beginExportList(original);
        try producer.clear(background);
        const previous = try producer.submitExport(original, null);
        const produced = try client.exportCompletion(previous);
        defer if (produced >= 0) {
            // zig-audit: acknowledge discard
            // reason: Close the client's real producer fence.
            _ = linux.close(produced);
        };
        try client.finishExport(previous);
        try client.publishExport(previous);
        defer client.destroyExport(original, .{ .write = previous, .fd = -1 }) catch |err| std.debug.panic("client backing retirement: {t}", .{err});
        // Second destination uses its actual reservation without adding
        // a user fence (the client producer is already synchronously retired).
        const acquire = try captureReservationForTest(memory.fd, if (index == 1) -1 else produced);
        defer {
            // zig-audit: acknowledge discard
            // reason: The capture queues only a duplicate of this real reservation.
            _ = linux.close(acquire);
        }
        try waitSyncFileForTest(acquire);
        const destination = try capture.importCaptureDestination(.{
            .format = destination_format,
            .render_device = (try capture.dmabufDevice()).render,
            .extent = extent,
            .modifier = modifier,
            .stride = memory.info.stride,
            .offset = memory.info.offset,
            .memory_fd = memory.fd,
        });
        var destination_live = true;
        defer if (destination_live) capture.destroyExport(destination, null) catch |err| std.debug.panic("capture destination retirement: {t}", .{err});
        const admitted = capture.info();
        try std.testing.expectError(error.ExportLimit, capture.createLocalCaptureSource(extent, modifier, .argb8888_premultiplied));
        try std.testing.expectEqualDeep(admitted, capture.info());
        const source = if (index == 2) cursor_write else local_write;
        try std.testing.expectError(error.PresentationUnavailable, capture.queueCaptureCopy(visible_write, destination, acquire, &damage));
        try std.testing.expectError(error.AliasedStorage, capture.queueCaptureCopy(source, source.image, acquire, &damage));
        try std.testing.expectError(error.DescriptorFailure, capture.queueCaptureCopy(source, destination, -1, &damage));
        try std.testing.expectError(error.DescriptorFailure, capture.queueCaptureCopy(source, destination, memory.fd, &damage));
        try std.testing.expectError(error.InvalidSourceRegion, capture.queueCaptureCopy(source, destination, acquire, &.{ damaged, damaged }));
        try std.testing.expectError(error.InvalidSourceRegion, capture.queueCaptureCopy(source, destination, acquire, &.{}));
        try std.testing.expectError(error.InvalidSourceRegion, capture.queueCaptureCopy(source, destination, acquire, &.{.{ .x = 63, .y = 0, .width = 2, .height = 1 }}));
        const invalid_write: ExportWrite = .{ .image = source.image, .serial = source.serial + 1000 };
        try std.testing.expectError(error.StaleExport, capture.queueCaptureCopy(invalid_write, destination, acquire, &damage));
        const write = try capture.queueCaptureCopy(source, destination, acquire, &damage);
        try std.testing.expectError(error.GpuBusy, capture.cancelExport(source));
        try std.testing.expectError(error.GpuBusy, capture.destroyExport(destination, null));
        try std.testing.expectError(error.GpuBusy, capture.captureExport(source, host, .argb8888_premultiplied, &full));
        const completion = try capture.exportCompletion(write);
        defer if (completion >= 0) {
            // zig-audit: acknowledge discard
            // reason: Close the capture's exact exported completion.
            _ = linux.close(completion);
        };
        try capture.finishExport(write);
        try std.testing.expectError(error.PresentationUnavailable, capture.publishExport(write));
        const ready = try captureReservationForTest(memory.fd, completion);
        defer {
            // zig-audit: acknowledge discard
            // reason: Close the new actual reservation fence after the reader retires.
            _ = linux.close(ready);
        }
        // The one-shot binding is retired before the independent
        // client observes readiness and samples its original allocation.
        try capture.cancelExport(write);
        try capture.destroyExport(destination, null);
        destination_live = false;
        try std.testing.expectError(error.StaleExport, capture.exportInfo(destination));
        try waitSyncFileForTest(ready);
        const imported = try reader.importDmaBuf(.{
            .format = destination_format,
            .render_device = (try reader.dmabufDevice()).render,
            .extent = extent,
            .modifier = modifier,
            .stride = memory.info.stride,
            .offset = memory.info.offset,
            .memory_fd = memory.fd,
            .acquire_fd = ready,
        });
        try reader.draw(black, &.{.{ .sample = .{ .texture = imported, .destination = .{ .physical = extent.bounds() } } }});
        try reader.readback(read_target);
        for (0..extent.height) |y| for (0..extent.width) |x| {
            const inside = (x >= 11 and x < 34 and y >= 7 and y < 20) or (x >= 43 and x < 52 and y >= 30 and y < 38);
            const expected: []const u8 = if (!inside) &.{ background.blue, background.green, background.red, 0 } else if (index == 2) &.{ 16, 32, 64, 0 } else if (x >= 43) &.{ accent.blue, accent.green, accent.red, 0 } else &.{ screen.blue, screen.green, screen.red, 0 };
            try std.testing.expectEqualSlices(u8, expected, pixels[(y * extent.width + x) * 4 ..][0..4]);
        };
        // Composite the cursor over an opaque contrasting color to show
        // its fractional alpha survived the actual imported destination.
        if (index == 2) {
            try reader.draw(.{ .red = 255, .green = 255, .blue = 255 }, &.{.{ .sample = .{ .texture = imported, .destination = .{ .physical = extent.bounds() } } }});
            try reader.readback(read_target);
            // Independently inspect fractional alpha in both copied regions.
            for ([_]usize{ (7 * extent.width + 11) * 4, (30 * extent.width + 43) * 4 }) |offset|
                try std.testing.expectEqualSlices(u8, &.{ 143, 159, 191, 0 }, pixels[offset..][0..4]);
        }
        try reader.releaseImportedTexture(imported);
    }

    // Source occurrence retirement/reuse never grants access to a
    // previous write. XR24 storage cannot prove opaque AR24 alpha.
    try capture.cancelExport(local_write);
    current = null;
    local_list = try capture.beginExportList(local);
    try local_list.clear(background);
    const reused_local = try local_list.submitLocalExport(local);
    current = reused_local;
    try capture.finishExport(reused_local);
    try std.testing.expectError(error.StaleExport, capture.captureExport(local_write, host, .argb8888_premultiplied, &full));
    try capture.captureExport(reused_local, host, .argb8888_premultiplied, &full);
    try std.testing.expectEqualSlices(u8, &.{ background.blue, background.green, background.red, 255 }, padded[0..4]);
    const xrgb = try capture.createLocalCaptureSource(extent, modifier, .xrgb8888);
    defer capture.destroyExport(xrgb, null) catch |err| std.debug.panic("XR24 slot retirement: {t}", .{err});
    const xrgb_list = try capture.beginExportList(xrgb);
    try xrgb_list.clear(screen);
    const xrgb_write = try xrgb_list.submitLocalExport(xrgb);
    defer capture.cancelExport(xrgb_write) catch |err| std.debug.panic("XR24 write retirement: {t}", .{err});
    try capture.finishExport(xrgb_write);
    try std.testing.expectError(error.StaleExport, capture.captureExport(local_write, host, .argb8888_premultiplied, &full));
    try std.testing.expectError(error.FormatMismatch, capture.captureExport(xrgb_write, host, .argb8888_premultiplied, &full));
    try capture.captureExport(xrgb_write, host, .xrgb8888, &full);
    try std.testing.expectEqualSlices(u8, &.{ screen.blue, screen.green, screen.red, 0 }, padded[0..4]);
}

test "typed ARGB export preserves premultiplication across actual external reads" {
    if (comptime !dmabuf_enabled or !@import("executor_selection").hardware_tests) return error.SkipZigTest;
    const linux = std.os.linux;
    const extent: render.Extent = .{ .width = 64, .height = 48 };
    var admission = try directExportProofAdmission(extent, true);
    admission.config.max_imports = 1;
    admission.config.max_images = 2;
    const options: Options = .{
        .extent = extent,
        .max_allocation_bytes = 16 * 1024 * 1024,
        .max_commands = 8,
        .max_textures = 2,
        .max_texture_bytes = 64 * 48 * 4,
        .composite = true,
        .rounded_geometry = true,
        .mapping_coordinates = 128,
        .dmabuf = admission.config,
    };
    const producer = try Offscreen.init(std.testing.allocator, options);
    defer producer.deinit() catch |err| std.debug.panic("alpha producer retirement: {t}", .{err});
    var reader_options = options;
    reader_options.group_extent = .{ .width = 12, .height = 12 };
    const consumer = try Offscreen.init(std.testing.allocator, reader_options);
    defer consumer.deinit() catch |err| std.debug.panic("alpha reader retirement: {t}", .{err});
    const format_: DmaBufFormat = .argb8888_premultiplied;
    // Compare the complete actual driver table against exact typed admission.
    // Neither inventory is constrained to the sampling-import inventory.
    const physical = producer.state().device.physical;
    var properties: vk.VkDrmFormatModifierPropertiesListEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT };
    // zig-audit: acknowledge ptr_cast
    // reason: The hardware witness independently queries the complete raw driver modifier table.
    var query: vk.VkFormatProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext = @ptrCast(&properties) };
    vk.vkGetPhysicalDeviceFormatProperties2(physical, gpu_allocations.format, &query);
    var available: [256]vk.VkDrmFormatModifierPropertiesEXT = undefined;
    try std.testing.expect(properties.drmFormatModifierCount <= available.len);
    properties.pDrmFormatModifierProperties = &available;
    vk.vkGetPhysicalDeviceFormatProperties2(physical, gpu_allocations.format, &query);
    try std.testing.expect(properties.drmFormatModifierCount <= available.len);
    const sentinel: u64 = 0x123456789abcdef;
    for ([_]DmaBufFormat{ .xrgb8888, .argb8888_premultiplied }) |pixel_format| {
        var inventory: [256]u64 = @splat(sentinel);
        const modifiers = try producer.renderExportModifiers(pixel_format, extent, &inventory);
        try std.testing.expect(std.mem.indexOfScalar(u64, modifiers, admission.modifier) != null);
        for (available[0..properties.drmFormatModifierCount]) |entry| {
            const offered = std.mem.indexOfScalar(u64, modifiers, entry.drmFormatModifier) != null;
            try std.testing.expectEqual(try producer.supportsRenderExportFormat(extent, entry.drmFormatModifier, pixel_format), offered);
        }
        var insufficient: [256]u64 = @splat(sentinel);
        try std.testing.expectError(error.ModifierCapacity, producer.renderExportModifiers(pixel_format, extent, insufficient[0 .. modifiers.len - 1]));
        for (insufficient) |untouched| try std.testing.expectEqual(sentinel, untouched);
        for (inventory[modifiers.len..]) |untouched| try std.testing.expectEqual(sentinel, untouched);
        const before = producer.info().export_bytes;
        for (modifiers, 0..) |modifier, index| {
            try std.testing.expect(std.mem.indexOfScalar(u64, modifiers[0..index], modifier) == null);
            try std.testing.expect(try producer.supportsRenderExportFormat(extent, modifier, pixel_format));
            const target = try producer.createRenderExportFormat(extent, modifier, pixel_format);
            const info = try producer.exportInfo(target);
            try std.testing.expectEqual(pixel_format, info.format);
            try std.testing.expectEqual(modifier, info.modifier);
            try std.testing.expectEqualDeep(extent, info.extent);
            try producer.destroyExport(target, null);
        }
        try std.testing.expectEqual(before, producer.info().export_bytes);
        std.debug.print("render export inventory format={t} raw={d} admitted={d} modifiers={any} exact_allocations={d}\n", .{ pixel_format, properties.drmFormatModifierCount, modifiers.len, modifiers, modifiers.len });
    }
    var refused: [2]u64 = @splat(sentinel);
    try std.testing.expectEqual(@as(usize, 0), (try producer.renderExportModifiers(.abgr8888_premultiplied, extent, &refused)).len);
    try std.testing.expectError(error.InvalidExtent, producer.renderExportModifiers(.xrgb8888, .{ .width = 0, .height = 48 }, &refused));
    try std.testing.expectEqual([2]u64{ sentinel, sentinel }, refused);
    try std.testing.expect(try producer.supportsRenderExportFormat(extent, admission.modifier, format_));
    try std.testing.expect(!try producer.supportsRenderExportFormat(extent, admission.modifier, .abgr8888_premultiplied));
    try std.testing.expectError(error.FormatUnavailable, producer.createRenderExportFormat(extent, admission.modifier, .abgr8888_premultiplied));
    const opaque_id = try producer.createRenderExport(extent, admission.modifier);
    try std.testing.expectEqual(DmaBufFormat.xrgb8888, (try producer.exportInfo(opaque_id)).format);
    const opaque_list = try producer.beginExportList(opaque_id);
    try std.testing.expectError(error.FormatUnavailable, opaque_list.clearTransparent());
    try opaque_list.abort();
    try producer.destroyExport(opaque_id, null);
    const ordinary = try producer.beginList();
    try std.testing.expectError(error.PresentationUnavailable, ordinary.clearTransparent());
    try ordinary.abort();

    const id = try producer.createRenderExportFormat(extent, admission.modifier, format_);
    var release: ?ExportRelease = null;
    var export_live = true;
    defer if (export_live) producer.destroyExport(id, release) catch |err| std.debug.panic("alpha export retirement: {t}", .{err});
    const memory = try producer.exportMemory(id);
    // zig-audit: acknowledge discard
    // reason: Close consumes the owned descriptor even on error.
    defer _ = linux.close(memory.fd);
    try std.testing.expectEqual(format_, memory.info.format);
    const tex_extent: render.Extent = .{ .width = 2, .height = 1 };
    const texture = try producer.allocateTexture(tex_extent, .rgba8);
    defer producer.destroyTexture(texture) catch |err| std.debug.panic("alpha texture retirement: {t}", .{err});
    try producer.updateTexture(texture, .{ .x = 0, .y = 0 }, try render.PixelView.init(&.{ 255, 0, 0, 128, 0, 0, 255, 0 }, .{
        .extent = tex_extent,
        .stride_bytes = 8,
        .max_bytes = 8,
        .format = .rgba8,
    }));
    const premul_extent: render.Extent = .{ .width = 1, .height = 1 };
    const premul = try producer.allocateTexture(premul_extent, .argb8888_premultiplied);
    defer producer.destroyTexture(premul) catch |err| std.debug.panic("premultiplied texture retirement: {t}", .{err});
    const premul_word: [1]u32 = .{0x6050280f};
    try producer.updateTexture(premul, .{ .x = 0, .y = 0 }, try render.PixelView.init(std.mem.sliceAsBytes(&premul_word), .{
        .extent = premul_extent,
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .argb8888_premultiplied,
    }));
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const white: render.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    var coverage_bytes: [64 * 48 * 4]u8 = undefined;
    const coverage_target = try render.Target.init(&coverage_bytes, .{ .width_px = 64, .height_px = 48, .stride_bytes = 64 * 4, .max_bytes = coverage_bytes.len });
    try coverage_target.clear(black);
    try (try render.Canvas.root(coverage_target)).roundedRect(.{ .x = 0, .y = 16, .width = 16, .height = 16 }, .{ .radius = 4, .color = white, .opacity = 128 });
    for (0..2) |round| {
        const list = try producer.beginExportList(id);
        if (round == 0) {
            try list.clear(white);
            try list.clearTransparent();
            const nearest: Command = .{ .sample = .{
                .texture = texture,
                .source = .{ .x = 0, .y = 0, .width = 1, .height = 1 },
                .destination = .{ .physical = .{ .x = 0, .y = 0, .width = 16, .height = 16 } },
            } };
            try list.drawPhysical(nearest);
            try list.drawPhysical(nearest);
            try list.drawPhysical(.{ .sample = .{
                .texture = texture,
                .filter = .linear,
                .destination = .{ .physical = .{ .x = 16, .y = 0, .width = 3, .height = 16 } },
            } });
            try list.drawPhysical(.{ .fill = .{ .rect = .{ .x = 32, .y = 0, .width = 16, .height = 16 }, .color = white } });
            try list.sample(premul, try render.Geometry.root(extent, null), .{
                .destination = .{ .x = 48.25, .y = 0.25, .width = 15.75, .height = 15.75 },
                .opacity = 128,
                .filter = .linear,
            }, white, false);
            try list.roundedRect(try render.Geometry.root(extent, null), .{ .x = 0, .y = 16, .width = 16, .height = 16 }, .{ .radius = 4, .color = white, .opacity = 128 });
        } else {
            try list.clearTransparent();
            try list.clear(black);
            try std.testing.expectError(error.ExportReleaseRequired, list.submitExport(id, null));
        }
        const write = try list.submitExport(id, release);
        release = null;
        defer if (release == null) producer.cancelExport(write) catch |err| std.debug.panic("alpha unpublished write retirement: {t}", .{err});
        const acquire = try producer.exportCompletion(write);
        defer if (acquire >= 0) {
            // zig-audit: acknowledge discard
            // reason: The caller owns the producer sync-file.
            _ = linux.close(acquire);
        };
        try producer.publishExport(write);
        // The only external reader is retired within this round. Its
        // release is known locally even if a later assertion fails.
        release = .{ .write = write, .fd = -1 };
        try producer.finishExport(write);
        try waitSyncFileForTest(acquire);
        const imported = try consumer.importDmaBuf(.{
            .binding = null,
            .format = memory.info.format,
            .render_device = (try producer.dmabufDevice()).render,
            .extent = extent,
            .modifier = memory.info.modifier,
            .stride = memory.info.stride,
            .offset = memory.info.offset,
            .memory_fd = memory.fd,
            .acquire_fd = acquire,
        });
        defer consumer.releaseImportedTexture(imported) catch |err| std.debug.panic("alpha import retirement: {t}", .{err});
        const sample: Command = .{ .sample = .{
            .texture = imported,
            .destination = .{ .physical = extent.bounds() },
        } };
        var bytes: [64 * 48 * 4]u8 = undefined;
        const target = try render.Target.init(&bytes, .{ .width_px = 64, .height_px = 48, .stride_bytes = 64 * 4, .max_bytes = bytes.len });
        for ([_]render.Rgb{ black, white }, [_]u32{ 0, 255 }) |background, bg| {
            try consumer.draw(background, &.{sample});
            try consumer.readback(target);
            for (0..48) |y| for (0..64) |x| {
                var a: u32 = 0;
                var rgb: [3]u32 = @splat(0);
                if (round == 1) {
                    a = 255;
                } else if (y < 16 and x < 16) {
                    a = 192;
                    rgb[2] = 192;
                } else if (y < 16 and x >= 16 and x < 19) {
                    a = ([_]u32{ 128, 64, 0 })[x - 16];
                    rgb[2] = a;
                } else if (y < 16 and x >= 32 and x < 48) {
                    a = 255;
                    rgb = @splat(255);
                } else if (y < 16 and x >= 48) {
                    a = 48;
                    rgb = .{ 8, 20, 40 };
                } else if (y >= 16 and y < 32 and x < 16) {
                    a = coverage_bytes[(y * 64 + x) * 4];
                    rgb = @splat(a);
                }
                var expected: [4]u8 = @splat(0);
                for (rgb, 0..) |channel, i| expected[i] = @intCast(channel + (bg * (255 - a) + 127) / 255);
                try std.testing.expectEqualSlices(u8, &expected, bytes[(y * 64 + x) * 4 ..][0..4]);
            };
        }
        if (round == 0) {
            const region: render.Rect = .{ .x = 0, .y = 0, .width = 12, .height = 12 };
            const clip: render.RoundedClip = .{ .bounds = .{ .x = 0, .y = 0, .width = 16, .height = 16 }, .radius = 5 };
            const parent: render.Rgb = .{ .red = 64, .green = 128, .blue = 191 };
            const grouped = try consumer.beginList();
            try grouped.clear(black);
            try grouped.drawRoundedGroup(region, clip, &.{ .{ .fill = .{ .rect = region, .color = parent } }, sample });
            try grouped.submit();
            try std.testing.expectError(error.GpuBusy, consumer.releaseImportedTexture(imported));
            try consumer.wait();
            try consumer.readback(target);
            // The imported child is premultiplied red 192/255. Blend it
            // over the opaque parent before applying the corner coverage.
            const word: u32 = 0x00d0202f;
            const view = try render.PixelView.init(std.mem.asBytes(&word), .{ .extent = .{ .width = 1, .height = 1 }, .stride_bytes = 4, .max_bytes = 4, .format = .xrgb8888 });
            var expected: [bytes.len]u8 = undefined;
            const reference = try render.Target.init(&expected, .{ .width_px = 64, .height_px = 48, .stride_bytes = 64 * 4, .max_bytes = expected.len });
            try reference.clear(black);
            try (try render.Canvas.root(reference)).drawImage(view, .{ .destination = render.FractionalRect.fromRect(region), .filter = .nearest, .rounded_clip = clip });
            try std.testing.expectEqualSlices(u8, &expected, &bytes);
        }
    }
    try producer.destroyExport(id, release);
    export_live = false;
    try std.testing.expectEqual(@as(u32, 0), producer.info().export_count);
}

test "copy exports default to device-local memory" {
    const options: ExportOptions = .{ .modifier = 0 };
    try std.testing.expectEqual(export_image.MemoryPlacement.device_local, options.memory);
}
