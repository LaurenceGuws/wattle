//! Vulkan allocation and reusable transfer ownership shared by both execution lanes.
const std = @import("std");
const vk = @import("vulkan_abi");
const render = @import("wattle_render");
const owner = @import("offscreen.zig");
const Error = owner.Error;
const checked = owner.checked;
const Device = @import("device.zig").Device;
const DmaBufLayout = render.dmabuf.DmaBufLayout;

/// Packed raster colour attachment format.
pub const format = vk.VK_FORMAT_B8G8R8A8_UNORM;
const image_usage: vk.VkImageUsageFlags = vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;

/// Map an admitted packed external format to its Vulkan image representation.
pub fn imageFormat(pixel_format: render.dmabuf.DmaBufFormat) vk.VkFormat {
    return switch (pixel_format) {
        .xrgb8888, .argb8888_premultiplied => vk.VK_FORMAT_B8G8R8A8_UNORM,
        .abgr8888_premultiplied => vk.VK_FORMAT_R8G8B8A8_UNORM,
    };
}

/// Internal target or texture allocation purpose.
pub const ImageKind = union(enum) {
    target: struct { composite: bool, sampled: bool },
    texture: render.PixelFormat,
};

/// Raster attachment access stages for exact ordered compositing.
pub const composite_stages: vk.VkPipelineStageFlags = vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT | vk.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
/// Raster attachment read/write access for exact ordered compositing.
pub const composite_access: vk.VkAccessFlags = vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT | vk.VK_ACCESS_INPUT_ATTACHMENT_READ_BIT;

// Shared allocation: sorted, disjoint live spans. Metadata is
// bounded by the exact texture registry capacity. Only idle image retirement
// returns a span; the shared Vulkan memory is owned by the stable State.
/// Fixed-capacity shared device-local texture arena.
pub const TextureMemory = struct {
    const Span = struct { offset: u64, bytes: u64 };
    memory: vk.VkDeviceMemory = null,
    memory_type: u32 = 0,
    capacity: u64 = 0,
    spans: []Span = &.{},
    count: usize = 0,

    /// Construct the allocation within the admitted budget.
    pub fn init(allocator: std.mem.Allocator, capacity: u64, textures: u32) std.mem.Allocator.Error!TextureMemory {
        if (capacity == 0) return .{};
        return .{ .capacity = capacity, .spans = try allocator.alloc(Span, textures) };
    }

    fn selectType(device: *const Device, allowed: u32) Error!u32 {
        // Normal sampled images cannot use protected or lazy allocations.
        var eligible = allowed;
        for (device.memory.memoryTypes[0..device.memory.memoryTypeCount], 0..) |memory, index| {
            if (memory.propertyFlags & (vk.VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT | vk.VK_MEMORY_PROPERTY_PROTECTED_BIT) != 0)
                eligible &= ~(@as(u32, 1) << @as(u5, @intCast(index)));
        }
        return device.memoryType(eligible, vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    }

    fn commit(self: *TextureMemory, device: *const Device, allowed: u32) Error!void {
        if (self.memory != null) return;
        std.debug.assert(self.count == 0 and self.capacity != 0);
        const memory_type = try selectType(device, allowed);
        const allocation: vk.VkMemoryAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = self.capacity,
            .memoryTypeIndex = memory_type,
        };
        var memory: vk.VkDeviceMemory = null;
        try checked(vk.vkAllocateMemory(device.logical, &allocation, null, &memory));
        self.memory = memory;
        self.memory_type = memory_type;
    }

    /// Release the empty shared arena.
    pub fn uncommit(self: *TextureMemory, device: vk.VkDevice) void {
        std.debug.assert(self.count == 0);
        if (self.memory != null) vk.vkFreeMemory(device, self.memory, null);
        self.memory = null;
        self.memory_type = 0;
    }

    /// Retire the owned allocation after its last use.
    pub fn deinit(self: *TextureMemory, allocator: std.mem.Allocator, device: vk.VkDevice) void {
        self.uncommit(device);
        allocator.free(self.spans);
    }

    fn reserve(self: *TextureMemory, requirements: vk.VkMemoryRequirements) Error!u64 {
        if (requirements.memoryTypeBits & (@as(u32, 1) << @as(u5, @intCast(self.memory_type))) == 0)
            return error.MemoryTypeUnavailable;
        if (self.count == self.spans.len or requirements.size == 0 or requirements.size > self.capacity)
            return error.MemoryBudget;
        const alignment = requirements.alignment;
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.VulkanFailure;
        var cursor: u64 = 0;
        for (0..self.count + 1) |i| {
            const end = if (i == self.count) self.capacity else self.spans[i].offset;
            const offset = (std.math.add(u64, cursor, alignment - 1) catch return error.MemoryBudget) & ~(alignment - 1);
            if (offset <= end and requirements.size <= end - offset) {
                std.mem.copyBackwards(Span, self.spans[i + 1 .. self.count + 1], self.spans[i..self.count]);
                self.spans[i] = .{ .offset = offset, .bytes = requirements.size };
                self.count += 1;
                return offset;
            }
            if (i < self.count) cursor = self.spans[i].offset + self.spans[i].bytes;
        }
        return error.MemoryBudget;
    }

    fn release(self: *TextureMemory, offset: u64, bytes: u64) void {
        for (self.spans[0..self.count], 0..) |span, i| {
            if (span.offset != offset or span.bytes != bytes) continue;
            std.mem.copyForwards(Span, self.spans[i .. self.count - 1], self.spans[i + 1 .. self.count]);
            self.count -= 1;
            return;
        }
        // zig-audit: acknowledge unreachable
        // reason: Every pooled image owns one exact live span.
        unreachable;
    }
};

/// Owned Vulkan image, memory and associated views.
pub const Image = struct {
    handle: vk.VkImage = null,
    memory: vk.VkDeviceMemory = null,
    view: vk.VkImageView = null,
    sampled_view: vk.VkImageView = null,
    framebuffer: vk.VkFramebuffer = null,
    bytes: u64 = 0,
    shared: ?*TextureMemory = null,
    offset: u64 = 0,

    /// Construct the allocation within the admitted budget.
    pub fn init(device: *const Device, extent: render.Extent, budget: u64, kind: ImageKind, compute: bool, shared: ?*TextureMemory) Error!Image {
        const target = kind == .target;
        const usage: vk.VkImageUsageFlags = switch (kind) {
            .target => |options| if (compute)
                @as(vk.VkImageUsageFlags, vk.VK_IMAGE_USAGE_STORAGE_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT) | (if (options.sampled) @as(vk.VkImageUsageFlags, vk.VK_IMAGE_USAGE_SAMPLED_BIT) else 0)
            else
                image_usage | (if (options.composite) @as(vk.VkImageUsageFlags, vk.VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT) else 0) | (if (options.sampled) @as(vk.VkImageUsageFlags, vk.VK_IMAGE_USAGE_SAMPLED_BIT) else 0),
            .texture => vk.VK_IMAGE_USAGE_SAMPLED_BIT | vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT,
        };
        const image_format: vk.VkFormat = switch (kind) {
            .target => if (compute) vk.VK_FORMAT_R8G8B8A8_UINT else format,
            .texture => |pixel_format| switch (pixel_format) {
                .xrgb8888, .rgba8, .argb8888_premultiplied => vk.VK_FORMAT_R8G8B8A8_UINT,
                .alpha8 => vk.VK_FORMAT_R8_UINT,
            },
        };
        var self: Image = .{};
        errdefer self.deinit(device.logical);
        var properties: vk.VkImageFormatProperties = undefined;
        const support = vk.vkGetPhysicalDeviceImageFormatProperties(
            device.physical,
            image_format,
            vk.VK_IMAGE_TYPE_2D,
            vk.VK_IMAGE_TILING_OPTIMAL,
            usage,
            0,
            &properties,
        );
        if (support == vk.VK_ERROR_FORMAT_NOT_SUPPORTED) return error.FormatUnavailable;
        try checked(support);
        if (extent.width > properties.maxExtent.width or extent.height > properties.maxExtent.height or
            (target and (extent.width > device.properties.limits.maxFramebufferWidth or extent.height > device.properties.limits.maxFramebufferHeight)))
            return error.InvalidExtent;
        const info: vk.VkImageCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .imageType = vk.VK_IMAGE_TYPE_2D,
            .format = image_format,
            .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
            .mipLevels = 1,
            .arrayLayers = 1,
            .samples = vk.VK_SAMPLE_COUNT_1_BIT,
            .tiling = vk.VK_IMAGE_TILING_OPTIMAL,
            .usage = usage,
            .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
            .initialLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
        };
        var image: vk.VkImage = null;
        try checked(vk.vkCreateImage(device.logical, &info, null, &image));
        self.handle = image;
        var requirements: vk.VkMemoryRequirements = undefined;
        var dedicated_requirements: vk.VkMemoryDedicatedRequirements = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS };
        if (shared != null) {
            const query: vk.VkImageMemoryRequirementsInfo2 = .{ .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_REQUIREMENTS_INFO_2, .image = self.handle };
            // zig-audit: acknowledge ptr_cast
            // reason: Exact Vulkan dedicated-requirements query chain.
            var result: vk.VkMemoryRequirements2 = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2, .pNext = @ptrCast(&dedicated_requirements) };
            vk.vkGetImageMemoryRequirements2(device.logical, &query, &result);
            requirements = result.memoryRequirements;
        } else vk.vkGetImageMemoryRequirements(device.logical, self.handle, &requirements);
        if (requirements.size > budget or requirements.size > properties.maxResourceSize) return error.MemoryBudget;
        self.bytes = requirements.size;
        if (shared) |arena| {
            if (dedicated_requirements.requiresDedicatedAllocation == vk.VK_TRUE) return error.DedicatedAllocationRequired;
            try arena.commit(device, requirements.memoryTypeBits);
            self.offset = try arena.reserve(requirements);
            self.shared = arena;
            self.memory = arena.memory;
        } else {
            const dedicated: vk.VkMemoryDedicatedAllocateInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
                .image = self.handle,
            };
            const allocation: vk.VkMemoryAllocateInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                // zig-audit: acknowledge ptr_cast
                // reason: Vulkan consumes the exact typed dedicated-allocation chain.
                .pNext = @ptrCast(&dedicated),
                .allocationSize = requirements.size,
                .memoryTypeIndex = try device.memoryType(requirements.memoryTypeBits, vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT),
            };
            var memory: vk.VkDeviceMemory = null;
            try checked(vk.vkAllocateMemory(device.logical, &allocation, null, &memory));
            self.memory = memory;
        }
        try checked(vk.vkBindImageMemory(device.logical, self.handle, self.memory, self.offset));

        const view_info: vk.VkImageViewCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = self.handle,
            .viewType = vk.VK_IMAGE_VIEW_TYPE_2D,
            .format = image_format,
            // Little-endian XRGB is stored as B,G,R,X. Use the
            // standard RGBA integer format with an exact component swizzle.
            .components = if (kind == .texture and (kind.texture == .xrgb8888 or kind.texture == .argb8888_premultiplied))
                .{ .r = vk.VK_COMPONENT_SWIZZLE_B, .g = vk.VK_COMPONENT_SWIZZLE_G, .b = vk.VK_COMPONENT_SWIZZLE_R, .a = if (kind.texture == .xrgb8888) vk.VK_COMPONENT_SWIZZLE_ONE else vk.VK_COMPONENT_SWIZZLE_IDENTITY }
            else
                .{},
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        var view: vk.VkImageView = null;
        try checked(vk.vkCreateImageView(device.logical, &view_info, null, &view));
        self.view = view;
        if (kind == .target and kind.target.sampled and compute) {
            const sampled_usage: vk.VkImageViewUsageCreateInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_USAGE_CREATE_INFO,
                .usage = vk.VK_IMAGE_USAGE_SAMPLED_BIT,
            };
            var sampled = view_info;
            // zig-audit: acknowledge ptr_cast
            // reason: Restrict the swizzled read view to sampled usage; the original storage view remains identity-mapped.
            sampled.pNext = @ptrCast(&sampled_usage);
            sampled.components = .{ .r = vk.VK_COMPONENT_SWIZZLE_B, .g = vk.VK_COMPONENT_SWIZZLE_G, .b = vk.VK_COMPONENT_SWIZZLE_R, .a = vk.VK_COMPONENT_SWIZZLE_ONE };
            var sampled_view: vk.VkImageView = null;
            try checked(vk.vkCreateImageView(device.logical, &sampled, null, &sampled_view));
            self.sampled_view = sampled_view;
        }
        return self;
    }

    /// Bind a duplicate of the borrowed external allocation.
    pub fn importDmaBuf(device: *const Device, source: DmaBufLayout, bytes: u64) Error!Image {
        const linux = std.os.linux;
        const external = vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
        const plane: vk.VkSubresourceLayout = .{ .offset = source.offset, .rowPitch = source.stride };
        const modifier: vk.VkImageDrmFormatModifierExplicitCreateInfoEXT = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
            .drmFormatModifier = source.modifier,
            .drmFormatModifierPlaneCount = 1,
            .pPlaneLayouts = &plane,
        };
        const external_info: vk.VkExternalMemoryImageCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
            .pNext = &modifier,
            .handleTypes = external,
        };
        const info: vk.VkImageCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .pNext = &external_info,
            .imageType = vk.VK_IMAGE_TYPE_2D,
            .format = imageFormat(source.format),
            .extent = .{ .width = source.extent.width, .height = source.extent.height, .depth = 1 },
            .mipLevels = 1,
            .arrayLayers = 1,
            .samples = vk.VK_SAMPLE_COUNT_1_BIT,
            .tiling = vk.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
            .usage = vk.VK_IMAGE_USAGE_SAMPLED_BIT,
            .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
            .initialLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
        };
        var self: Image = .{};
        errdefer self.deinit(device.logical);
        try checked(vk.vkCreateImage(device.logical, &info, null, &self.handle));
        var req: vk.VkMemoryRequirements = undefined;
        vk.vkGetImageMemoryRequirements(device.logical, self.handle, &req);
        if (req.size == 0 or req.size > bytes) return error.InvalidStorage;
        // zig-audit: acknowledge ptr_cast
        // reason: Resolve the exact enabled external-memory FD entrypoint.
        const get: vk.PFN_vkGetMemoryFdPropertiesKHR = @ptrCast(vk.vkGetDeviceProcAddr(device.logical, "vkGetMemoryFdPropertiesKHR"));
        var properties: vk.VkMemoryFdPropertiesKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR };
        const rc = (get orelse return error.PresentationUnavailable)(device.logical, external, source.memory_fd, &properties);
        if (rc == vk.VK_ERROR_INVALID_EXTERNAL_HANDLE) return error.DescriptorFailure;
        try checked(rc);
        const memory_type: u32 = for (device.memory.memoryTypes[0..device.memory.memoryTypeCount], 0..) |m, index| {
            if (req.memoryTypeBits & properties.memoryTypeBits & (@as(u32, 1) << @as(u5, @intCast(index))) != 0 and
                m.propertyFlags & (vk.VK_MEMORY_PROPERTY_PROTECTED_BIT | vk.VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT) == 0) break @intCast(index);
        } else return error.MemoryTypeUnavailable;
        const duplicated = linux.fcntl(source.memory_fd, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(duplicated) != .SUCCESS) return error.DescriptorFailure;
        const fd: i32 = @intCast(duplicated);
        var transferred = false;
        defer if (!transferred) {
            // zig-audit: acknowledge discard
            // reason: Import failure leaves the duplicate locally owned.
            _ = linux.close(fd);
        };
        const dedicated: vk.VkMemoryDedicatedAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO, .image = self.handle };
        const import_info: vk.VkImportMemoryFdInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,
            .pNext = &dedicated,
            .handleType = external,
            .fd = fd,
        };
        const allocation: vk.VkMemoryAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .pNext = &import_info,
            .allocationSize = bytes,
            .memoryTypeIndex = memory_type,
        };
        try checked(vk.vkAllocateMemory(device.logical, &allocation, null, &self.memory));
        transferred = true;
        self.bytes = bytes;
        try checked(vk.vkBindImageMemory(device.logical, self.handle, self.memory, 0));
        const view: vk.VkImageViewCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = self.handle,
            .viewType = vk.VK_IMAGE_VIEW_TYPE_2D,
            .format = imageFormat(source.format),
            .components = .{ .a = if (source.format == .xrgb8888) vk.VK_COMPONENT_SWIZZLE_ONE else vk.VK_COMPONENT_SWIZZLE_IDENTITY },
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        try checked(vk.vkCreateImageView(device.logical, &view, null, &self.view));
        return self;
    }

    /// Create the matching raster render pass.
    pub fn createPass(device: vk.VkDevice, composite: bool, preserve: bool) Error!vk.VkRenderPass {
        const attachment: vk.VkAttachmentDescription = .{
            .format = format,
            .samples = vk.VK_SAMPLE_COUNT_1_BIT,
            .loadOp = if (preserve) vk.VK_ATTACHMENT_LOAD_OP_LOAD else vk.VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = vk.VK_ATTACHMENT_STORE_OP_STORE,
            .stencilLoadOp = vk.VK_ATTACHMENT_LOAD_OP_DONT_CARE,
            .stencilStoreOp = vk.VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .initialLayout = if (preserve) vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL else vk.VK_IMAGE_LAYOUT_UNDEFINED,
            .finalLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        };
        const reference: vk.VkAttachmentReference = .{ .attachment = 0, .layout = if (composite) vk.VK_IMAGE_LAYOUT_GENERAL else vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
        const subpass: vk.VkSubpassDescription = .{
            .pipelineBindPoint = vk.VK_PIPELINE_BIND_POINT_GRAPHICS,
            .inputAttachmentCount = if (composite) 1 else 0,
            .pInputAttachments = if (composite) &reference else null,
            .colorAttachmentCount = 1,
            .pColorAttachments = &reference,
        };
        const dependencies = [_]vk.VkSubpassDependency{
            .{
                .srcSubpass = vk.VK_SUBPASS_EXTERNAL,
                .dstSubpass = 0,
                // The compatible clear and load passes share dependencies.
                // LOAD requires availability of the previous completed image.
                .srcStageMask = vk.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                .srcAccessMask = vk.VK_ACCESS_MEMORY_READ_BIT | vk.VK_ACCESS_MEMORY_WRITE_BIT,
                .dstStageMask = if (composite) composite_stages else vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dstAccessMask = (if (composite) composite_access else @as(vk.VkAccessFlags, vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT)) | vk.VK_ACCESS_COLOR_ATTACHMENT_READ_BIT,
            },
            .{
                .srcSubpass = 0,
                .dstSubpass = vk.VK_SUBPASS_EXTERNAL,
                .srcStageMask = if (composite) composite_stages else vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dstStageMask = vk.VK_PIPELINE_STAGE_TRANSFER_BIT,
                .srcAccessMask = if (composite) composite_access else vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
                .dstAccessMask = vk.VK_ACCESS_TRANSFER_READ_BIT,
            },
            .{
                .srcSubpass = 0,
                .dstSubpass = 0,
                .srcStageMask = composite_stages,
                .dstStageMask = composite_stages,
                .srcAccessMask = composite_access,
                .dstAccessMask = composite_access,
                .dependencyFlags = vk.VK_DEPENDENCY_BY_REGION_BIT,
            },
        };
        const info: vk.VkRenderPassCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
            .attachmentCount = 1,
            .pAttachments = &attachment,
            .subpassCount = 1,
            .pSubpasses = &subpass,
            .dependencyCount = if (composite) dependencies.len else dependencies.len - 1,
            .pDependencies = &dependencies,
        };
        var pass: vk.VkRenderPass = null;
        try checked(vk.vkCreateRenderPass(device, &info, null, &pass));
        return pass;
    }

    /// Bind this image view to its raster framebuffer.
    pub fn createFramebuffer(self: *Image, device: vk.VkDevice, extent: render.Extent, pass: vk.VkRenderPass) Error!void {
        const framebuffer_info: vk.VkFramebufferCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
            .renderPass = pass,
            .attachmentCount = 1,
            .pAttachments = &self.view,
            .width = extent.width,
            .height = extent.height,
            .layers = 1,
        };
        var framebuffer: vk.VkFramebuffer = null;
        try checked(vk.vkCreateFramebuffer(device, &framebuffer_info, null, &framebuffer));
        self.framebuffer = framebuffer;
    }

    /// Retire the owned allocation after its last use.
    pub fn deinit(self: *Image, device: vk.VkDevice) void {
        if (self.framebuffer != null) vk.vkDestroyFramebuffer(device, self.framebuffer, null);
        if (self.sampled_view != null) vk.vkDestroyImageView(device, self.sampled_view, null);
        if (self.view != null) vk.vkDestroyImageView(device, self.view, null);
        if (self.handle != null) vk.vkDestroyImage(device, self.handle, null);
        if (self.shared) |arena| {
            arena.release(self.offset, self.bytes);
        } else if (self.memory != null) vk.vkFreeMemory(device, self.memory, null);
    }
};

/// Owned coherent buffer reused across transfer and execution.
pub const Transfer = struct {
    capacity: u64 = 0,
    buffer: vk.VkBuffer = null,
    memory: vk.VkDeviceMemory = null,
    bytes: u64 = 0,
    memory_type_index: u32 = 0,

    // The shared coherent transfer is both CPU-written and CPU-read. Prefer
    // an eligible cached host mapping so readback does not crawl through
    // uncached/write-combined memory. Never relax host coherence or the
    // exact buffer requirements, and retain the original valid fallback.
    /// Select an eligible memory type for this allocation.
    pub fn selectType(device: *const Device, allowed: u32) Error!u32 {
        const coherent: vk.VkMemoryPropertyFlags = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        return device.memoryType(allowed, coherent | vk.VK_MEMORY_PROPERTY_HOST_CACHED_BIT) catch |err| switch (err) {
            error.MemoryTypeUnavailable => device.memoryType(allowed, coherent),
            else => err,
        };
    }

    /// Construct the allocation within the admitted budget.
    pub fn init(device: *const Device, payload_bytes: u64, budget: u64, mapped: bool) Error!Transfer {
        var self: Transfer = .{ .capacity = payload_bytes };
        errdefer self.deinit(device.logical);
        const info: vk.VkBufferCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
            .size = payload_bytes,
            .usage = @as(vk.VkBufferUsageFlags, vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT | vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT) | (if (mapped) @as(vk.VkBufferUsageFlags, vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT) else 0),
            .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
        };
        var buffer: vk.VkBuffer = null;
        try checked(vk.vkCreateBuffer(device.logical, &info, null, &buffer));
        self.buffer = buffer;
        var requirements: vk.VkMemoryRequirements = undefined;
        vk.vkGetBufferMemoryRequirements(device.logical, self.buffer, &requirements);
        if (requirements.size > budget) return error.MemoryBudget;
        self.bytes = requirements.size;
        self.memory_type_index = try selectType(device, requirements.memoryTypeBits);
        const dedicated: vk.VkMemoryDedicatedAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
            .buffer = self.buffer,
        };
        const allocation: vk.VkMemoryAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            // zig-audit: acknowledge ptr_cast
            // reason: Vulkan consumes the exact typed dedicated-allocation chain.
            .pNext = @ptrCast(&dedicated),
            .allocationSize = requirements.size,
            .memoryTypeIndex = self.memory_type_index,
        };
        var memory: vk.VkDeviceMemory = null;
        try checked(vk.vkAllocateMemory(device.logical, &allocation, null, &memory));
        self.memory = memory;
        try checked(vk.vkBindBufferMemory(device.logical, self.buffer, self.memory, 0));
        return self;
    }

    /// Retire the owned allocation after its last use.
    pub fn deinit(self: *Transfer, device: vk.VkDevice) void {
        if (self.buffer != null) vk.vkDestroyBuffer(device, self.buffer, null);
        if (self.memory != null) vk.vkFreeMemory(device, self.memory, null);
    }
};

test "shared texture memory exact first fit against byte occupancy" {
    const capacity = 97;
    var spans: [8]TextureMemory.Span = undefined;
    var arena: TextureMemory = .{ .capacity = capacity, .spans = &spans, .memory_type = 1 };
    var occupied: [capacity]bool = @splat(false);
    var random = std.Random.DefaultPrng.init(0x73bc0e11);
    const rng = random.random();
    for (0..4096) |_| {
        if (arena.count != 0 and rng.boolean()) {
            const index = rng.uintLessThan(usize, arena.count);
            const span = arena.spans[index];
            arena.release(span.offset, span.bytes);
            @memset(occupied[@intCast(span.offset)..@intCast(span.offset + span.bytes)], false);
        } else {
            const bytes = rng.intRangeAtMost(usize, 1, 23);
            const alignment = @as(usize, 1) << rng.uintLessThan(u3, 5);
            var expected: ?usize = null;
            if (arena.count < spans.len) {
                for (0..capacity - bytes + 1) |offset| {
                    if (offset % alignment != 0) continue;
                    if (std.mem.indexOfScalar(bool, occupied[offset..][0..bytes], true) == null) {
                        expected = offset;
                        break;
                    }
                }
            }
            const requirement: vk.VkMemoryRequirements = .{ .size = bytes, .alignment = alignment, .memoryTypeBits = 2 };
            if (expected) |offset| {
                try std.testing.expectEqual(@as(u64, offset), try arena.reserve(requirement));
                @memset(occupied[offset..][0..bytes], true);
            } else {
                const before_count = arena.count;
                var before: [8]TextureMemory.Span = undefined;
                @memcpy(before[0..before_count], arena.spans[0..before_count]);
                try std.testing.expectError(error.MemoryBudget, arena.reserve(requirement));
                try std.testing.expectEqual(before_count, arena.count);
                try std.testing.expectEqualSlices(TextureMemory.Span, before[0..before_count], arena.spans[0..arena.count]);
            }
        }
        var reconstructed: [capacity]bool = @splat(false);
        var end: u64 = 0;
        for (arena.spans[0..arena.count]) |span| {
            try std.testing.expect(span.offset >= end);
            end = span.offset + span.bytes;
            try std.testing.expect(end <= capacity);
            @memset(reconstructed[@intCast(span.offset)..@intCast(end)], true);
        }
        try std.testing.expectEqualSlices(bool, &occupied, &reconstructed);
    }
    try std.testing.expectError(error.MemoryTypeUnavailable, arena.reserve(.{ .size = 1, .alignment = 1, .memoryTypeBits = 1 }));
    while (arena.count != 0) {
        const span = arena.spans[0];
        arena.release(span.offset, span.bytes);
    }
    try std.testing.expectEqual(@as(u64, 0), try arena.reserve(.{ .size = capacity, .alignment = 1, .memoryTypeBits = 2 }));
    arena.release(0, capacity);
    try std.testing.expectEqual(@as(usize, 0), arena.count);
}

test "arena memory type is constrained by actual image requirements" {
    var device: Device = .{};
    device.memory = std.mem.zeroes(vk.VkPhysicalDeviceMemoryProperties);
    device.memory.memoryTypeCount = 5;
    device.memory.memoryTypes[0].propertyFlags = vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    device.memory.memoryTypes[1].propertyFlags = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
    device.memory.memoryTypes[2].propertyFlags = vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | vk.VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT;
    device.memory.memoryTypes[3].propertyFlags = vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | vk.VK_MEMORY_PROPERTY_PROTECTED_BIT;
    device.memory.memoryTypes[4].propertyFlags = vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    try std.testing.expectEqual(@as(u32, 4), try TextureMemory.selectType(&device, 0b11110));
    try std.testing.expectEqual(@as(u32, 0), try TextureMemory.selectType(&device, 0b11111));
    try std.testing.expectError(error.MemoryTypeUnavailable, TextureMemory.selectType(&device, 0b01110));
    try std.testing.expectError(error.MemoryTypeUnavailable, TextureMemory.selectType(&device, 0));
}

test "shared transfer prefers eligible coherent cached host mappings with coherent fallback" {
    var device: Device = .{};
    device.memory = std.mem.zeroes(vk.VkPhysicalDeviceMemoryProperties);
    device.memory.memoryTypeCount = 6;
    const coherent: vk.VkMemoryPropertyFlags = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const cached = vk.VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
    device.memory.memoryTypes[0].propertyFlags = coherent;
    device.memory.memoryTypes[1].propertyFlags = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | cached;
    device.memory.memoryTypes[2].propertyFlags = vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT | cached;
    device.memory.memoryTypes[3].propertyFlags = coherent | cached;
    device.memory.memoryTypes[4].propertyFlags = vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    device.memory.memoryTypes[5].propertyFlags = coherent | cached | vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    try std.testing.expectEqual(@as(u32, 3), try Transfer.selectType(&device, 0b111111));
    try std.testing.expectEqual(@as(u32, 5), try Transfer.selectType(&device, 0b110111));
    try std.testing.expectEqual(@as(u32, 0), try Transfer.selectType(&device, 0b010111));
    try std.testing.expectError(error.MemoryTypeUnavailable, Transfer.selectType(&device, 0b010110));
    try std.testing.expectError(error.MemoryTypeUnavailable, Transfer.selectType(&device, 0));
    // General device-local/host selection remains unchanged.
    try std.testing.expectEqual(@as(u32, 0), try device.memoryType(0b111111, coherent));
}
