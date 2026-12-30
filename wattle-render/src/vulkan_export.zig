//! Explicit single-plane export storage on the existing Vulkan device.
//! No window dependencies, WSI, command pool or independent device owner.
const std = @import("std");
const linux = std.os.linux;
const vk = @import("vulkan_abi");
const render = @import("wattle_render");
const owner = @import("vulkan.zig");
const Error = owner.Error;
const checked = owner.checked;
const format = vk.VK_FORMAT_B8G8R8A8_UNORM;
const external = vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
const sync_fd = vk.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT;

/// Device extensions required by the explicit external image and sync-file path.
pub const extensions = [_][*c]const u8{
    vk.VK_EXT_EXTERNAL_MEMORY_DMA_BUF_EXTENSION_NAME,
    vk.VK_KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME,
    vk.VK_EXT_IMAGE_DRM_FORMAT_MODIFIER_EXTENSION_NAME,
    vk.VK_EXT_QUEUE_FAMILY_FOREIGN_EXTENSION_NAME,
    vk.VK_KHR_EXTERNAL_SEMAPHORE_FD_EXTENSION_NAME,
};

fn hasExtension(physical: vk.VkPhysicalDevice, name: []const u8) Error!bool {
    var count: u32 = 0;
    try checked(vk.vkEnumerateDeviceExtensionProperties(physical, null, &count, null));
    var entries: [512]vk.VkExtensionProperties = undefined;
    if (count > entries.len) return error.DeviceUnavailable;
    try checked(vk.vkEnumerateDeviceExtensionProperties(physical, null, &count, &entries));
    for (entries[0..count]) |entry| if (std.mem.eql(u8, std.mem.sliceTo(&entry.extensionName, 0), name)) return true;
    return false;
}

/// Linux dev_t wire representation; primary and render nodes may both
/// identify the selected physical device, but never a different GPU.
pub fn deviceNumber(major: u64, minor: u64) u64 {
    return (minor & 0xff) | (major & 0xfff) << 8 | (minor & ~@as(u64, 0xff)) << 12 | (major & ~@as(u64, 0xfff)) << 32;
}

/// Exact physical-device node identity, only if DRM properties are supported.
pub fn deviceIdentity(physical: vk.VkPhysicalDevice) Error!?owner.DmaBufDevice {
    if (!try hasExtension(physical, vk.VK_EXT_PHYSICAL_DEVICE_DRM_EXTENSION_NAME)) return null;
    var props: vk.VkPhysicalDeviceDrmPropertiesEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRM_PROPERTIES_EXT };
    // zig-audit: acknowledge ptr_cast
    // reason: Exact VkPhysicalDeviceDrmPropertiesEXT query chain.
    var query: vk.VkPhysicalDeviceProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = @ptrCast(&props) };
    vk.vkGetPhysicalDeviceProperties2(physical, &query);
    if (props.hasRender != vk.VK_TRUE or props.renderMajor < 0 or props.renderMinor < 0) return null;
    return .{ .render = deviceNumber(@intCast(props.renderMajor), @intCast(props.renderMinor)), .primary = if (props.hasPrimary == vk.VK_TRUE and props.primaryMajor >= 0 and props.primaryMinor >= 0) deviceNumber(@intCast(props.primaryMajor), @intCast(props.primaryMinor)) else null };
}

/// Require both directions of the binary SYNC_FD bridge.
pub fn admitDevice(physical: vk.VkPhysicalDevice) Error!void {
    for (extensions) |name| if (!try hasExtension(physical, std.mem.span(name))) return error.PresentationUnavailable;
    const query: vk.VkPhysicalDeviceExternalSemaphoreInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO, .handleType = sync_fd };
    var result: vk.VkExternalSemaphoreProperties = .{ .sType = vk.VK_STRUCTURE_TYPE_EXTERNAL_SEMAPHORE_PROPERTIES };
    vk.vkGetPhysicalDeviceExternalSemaphoreProperties(physical, &query, &result);
    const flags = vk.VK_EXTERNAL_SEMAPHORE_FEATURE_IMPORTABLE_BIT | vk.VK_EXTERNAL_SEMAPHORE_FEATURE_EXPORTABLE_BIT;
    if (result.externalSemaphoreFeatures & flags != flags or result.compatibleHandleTypes & sync_fd == 0) return error.PresentationUnavailable;
}

/// Check the exact extent and explicit modifier for one exportable plane.
pub fn supports(physical: vk.VkPhysicalDevice, size: render.Extent, modifier: u64) Error!bool {
    return supportsUsage(physical, format, size, modifier, vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT, vk.VK_FORMAT_FEATURE_TRANSFER_DST_BIT, false);
}

// tile.comp stores B,G,R,X bytes through an rgba8 storage view.
const tile_format = vk.VK_FORMAT_R8G8B8A8_UNORM;

/// Require single-plane exportable storage for the tile shader.
pub fn supportsCompute(physical: vk.VkPhysicalDevice, size: render.Extent, modifier: u64) Error!bool {
    return supportsUsage(physical, tile_format, size, modifier, vk.VK_IMAGE_USAGE_STORAGE_BIT, vk.VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT, false);
}

/// Enumerate modifiers for the same storage-image contract.
pub fn computeModifiers(physical: vk.VkPhysicalDevice, size: render.Extent, destination: []u64) Error![]const u64 {
    return enumerateUsage(physical, tile_format, size, vk.VK_IMAGE_USAGE_STORAGE_BIT, vk.VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT, false, destination);
}

const render_usage: vk.VkImageUsageFlags = vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
const render_features: vk.VkFormatFeatureFlags = vk.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT | vk.VK_FORMAT_FEATURE_TRANSFER_SRC_BIT;

fn renderUsage(composite: bool) vk.VkImageUsageFlags {
    return render_usage | (if (composite) @as(vk.VkImageUsageFlags, vk.VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT) else 0);
}

/// Admit the exact direct raster attachment usage and explicit modifier.
pub fn supportsRender(physical: vk.VkPhysicalDevice, size: render.Extent, modifier: u64, composite: bool) Error!bool {
    return supportsUsage(physical, format, size, modifier, renderUsage(composite), render_features, false);
}

/// Enumerate the same exportable raster attachments as supportsRender.
/// No sampling/import requirement is implied for a local producer.
pub fn renderExportModifiers(physical: vk.VkPhysicalDevice, size: render.Extent, composite: bool, destination: []u64) Error![]const u64 {
    return enumerateUsage(physical, format, size, renderUsage(composite), render_features, false, destination);
}

/// Admit the exact direct raster attachment usage for imported memory.
pub fn supportsRenderImport(physical: vk.VkPhysicalDevice, size: render.Extent, modifier: u64, composite: bool) Error!bool {
    return supportsUsage(physical, format, size, modifier, renderUsage(composite), render_features, true);
}

/// Admit a writable imported packed image for a transfer, without
/// requiring a render attachment or sampling capability.
pub fn supportsCaptureDestination(physical: vk.VkPhysicalDevice, size: render.Extent, modifier: u64) Error!bool {
    return supportsUsage(physical, format, size, modifier, vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT, vk.VK_FORMAT_FEATURE_TRANSFER_DST_BIT, true);
}

/// Admit the actual external image format, modifier and sampling usage.
/// Export remains the independent opaque BGRA allocation contract.
pub fn supportsImport(physical: vk.VkPhysicalDevice, image_format: vk.VkFormat, size: render.Extent, modifier: u64) Error!bool {
    return supportsUsage(physical, image_format, size, modifier, vk.VK_IMAGE_USAGE_SAMPLED_BIT, vk.VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT, true);
}

/// Enumerate packed import capability using the same external image query
/// as exact admission. Capacity failure leaves caller storage unchanged.
pub fn importModifiers(physical: vk.VkPhysicalDevice, image_format: vk.VkFormat, size: render.Extent, destination: []u64) Error![]const u64 {
    return enumerateUsage(physical, image_format, size, vk.VK_IMAGE_USAGE_SAMPLED_BIT, vk.VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT, true, destination);
}

fn enumerateUsage(physical: vk.VkPhysicalDevice, image_format: vk.VkFormat, size: render.Extent, usage: vk.VkImageUsageFlags, features: vk.VkFormatFeatureFlags, importing: bool, destination: []u64) Error![]const u64 {
    var available: [256]vk.VkDrmFormatModifierPropertiesEXT = undefined;
    var admitted: [256]u64 = undefined;
    var count: usize = 0;
    for (try modifierProperties(physical, image_format, &available)) |entry| {
        if (!try supportsExternalUsage(physical, image_format, size, entry, usage, features, importing)) continue;
        if (std.mem.indexOfScalar(u64, admitted[0..count], entry.drmFormatModifier) != null) continue;
        admitted[count] = entry.drmFormatModifier;
        count += 1;
    }
    if (count > destination.len) return error.ModifierCapacity;
    @memcpy(destination[0..count], admitted[0..count]);
    return destination[0..count];
}

fn modifierProperties(physical: vk.VkPhysicalDevice, image_format: vk.VkFormat, available: []vk.VkDrmFormatModifierPropertiesEXT) Error![]const vk.VkDrmFormatModifierPropertiesEXT {
    var list: vk.VkDrmFormatModifierPropertiesListEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT };
    // zig-audit: acknowledge ptr_cast
    // reason: Exact format modifier capability query.
    var props: vk.VkFormatProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext = @ptrCast(&list) };
    vk.vkGetPhysicalDeviceFormatProperties2(physical, image_format, &props);
    if (list.drmFormatModifierCount > available.len) return error.FormatUnavailable;
    list.pDrmFormatModifierProperties = available.ptr;
    vk.vkGetPhysicalDeviceFormatProperties2(physical, image_format, &props);
    if (list.drmFormatModifierCount > available.len) return error.FormatUnavailable;
    return available[0..list.drmFormatModifierCount];
}

fn supportsUsage(physical: vk.VkPhysicalDevice, image_format: vk.VkFormat, size: render.Extent, modifier: u64, usage: vk.VkImageUsageFlags, features: vk.VkFormatFeatureFlags, importing: bool) Error!bool {
    if (modifier == 0x00ff_ffff_ffff_ffff) return false;
    var available: [256]vk.VkDrmFormatModifierPropertiesEXT = undefined;
    for (try modifierProperties(physical, image_format, &available)) |entry| {
        if (entry.drmFormatModifier == modifier and try supportsExternalUsage(physical, image_format, size, entry, usage, features, importing)) return true;
    }
    return false;
}

fn supportsExternalUsage(physical: vk.VkPhysicalDevice, image_format: vk.VkFormat, size: render.Extent, entry: vk.VkDrmFormatModifierPropertiesEXT, usage: vk.VkImageUsageFlags, features: vk.VkFormatFeatureFlags, importing: bool) Error!bool {
    if (entry.drmFormatModifier == 0x00ff_ffff_ffff_ffff or entry.drmFormatModifierPlaneCount != 1 or entry.drmFormatModifierTilingFeatures & features != features) return false;
    const mi: vk.VkPhysicalDeviceImageDrmFormatModifierInfoEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT, .drmFormatModifier = entry.drmFormatModifier, .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE };
    const ei: vk.VkPhysicalDeviceExternalImageFormatInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO, .pNext = &mi, .handleType = external };
    const query: vk.VkPhysicalDeviceImageFormatInfo2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2, .pNext = &ei, .format = image_format, .type = vk.VK_IMAGE_TYPE_2D, .tiling = vk.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT, .usage = usage };
    var ep: vk.VkExternalImageFormatProperties = .{ .sType = vk.VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES };
    // zig-audit: acknowledge ptr_cast
    // reason: Query actual external-memory compatibility and extent.
    var result: vk.VkImageFormatProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2, .pNext = @ptrCast(&ep) };
    const rc = vk.vkGetPhysicalDeviceImageFormatProperties2(physical, &query, &result);
    if (rc == vk.VK_ERROR_FORMAT_NOT_SUPPORTED) return false;
    try checked(rc);
    const required: vk.VkExternalMemoryFeatureFlags = if (importing) vk.VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT else vk.VK_EXTERNAL_MEMORY_FEATURE_EXPORTABLE_BIT;
    return ep.externalMemoryProperties.externalMemoryFeatures & required != 0 and ep.externalMemoryProperties.compatibleHandleTypes & external != 0 and result.imageFormatProperties.maxExtent.width >= size.width and result.imageFormatProperties.maxExtent.height >= size.height;
}

/// Kernel backing identity, independent of duplicated descriptor numbers.
/// This detects exact DMA-BUF object aliasing, not arbitrary driver aliases.
pub const StorageIdentity = struct {
    major: u32,
    minor: u32,
    inode: u64,
};

/// Read the backing identity without mapping or taking ownership.
pub fn storageIdentity(fd: i32) Error!StorageIdentity {
    if (fd < 0) return error.DescriptorFailure;
    var info: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &info);
    if (linux.errno(rc) != .SUCCESS or !info.mask.INO or info.ino == 0) return error.DescriptorFailure;
    return .{ .major = info.dev_major, .minor = info.dev_minor, .inode = info.ino };
}

/// Each export image carries its own completion and temporary-import semaphore.
pub const Image = struct {
    /// Fixed allocation authority; local captures never enter FOREIGN,
    /// and a one-shot imported destination never becomes a render target.
    pub const Role = enum { external, local_capture_source, capture_destination };

    generation: u64,
    role: Role = .external,
    info: owner.ExportInfo,
    storage: StorageIdentity = undefined,
    // Export once. Some drivers mint distinct DMA-BUF objects on repeated
    // memory export calls. All owner-issued handles duplicate this object.
    memory_fd: i32 = -1,
    image: vk.VkImage = null,
    memory: vk.VkDeviceMemory = null,
    // Direct targets reuse the existing executor, rather than
    // allocate or record an additional copy command.
    render_view: vk.VkImageView = null,
    framebuffer: vk.VkFramebuffer = null,
    completion: vk.VkSemaphore = null,
    reuse: vk.VkSemaphore = null,
    // One bounded executable copy recording per exported image. Never
    // resubmit a recording after its source allocation is retired.
    copy_command: vk.VkCommandBuffer = null,
    recorded_source: vk.VkImage = null,
    recorded_foreign: bool = false,
    // Serial also records whether the image has ever been transferred to
    // FOREIGN. Cancellation invalidates the write, not its image layout.
    serial: ?u64 = null,
    phase: enum { idle, submitted, consumed, ready, published } = .idle,

    /// Only a raster destination requires a compatible render pass.
    pub const Writer = union(enum) { copy, raster: vk.VkRenderPass, compute };

    /// Allocate the storage and exactly the submission resources for this writer.
    pub fn init(device: vk.VkDevice, pool: vk.VkCommandPool, properties: vk.VkPhysicalDeviceMemoryProperties, size: render.Extent, modifier: u64, budget: u64, generation: u64, writer: Writer, composite: bool, imported: ?owner.DmaBufDestination, role: Role) Error!Image {
        var self: Image = .{ .generation = generation, .role = role, .info = .{ .extent = size, .modifier = modifier, .stride = 0, .offset = 0, .allocation_bytes = 0, .fd_bytes = 0 } };
        errdefer self.deinit(device, pool);
        const mi: vk.VkImageDrmFormatModifierListCreateInfoEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT, .drmFormatModifierCount = 1, .pDrmFormatModifiers = &modifier };
        const plane: vk.VkSubresourceLayout = if (imported) |source| .{ .offset = source.offset, .rowPitch = source.stride } else .{};
        const explicit: vk.VkImageDrmFormatModifierExplicitCreateInfoEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT, .drmFormatModifier = modifier, .drmFormatModifierPlaneCount = 1, .pPlaneLayouts = &plane };
        const ei: vk.VkExternalMemoryImageCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO, .pNext = if (imported != null) &explicit else &mi, .handleTypes = external };
        const image_format: vk.VkFormat = if (writer == .compute) tile_format else format;
        const usage: vk.VkImageUsageFlags = switch (writer) {
            .copy => vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT,
            .raster => renderUsage(composite),
            .compute => vk.VK_IMAGE_USAGE_STORAGE_BIT,
        };
        const ci: vk.VkImageCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .pNext = &ei, .imageType = vk.VK_IMAGE_TYPE_2D, .format = image_format, .extent = .{ .width = size.width, .height = size.height, .depth = 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = vk.VK_SAMPLE_COUNT_1_BIT, .tiling = vk.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT, .usage = usage, .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE, .initialLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED };
        var image: vk.VkImage = null;
        try checked(vk.vkCreateImage(device, &ci, null, &image));
        self.image = image;
        var req: vk.VkMemoryRequirements = undefined;
        vk.vkGetImageMemoryRequirements(device, image, &req);
        if (req.size == 0 or req.size > budget) return error.MemoryBudget;
        var memory_bits = req.memoryTypeBits;
        var bytes = req.size;
        if (imported) |source| {
            std.debug.assert(writer == .raster or role == .capture_destination);
            self.storage = try storageIdentity(source.memory_fd);
            const end = linux.lseek(source.memory_fd, 0, linux.SEEK.END);
            if (linux.errno(end) != .SUCCESS or end == 0) return error.DescriptorFailure;
            if (req.size > end or source.offset >= end or @as(u64, source.stride) * size.height > end - source.offset) return error.InvalidStorage;
            if (end > budget) return error.MemoryBudget;
            bytes = end;
            // zig-audit: acknowledge ptr_cast
            // reason: Resolve the enabled exact external-memory fd query.
            const get: vk.PFN_vkGetMemoryFdPropertiesKHR = @ptrCast(vk.vkGetDeviceProcAddr(device, "vkGetMemoryFdPropertiesKHR"));
            var fd_props: vk.VkMemoryFdPropertiesKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR };
            const rc = (get orelse return error.PresentationUnavailable)(device, external, source.memory_fd, &fd_props);
            if (rc == vk.VK_ERROR_INVALID_EXTERNAL_HANDLE) return error.DescriptorFailure;
            try checked(rc);
            memory_bits &= fd_props.memoryTypeBits;
            const retained = linux.fcntl(source.memory_fd, linux.F.DUPFD_CLOEXEC, 0);
            if (linux.errno(retained) != .SUCCESS) return error.DescriptorFailure;
            self.memory_fd = @intCast(retained);
        }
        const memory_type: u32 = for (properties.memoryTypes[0..properties.memoryTypeCount], 0..) |m, i| {
            if (memory_bits & (@as(u32, 1) << @as(u5, @intCast(i))) != 0 and (imported != null or m.propertyFlags & vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT != 0) and m.propertyFlags & (vk.VK_MEMORY_PROPERTY_PROTECTED_BIT | vk.VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT) == 0) break @intCast(i);
        } else return error.MemoryTypeUnavailable;
        const dedicated: vk.VkMemoryDedicatedAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO, .image = image };
        const export_info: vk.VkExportMemoryAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO, .pNext = &dedicated, .handleTypes = external };
        var import_fd: i32 = -1;
        if (imported != null) import_fd = try self.memoryFd();
        defer if (import_fd >= 0) {
            // zig-audit: acknowledge discard
            // reason: A refused Vulkan allocation leaves this duplicate locally owned.
            _ = linux.close(import_fd);
        };
        const import_info: vk.VkImportMemoryFdInfoKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR, .pNext = &dedicated, .handleType = external, .fd = import_fd };
        const ai: vk.VkMemoryAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .pNext = if (imported != null) &import_info else &export_info, .allocationSize = bytes, .memoryTypeIndex = memory_type };
        var memory: vk.VkDeviceMemory = null;
        const result = vk.vkAllocateMemory(device, &ai, null, &memory);
        if (result == vk.VK_ERROR_INVALID_EXTERNAL_HANDLE) return error.DescriptorFailure;
        try checked(result);
        import_fd = -1;
        self.memory = memory;
        self.info.allocation_bytes = bytes;
        try checked(vk.vkBindImageMemory(device, image, memory, 0));
        // zig-audit: acknowledge ptr_cast
        // reason: Resolve the exact enabled Vulkan extension entrypoint.
        const get_modifier: vk.PFN_vkGetImageDrmFormatModifierPropertiesEXT = @ptrCast(vk.vkGetDeviceProcAddr(device, "vkGetImageDrmFormatModifierPropertiesEXT"));
        var actual: vk.VkImageDrmFormatModifierPropertiesEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_PROPERTIES_EXT };
        try checked((get_modifier orelse return error.PresentationUnavailable)(device, image, &actual));
        if (actual.drmFormatModifier != modifier) return error.FormatUnavailable;
        if (imported == null) {
            self.memory_fd = try self.newMemoryFd(device);
            self.storage = try storageIdentity(self.memory_fd);
        }
        const end = linux.lseek(self.memory_fd, 0, linux.SEEK.END);
        if (linux.errno(end) != .SUCCESS or end == 0) return error.DescriptorFailure;
        self.info.fd_bytes = end;
        const sub: vk.VkImageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT };
        var layout: vk.VkSubresourceLayout = undefined;
        vk.vkGetImageSubresourceLayout(device, image, &sub, &layout);
        if (layout.offset > std.math.maxInt(u32) or layout.rowPitch < @as(u64, size.width) * 4 or layout.rowPitch > std.math.maxInt(u32) or layout.offset >= end or layout.rowPitch * size.height > end - layout.offset) return error.InvalidExtent;
        self.info.offset = @intCast(layout.offset);
        self.info.stride = @intCast(layout.rowPitch);
        if (imported) |source| {
            if (source.offset != self.info.offset or source.stride != self.info.stride) return error.InvalidStorage;
        }
        try self.ensureSemaphores(device, role != .local_capture_source);
        if (writer != .copy) {
            const view_info: vk.VkImageViewCreateInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                .image = self.image,
                .viewType = vk.VK_IMAGE_VIEW_TYPE_2D,
                .format = image_format,
                .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
            };
            try checked(vk.vkCreateImageView(device, &view_info, null, &self.render_view));
            if (writer == .compute) return self;
            const framebuffer_info: vk.VkFramebufferCreateInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
                .renderPass = writer.raster,
                .attachmentCount = 1,
                .pAttachments = &self.render_view,
                .width = size.width,
                .height = size.height,
                .layers = 1,
            };
            try checked(vk.vkCreateFramebuffer(device, &framebuffer_info, null, &self.framebuffer));
            return self;
        }
        const command_info: vk.VkCommandBufferAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = pool,
            .level = vk.VK_COMMAND_BUFFER_LEVEL_PRIMARY,
            .commandBufferCount = 1,
        };
        var command: vk.VkCommandBuffer = null;
        try checked(vk.vkAllocateCommandBuffers(device, &command_info, &command));
        self.copy_command = command;
        return self;
    }

    /// Recreate only a semaphore retired by an exact cancellation/refusal.
    /// No creation churn on the steady path.
    pub fn ensureSemaphores(self: *Image, device: vk.VkDevice, reuse: bool) Error!void {
        const external_info: vk.VkExportSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO, .handleTypes = sync_fd };
        if (self.completion == null) {
            const info: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &external_info };
            var semaphore: vk.VkSemaphore = null;
            try checked(vk.vkCreateSemaphore(device, &info, null, &semaphore));
            self.completion = semaphore;
        }
        if (reuse and self.reuse == null) {
            const info: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
            var semaphore: vk.VkSemaphore = null;
            try checked(vk.vkCreateSemaphore(device, &info, null, &semaphore));
            self.reuse = semaphore;
        }
    }

    /// An import or submit refusal has not queued a wait. Destroy the
    /// unused temporary payload instead of accidentally importing twice.
    pub fn discardReuse(self: *Image, device: vk.VkDevice) void {
        if (self.reuse != null) vk.vkDestroySemaphore(device, self.reuse, null);
        self.reuse = null;
    }

    /// Retire an unpublished write after its producer fence. The caller
    /// attests that no commit or other foreign use can reference this write.
    pub fn cancel(self: *Image, device: vk.VkDevice) void {
        std.debug.assert(self.phase != .idle and self.phase != .published);
        // Even an ambiguous FD extraction cannot leave a payload that
        // will be accidentally signalled again. The fence is retired.
        if (self.completion != null) vk.vkDestroySemaphore(device, self.completion, null);
        self.completion = null;
        self.phase = .idle;
    }

    /// A published write needs its exact release; a locally cancelled
    /// write needs none. Unpublished live writes are never reusable.
    pub fn checkRelease(self: *const Image, id: owner.ExportId, release: ?owner.ExportRelease) Error!void {
        switch (self.phase) {
            .idle => if (release != null) return error.StaleExport,
            .published => {
                const receipt = release orelse return error.ExportReleaseRequired;
                if (!std.meta.eql(receipt.write.image, id) or self.serial != receipt.write.serial) return error.StaleExport;
                if (receipt.fd < -1) return error.DescriptorFailure;
            },
            else => return error.ExportBusy,
        }
    }

    /// Refuse a retired or superseded write.
    pub fn checkWrite(self: *const Image, write: owner.ExportWrite) Error!void {
        if (self.phase == .idle or self.serial != write.serial) return error.StaleExport;
    }

    /// Duplicate the exact live DMA-BUF object; never mint another alias.
    pub fn memoryFd(self: *const Image) Error!i32 {
        if (self.memory_fd < 0) return error.DescriptorFailure;
        const fd = linux.fcntl(self.memory_fd, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(fd) != .SUCCESS) return error.DescriptorFailure;
        return @intCast(fd);
    }

    fn newMemoryFd(self: *const Image, device: vk.VkDevice) Error!i32 {
        // zig-audit: acknowledge ptr_cast
        // reason: Exact external memory fd function from the live device.
        const get: vk.PFN_vkGetMemoryFdKHR = @ptrCast(vk.vkGetDeviceProcAddr(device, "vkGetMemoryFdKHR"));
        const info: vk.VkMemoryGetFdInfoKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR, .memory = self.memory, .handleType = external };
        var fd: i32 = -1;
        try checked((get orelse return error.PresentationUnavailable)(device, &info, &fd));
        if (fd < 0) return error.DescriptorFailure;
        // zig-audit: acknowledge discard
        // reason: Linux close consumes this owned fd; retry could close a reused number.
        errdefer _ = linux.close(fd);
        try normalizeCloexec(fd);
        return fd;
    }

    /// Transfer one binary completion payload to an owned sync-file fd.
    pub fn completionFd(self: *Image, device: vk.VkDevice) Error!i32 {
        // zig-audit: acknowledge ptr_cast
        // reason: Exact enabled semaphore export entrypoint.
        const get: vk.PFN_vkGetSemaphoreFdKHR = @ptrCast(vk.vkGetDeviceProcAddr(device, "vkGetSemaphoreFdKHR"));
        const info: vk.VkSemaphoreGetFdInfoKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_GET_FD_INFO_KHR, .semaphore = self.completion, .handleType = sync_fd };
        var fd: i32 = -2;
        const result = (get orelse return error.PresentationUnavailable)(device, &info, &fd);
        if (result != vk.VK_SUCCESS) {
            // Allocation refusal leaves the original signal available.
            // Unclassified errors do not justify retrying extraction.
            if (result != vk.VK_ERROR_OUT_OF_HOST_MEMORY and result != vk.VK_ERROR_TOO_MANY_OBJECTS)
                self.phase = .consumed;
            if (result == vk.VK_ERROR_TOO_MANY_OBJECTS) return error.DescriptorFailure;
            try checked(result);
            return error.VulkanFailure;
        }
        // A successful extraction consumes the binary signal even if
        // descriptor normalization subsequently fails.
        self.phase = .consumed;
        if (fd < -1) return error.DescriptorFailure;
        if (fd >= 0) {
            errdefer {
                // zig-audit: acknowledge discard
                // reason: Linux close consumes this owned fd; retry could close a reused number.
                _ = linux.close(fd);
            }
            try normalizeCloexec(fd);
        }
        self.phase = .ready;
        return fd;
    }

    /// Import only a duplicate; successful Vulkan import owns that duplicate.
    pub fn importRelease(self: *const Image, device: vk.VkDevice, fd: i32) Error!void {
        try importSyncFile(device, self.reuse, fd);
    }

    /// Retiring a source image invalidates only recordings borrowing
    /// that exact handle. No pending submission is allowed by the owner.
    pub fn invalidateSource(self: *Image, source: vk.VkImage) void {
        if (self.recorded_source == source) self.recorded_source = null;
    }

    /// Record first-use and subsequent FOREIGN layout transitions
    /// separately. A successful repeat uses the executable command
    /// after its previous producer fence retired, without re-recording.
    pub fn prepareCopy(self: *Image, family: u32, source: vk.VkImage) Error!void {
        if (self.copy_command == null) return error.PresentationUnavailable;
        const used = self.serial != null;
        if (self.recorded_source == source and self.recorded_foreign == used) return;
        self.recorded_source = null;
        try checked(vk.vkResetCommandBuffer(self.copy_command, 0));
        const info: vk.VkCommandBufferBeginInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        };
        try checked(vk.vkBeginCommandBuffer(self.copy_command, &info));
        self.recordCopy(self.copy_command, family, source);
        try checked(vk.vkEndCommandBuffer(self.copy_command));
        self.recorded_source = source;
        self.recorded_foreign = used;
    }

    fn recordCopy(self: *const Image, command: vk.VkCommandBuffer, family: u32, source: vk.VkImage) void {
        const used = self.serial != null;
        var barrier: vk.VkImageMemoryBarrier = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .dstAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT,
            .oldLayout = if (used) vk.VK_IMAGE_LAYOUT_GENERAL else vk.VK_IMAGE_LAYOUT_UNDEFINED,
            .newLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
            .srcQueueFamilyIndex = if (used) vk.VK_QUEUE_FAMILY_FOREIGN_EXT else vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = if (used) family else vk.VK_QUEUE_FAMILY_IGNORED,
            .image = self.image,
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        vk.vkCmdPipelineBarrier(command, vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, &barrier);
        const copy: vk.VkImageCopy = .{
            .srcSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
            .dstSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
            .extent = .{ .width = self.info.extent.width, .height = self.info.extent.height, .depth = 1 },
        };
        vk.vkCmdCopyImage(command, source, vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, self.image, vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &copy);
        barrier.srcAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT;
        barrier.dstAccessMask = 0;
        barrier.oldLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        barrier.newLayout = vk.VK_IMAGE_LAYOUT_GENERAL;
        barrier.srcQueueFamilyIndex = family;
        barrier.dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_FOREIGN_EXT;
        vk.vkCmdPipelineBarrier(command, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, null, 0, null, 1, &barrier);
    }

    /// Record one exact borrowed destination write. Its imported backing
    /// already belongs to FOREIGN, even on the first local occurrence.
    /// Preserve the caller's pixels outside the admitted damage rectangles.
    pub fn prepareCaptureCopy(self: *Image, family: u32, source: vk.VkImage, regions: []const render.Rect) Error!void {
        std.debug.assert(self.role == .capture_destination and self.serial == null and self.copy_command != null);
        try checked(vk.vkResetCommandBuffer(self.copy_command, 0));
        const info: vk.VkCommandBufferBeginInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
        try checked(vk.vkBeginCommandBuffer(self.copy_command, &info));
        var barrier: vk.VkImageMemoryBarrier = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .dstAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT,
            .oldLayout = vk.VK_IMAGE_LAYOUT_GENERAL,
            .newLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
            .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_FOREIGN_EXT,
            .dstQueueFamilyIndex = family,
            .image = self.image,
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        vk.vkCmdPipelineBarrier(self.copy_command, vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, &barrier);
        for (regions) |rect| {
            const offset: vk.VkOffset3D = .{ .x = rect.x, .y = rect.y, .z = 0 };
            const copy: vk.VkImageCopy = .{
                .srcSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
                .srcOffset = offset,
                .dstSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
                .dstOffset = offset,
                .extent = .{ .width = rect.width, .height = rect.height, .depth = 1 },
            };
            vk.vkCmdCopyImage(self.copy_command, source, vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, self.image, vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &copy);
        }
        barrier.srcAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT;
        barrier.dstAccessMask = 0;
        barrier.oldLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        barrier.newLayout = vk.VK_IMAGE_LAYOUT_GENERAL;
        barrier.srcQueueFamilyIndex = family;
        barrier.dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_FOREIGN_EXT;
        vk.vkCmdPipelineBarrier(self.copy_command, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, null, 0, null, 1, &barrier);
        try checked(vk.vkEndCommandBuffer(self.copy_command));
    }

    /// Direct raster first-use/FOREIGN reacquisition. The clear pass
    /// discards previous pixels; no preserve or external image read.
    pub fn acquireRender(self: *const Image, command: vk.VkCommandBuffer, family: u32) void {
        std.debug.assert(self.framebuffer != null);
        if (self.role == .local_capture_source or self.serial == null) return;
        const barrier: vk.VkImageMemoryBarrier = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .dstAccessMask = vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT | vk.VK_ACCESS_INPUT_ATTACHMENT_READ_BIT,
            .oldLayout = vk.VK_IMAGE_LAYOUT_GENERAL,
            .newLayout = vk.VK_IMAGE_LAYOUT_GENERAL,
            .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_FOREIGN_EXT,
            .dstQueueFamilyIndex = family,
            .image = self.image,
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        vk.vkCmdPipelineBarrier(command, vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT | vk.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0, null, 0, null, 1, &barrier);
    }

    /// Release the directly rendered attachment to the foreign reader.
    pub fn releaseRender(self: *const Image, command: vk.VkCommandBuffer, family: u32) void {
        if (self.role == .local_capture_source) return;
        const barrier: vk.VkImageMemoryBarrier = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .srcAccessMask = vk.VK_ACCESS_MEMORY_WRITE_BIT,
            .oldLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
            .newLayout = vk.VK_IMAGE_LAYOUT_GENERAL,
            .srcQueueFamilyIndex = family,
            .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_FOREIGN_EXT,
            .image = self.image,
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        vk.vkCmdPipelineBarrier(command, vk.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, null, 0, null, 1, &barrier);
    }

    /// Only after producer and external ownership have retired.
    pub fn deinit(self: *Image, device: vk.VkDevice, pool: vk.VkCommandPool) void {
        if (self.copy_command != null) vk.vkFreeCommandBuffers(device, pool, 1, &self.copy_command);
        if (self.reuse != null) vk.vkDestroySemaphore(device, self.reuse, null);
        if (self.completion != null) vk.vkDestroySemaphore(device, self.completion, null);
        if (self.framebuffer != null) vk.vkDestroyFramebuffer(device, self.framebuffer, null);
        if (self.render_view != null) vk.vkDestroyImageView(device, self.render_view, null);
        if (self.image != null) vk.vkDestroyImage(device, self.image, null);
        if (self.memory != null) vk.vkFreeMemory(device, self.memory, null);
        if (self.memory_fd >= 0) {
            // zig-audit: acknowledge discard
            // reason: This is the owner's single retained backing descriptor.
            _ = linux.close(self.memory_fd);
        }
    }
};

/// Import a borrowed sync-file into an exact binary semaphore. Only
/// the duplicated descriptor transfers ownership on successful import.
pub fn importSyncFile(device: vk.VkDevice, semaphore: vk.VkSemaphore, fd: i32) Error!void {
    // zig-audit: acknowledge ptr_cast
    // reason: Exact enabled semaphore import entrypoint.
    const import: vk.PFN_vkImportSemaphoreFdKHR = @ptrCast(vk.vkGetDeviceProcAddr(device, "vkImportSemaphoreFdKHR"));
    const call = import orelse return error.PresentationUnavailable;
    const copy: i32 = if (fd == -1) -1 else blk: {
        const result = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(result) != .SUCCESS) return error.DescriptorFailure;
        break :blk @intCast(result);
    };
    errdefer if (copy >= 0) {
        // zig-audit: acknowledge discard
        // reason: Linux close consumes this owned fd; retry could close a reused number.
        _ = linux.close(copy);
    };
    const info: vk.VkImportSemaphoreFdInfoKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_IMPORT_SEMAPHORE_FD_INFO_KHR, .semaphore = semaphore, .flags = vk.VK_SEMAPHORE_IMPORT_TEMPORARY_BIT, .handleType = sync_fd, .fd = copy };
    try checked(call(device, &info));
}

fn normalizeCloexec(fd: i32) Error!void {
    const flags = linux.fcntl(fd, linux.F.GETFD, 0);
    if (linux.errno(flags) != .SUCCESS) return error.DescriptorFailure;
    if (flags & linux.FD_CLOEXEC == 0) {
        if (linux.errno(linux.fcntl(fd, linux.F.SETFD, flags | linux.FD_CLOEXEC)) != .SUCCESS) return error.DescriptorFailure;
        const actual = linux.fcntl(fd, linux.F.GETFD, 0);
        if (linux.errno(actual) != .SUCCESS or actual & linux.FD_CLOEXEC == 0) return error.DescriptorFailure;
    }
}

// Linux sync_file UAPI: query only the aggregate status, not a borrowed
// fence-array pointer. POLLIN alone also accepts ordinary readable files.
const SyncFileInfo = extern struct {
    name: [32]u8 = @splat(0),
    status: i32 = 0,
    flags: u32 = 0,
    num_fences: u32 = 0,
    pad: u32 = 0,
    fence_info: u64 = 0,
};

/// Verify the kernel sync-file descriptor and its non-error fence status.
pub fn syncFileReady(fd: i32) Error!bool {
    if (fd == -1) return true;
    if (fd < 0) return error.DescriptorFailure;
    var info: SyncFileInfo = .{};
    const rc = linux.ioctl(fd, linux.IOCTL.IOWR('>', 4, SyncFileInfo), @intFromPtr(&info));
    if (linux.errno(rc) != .SUCCESS or info.num_fences == 0) return error.DescriptorFailure;
    return switch (info.status) {
        0 => false,
        1 => true,
        else => error.DescriptorFailure,
    };
}

/// Verify a borrowed release sync-file without blocking.
pub fn requireSignaled(fd: i32) Error!void {
    if (!try syncFileReady(fd)) return error.ExportBusy;
}

test "sync file query has the Linux UAPI layout" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(SyncFileInfo));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(SyncFileInfo, "fence_info"));
}
