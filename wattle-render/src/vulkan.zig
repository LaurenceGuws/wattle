//! Bounded, synchronous offscreen GPU image ownership. Opaque physical
//! clear/fill only. Readback is explicit; no display or CPU drawing fallback.
const std = @import("std");
const render = @import("wattle_render");
const vk = @import("vulkan_abi");

const format = vk.VK_FORMAT_B8G8R8A8_UNORM;
const image_usage = vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
const timeout_ns = 5 * std.time.ns_per_s;
const max_devices = 16;
const max_queues = 64;
const max_fills = 4096;

/// Admission, ownership and GPU operation failures.
pub const Error = render.Error || std.mem.Allocator.Error || error{
    DeviceUnavailable,
    QueueUnavailable,
    FormatUnavailable,
    MemoryTypeUnavailable,
    MemoryBudget,
    CommandBudget,
    VulkanFailure,
    DeviceLost,
    DeviceMemoryExhausted,
    HostMemoryExhausted,
    GpuTimeout,
    GpuBusy,
    ImageUnavailable,
    BackendFailed,
};

/// Fixed image extent, actual allocation budget and bounded fill list.
/// Allocation budget covers the image and transfer buffer, not driver overhead.
pub const Options = struct {
    extent: render.Extent,
    max_allocation_bytes: u64,
    max_fills: usize,
    device_index: u32 = 0,
};

/// Opaque solid fill in physical target coordinates, clipped to the image.
pub const Fill = struct {
    rect: render.Rect,
    color: render.Rgb,
};

/// Selected device identity and actual Vulkan allocation sizes.
pub const Info = struct {
    name: [vk.VK_MAX_PHYSICAL_DEVICE_NAME_SIZE]u8,
    vendor_id: u32,
    device_id: u32,
    api_version: u32,
    queue_family: u32,
    image_bytes: u64,
    readback_bytes: u64,
};

fn checked(result: vk.VkResult) Error!void {
    switch (result) {
        vk.VK_SUCCESS => {},
        vk.VK_ERROR_DEVICE_LOST => return error.DeviceLost,
        vk.VK_ERROR_OUT_OF_DEVICE_MEMORY => return error.DeviceMemoryExhausted,
        vk.VK_ERROR_OUT_OF_HOST_MEMORY => return error.HostMemoryExhausted,
        vk.VK_TIMEOUT => return error.GpuTimeout,
        else => {
            std.log.err("Vulkan result {d}", .{result});
            return error.VulkanFailure;
        },
    }
}

const Device = struct {
    instance: vk.VkInstance = null,
    physical: vk.VkPhysicalDevice = null,
    logical: vk.VkDevice = null,
    queue: vk.VkQueue = null,
    family: u32 = 0,
    properties: vk.VkPhysicalDeviceProperties = undefined,
    memory: vk.VkPhysicalDeviceMemoryProperties = undefined,

    fn init(index: u32) Error!Device {
        var self: Device = .{};
        errdefer self.deinit();
        const app: vk.VkApplicationInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_APPLICATION_INFO,
            .pApplicationName = "wattle",
            .apiVersion = vk.VK_API_VERSION_1_1,
        };
        const instance_info: vk.VkInstanceCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
            .pApplicationInfo = &app,
        };
        var instance: vk.VkInstance = null;
        try checked(vk.vkCreateInstance(&instance_info, null, &instance));
        self.instance = instance;
        var devices: [max_devices]vk.VkPhysicalDevice = undefined;
        var count: u32 = devices.len;
        const result = vk.vkEnumeratePhysicalDevices(self.instance, &count, &devices);
        if (result == vk.VK_INCOMPLETE) return error.DeviceUnavailable;
        try checked(result);
        if (index >= count) return error.DeviceUnavailable;
        self.physical = devices[index];
        vk.vkGetPhysicalDeviceProperties(self.physical, &self.properties);
        if (self.properties.apiVersion < vk.VK_API_VERSION_1_1) return error.DeviceUnavailable;
        vk.vkGetPhysicalDeviceMemoryProperties(self.physical, &self.memory);

        var queue_count: u32 = 0;
        vk.vkGetPhysicalDeviceQueueFamilyProperties(self.physical, &queue_count, null);
        if (queue_count == 0 or queue_count > max_queues) return error.QueueUnavailable;
        var queues: [max_queues]vk.VkQueueFamilyProperties = undefined;
        vk.vkGetPhysicalDeviceQueueFamilyProperties(self.physical, &queue_count, &queues);
        self.family = for (queues[0..queue_count], 0..) |queue, family| {
            if (queue.queueCount > 0 and queue.queueFlags & vk.VK_QUEUE_GRAPHICS_BIT != 0)
                break @intCast(family);
        } else return error.QueueUnavailable;
        const priority: f32 = 1;
        const queue_info: vk.VkDeviceQueueCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .queueFamilyIndex = self.family,
            .queueCount = 1,
            .pQueuePriorities = &priority,
        };
        const info: vk.VkDeviceCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            .queueCreateInfoCount = 1,
            .pQueueCreateInfos = &queue_info,
        };
        var logical: vk.VkDevice = null;
        try checked(vk.vkCreateDevice(self.physical, &info, null, &logical));
        self.logical = logical;
        vk.vkGetDeviceQueue(self.logical, self.family, 0, &self.queue);
        if (self.queue == null) return error.QueueUnavailable;
        return self;
    }

    fn deinit(self: *Device) void {
        if (self.logical != null) vk.vkDestroyDevice(self.logical, null);
        if (self.instance != null) vk.vkDestroyInstance(self.instance, null);
    }

    fn memoryType(self: *const Device, allowed: u32, required: vk.VkMemoryPropertyFlags) Error!u32 {
        for (self.memory.memoryTypes[0..self.memory.memoryTypeCount], 0..) |memory, index| {
            const bit = @as(u32, 1) << @as(u5, @intCast(index));
            if (allowed & bit != 0 and memory.propertyFlags & required == required)
                return @intCast(index);
        }
        return error.MemoryTypeUnavailable;
    }
};

const Image = struct {
    handle: vk.VkImage = null,
    memory: vk.VkDeviceMemory = null,
    view: vk.VkImageView = null,
    pass: vk.VkRenderPass = null,
    framebuffer: vk.VkFramebuffer = null,
    bytes: u64 = 0,

    fn init(device: *const Device, extent: render.Extent, budget: u64) Error!Image {
        var self: Image = .{};
        errdefer self.deinit(device.logical);
        var properties: vk.VkImageFormatProperties = undefined;
        const support = vk.vkGetPhysicalDeviceImageFormatProperties(
            device.physical,
            format,
            vk.VK_IMAGE_TYPE_2D,
            vk.VK_IMAGE_TILING_OPTIMAL,
            image_usage,
            0,
            &properties,
        );
        if (support == vk.VK_ERROR_FORMAT_NOT_SUPPORTED) return error.FormatUnavailable;
        try checked(support);
        if (extent.width > properties.maxExtent.width or extent.height > properties.maxExtent.height or
            extent.width > device.properties.limits.maxFramebufferWidth or extent.height > device.properties.limits.maxFramebufferHeight)
            return error.InvalidExtent;
        const info: vk.VkImageCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .imageType = vk.VK_IMAGE_TYPE_2D,
            .format = format,
            .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
            .mipLevels = 1,
            .arrayLayers = 1,
            .samples = vk.VK_SAMPLE_COUNT_1_BIT,
            .tiling = vk.VK_IMAGE_TILING_OPTIMAL,
            .usage = image_usage,
            .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
            .initialLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
        };
        var image: vk.VkImage = null;
        try checked(vk.vkCreateImage(device.logical, &info, null, &image));
        self.handle = image;
        var requirements: vk.VkMemoryRequirements = undefined;
        vk.vkGetImageMemoryRequirements(device.logical, self.handle, &requirements);
        if (requirements.size > budget or requirements.size > properties.maxResourceSize) return error.MemoryBudget;
        self.bytes = requirements.size;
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
        try checked(vk.vkBindImageMemory(device.logical, self.handle, self.memory, 0));

        const view_info: vk.VkImageViewCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = self.handle,
            .viewType = vk.VK_IMAGE_VIEW_TYPE_2D,
            .format = format,
            .subresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 },
        };
        var view: vk.VkImageView = null;
        try checked(vk.vkCreateImageView(device.logical, &view_info, null, &view));
        self.view = view;
        try self.createPass(device.logical, extent);
        return self;
    }

    fn createPass(self: *Image, device: vk.VkDevice, extent: render.Extent) Error!void {
        const attachment: vk.VkAttachmentDescription = .{
            .format = format,
            .samples = vk.VK_SAMPLE_COUNT_1_BIT,
            .loadOp = vk.VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = vk.VK_ATTACHMENT_STORE_OP_STORE,
            .stencilLoadOp = vk.VK_ATTACHMENT_LOAD_OP_DONT_CARE,
            .stencilStoreOp = vk.VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .initialLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
            .finalLayout = vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        };
        const reference: vk.VkAttachmentReference = .{ .attachment = 0, .layout = vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
        const subpass: vk.VkSubpassDescription = .{
            .pipelineBindPoint = vk.VK_PIPELINE_BIND_POINT_GRAPHICS,
            .colorAttachmentCount = 1,
            .pColorAttachments = &reference,
        };
        const dependencies = [_]vk.VkSubpassDependency{
            .{
                .srcSubpass = vk.VK_SUBPASS_EXTERNAL,
                .dstSubpass = 0,
                .srcStageMask = vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                .dstStageMask = vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dstAccessMask = vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
            },
            .{
                .srcSubpass = 0,
                .dstSubpass = vk.VK_SUBPASS_EXTERNAL,
                .srcStageMask = vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dstStageMask = vk.VK_PIPELINE_STAGE_TRANSFER_BIT,
                .srcAccessMask = vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
                .dstAccessMask = vk.VK_ACCESS_TRANSFER_READ_BIT,
            },
        };
        const info: vk.VkRenderPassCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
            .attachmentCount = 1,
            .pAttachments = &attachment,
            .subpassCount = 1,
            .pSubpasses = &subpass,
            .dependencyCount = dependencies.len,
            .pDependencies = &dependencies,
        };
        var pass: vk.VkRenderPass = null;
        try checked(vk.vkCreateRenderPass(device, &info, null, &pass));
        self.pass = pass;
        const framebuffer_info: vk.VkFramebufferCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
            .renderPass = self.pass,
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

    fn deinit(self: *Image, device: vk.VkDevice) void {
        if (self.framebuffer != null) vk.vkDestroyFramebuffer(device, self.framebuffer, null);
        if (self.pass != null) vk.vkDestroyRenderPass(device, self.pass, null);
        if (self.view != null) vk.vkDestroyImageView(device, self.view, null);
        if (self.handle != null) vk.vkDestroyImage(device, self.handle, null);
        if (self.memory != null) vk.vkFreeMemory(device, self.memory, null);
    }
};

const Readback = struct {
    buffer: vk.VkBuffer = null,
    memory: vk.VkDeviceMemory = null,
    bytes: u64 = 0,

    fn init(device: *const Device, payload_bytes: u64, budget: u64) Error!Readback {
        var self: Readback = .{};
        errdefer self.deinit(device.logical);
        const info: vk.VkBufferCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
            .size = payload_bytes,
            .usage = vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT,
            .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
        };
        var buffer: vk.VkBuffer = null;
        try checked(vk.vkCreateBuffer(device.logical, &info, null, &buffer));
        self.buffer = buffer;
        var requirements: vk.VkMemoryRequirements = undefined;
        vk.vkGetBufferMemoryRequirements(device.logical, self.buffer, &requirements);
        if (requirements.size > budget) return error.MemoryBudget;
        self.bytes = requirements.size;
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
            .memoryTypeIndex = try device.memoryType(requirements.memoryTypeBits, vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT),
        };
        var memory: vk.VkDeviceMemory = null;
        try checked(vk.vkAllocateMemory(device.logical, &allocation, null, &memory));
        self.memory = memory;
        try checked(vk.vkBindBufferMemory(device.logical, self.buffer, self.memory, 0));
        return self;
    }

    fn deinit(self: *Readback, device: vk.VkDevice) void {
        if (self.buffer != null) vk.vkDestroyBuffer(device, self.buffer, null);
        if (self.memory != null) vk.vkFreeMemory(device, self.memory, null);
    }
};

const Pending = enum { none, draw, readback };

const State = struct {
    allocator: std.mem.Allocator,
    options: Options,
    payload_bytes: usize,
    device: Device,
    image: Image = .{},
    readback: Readback = .{},
    pool: vk.VkCommandPool = null,
    command: vk.VkCommandBuffer = null,
    fence: vk.VkFence = null,
    pending: Pending = .none,
    ready: bool = false,
    failed: bool = false,

    fn deinit(self: *State) void {
        std.debug.assert(self.pending == .none);
        const device = self.device.logical;
        if (self.fence != null) vk.vkDestroyFence(device, self.fence, null);
        if (self.pool != null) vk.vkDestroyCommandPool(device, self.pool, null);
        self.readback.deinit(device);
        self.image.deinit(device);
        self.device.deinit();
        self.allocator.destroy(self);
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

    fn submit(self: *State, kind: Pending) Error!void {
        std.debug.assert(self.pending == .none and kind != .none);
        {
            errdefer self.failed = true;
            try checked(vk.vkEndCommandBuffer(self.command));
            try checked(vk.vkResetFences(self.device.logical, 1, &self.fence));
            const info: vk.VkSubmitInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO,
                .commandBufferCount = 1,
                .pCommandBuffers = &self.command,
            };
            try checked(vk.vkQueueSubmit(self.device.queue, 1, &info, self.fence));
        }
        self.pending = kind;
        try self.wait();
    }

    fn wait(self: *State) Error!void {
        if (self.pending == .none) return;
        const result = vk.vkWaitForFences(self.device.logical, 1, &self.fence, vk.VK_TRUE, timeout_ns);
        if (result == vk.VK_ERROR_DEVICE_LOST) {
            self.failed = true;
            self.ready = false;
            self.pending = .none;
        }
        try checked(result);
        if (self.pending == .draw) self.ready = true;
        self.pending = .none;
    }
};

fn clearColor(color: render.Rgb) vk.VkClearValue {
    return .{ .color = .{ .float32 = .{
        @as(f32, @floatFromInt(color.red)) / 255,
        @as(f32, @floatFromInt(color.green)) / 255,
        @as(f32, @floatFromInt(color.blue)) / 255,
        0,
    } } };
}

fn clipped(rect: render.Rect, extent: render.Extent) ?vk.VkRect2D {
    const left = @max(rect.x, 0);
    const top = @max(rect.y, 0);
    const right = @min(@as(i64, rect.x) + rect.width, extent.width);
    const bottom = @min(@as(i64, rect.y) + rect.height, extent.height);
    if (right <= left or bottom <= top) return null;
    return .{
        .offset = .{ .x = left, .y = top },
        .extent = .{ .width = @intCast(right - left), .height = @intCast(bottom - top) },
    };
}

/// Own one offscreen image and explicit transfer buffer. Caller serializes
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
        if (@import("builtin").cpu.arch.endian() != .little) return error.BackendUnavailable;
        const extent = options.extent;
        if (extent.width == 0 or extent.height == 0 or extent.width > std.math.maxInt(i32) or extent.height > std.math.maxInt(i32))
            return error.InvalidExtent;
        const pixels = std.math.mul(usize, extent.width, extent.height) catch return error.ArithmeticOverflow;
        const bytes = std.math.mul(usize, pixels, 4) catch return error.ArithmeticOverflow;
        if (bytes > options.max_allocation_bytes / 2) return error.MemoryBudget;
        if (options.max_fills > max_fills) return error.CommandBudget;

        const impl = blk: {
            const allocation = try allocator.create(State);
            errdefer allocator.destroy(allocation);
            allocation.* = .{ .allocator = allocator, .options = options, .payload_bytes = bytes, .device = try Device.init(options.device_index) };
            break :blk allocation;
        };
        errdefer impl.deinit();
        impl.image = try Image.init(&impl.device, extent, options.max_allocation_bytes);
        impl.readback = try Readback.init(&impl.device, bytes, options.max_allocation_bytes - impl.image.bytes);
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
        // zig-audit: acknowledge ptr_cast
        // reason: Hide the stable allocation from callers.
        return @ptrCast(impl);
    }

    /// Destroy only after the exact fence retires. On timeout the owner
    /// remains live and the caller can retry. Device loss permits retirement.
    pub fn deinit(self: *Offscreen) Error!void {
        const impl = self.state();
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
            .api_version = impl.device.properties.apiVersion,
            .queue_family = impl.device.family,
            .image_bytes = impl.image.bytes,
            .readback_bytes = impl.readback.bytes,
        };
    }

    /// Retry retirement of a previously timed-out submission.
    pub fn wait(self: *Offscreen) Error!void {
        try self.state().wait();
    }

    /// Draw on the GPU, without CPU pixel storage or implicit readback.
    /// Validate the entire fill list before recording; wait for its fence.
    pub fn draw(self: *Offscreen, background: render.Rgb, fills: []const Fill) Error!void {
        const impl = self.state();
        if (fills.len > impl.options.max_fills) return error.CommandBudget;
        for (fills) |fill| try fill.rect.validate();
        try impl.begin();
        impl.ready = false;
        const extent = impl.options.extent;
        const clear = clearColor(background);
        const begin: vk.VkRenderPassBeginInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
            .renderPass = impl.image.pass,
            .framebuffer = impl.image.framebuffer,
            .renderArea = .{ .extent = .{ .width = extent.width, .height = extent.height } },
            .clearValueCount = 1,
            .pClearValues = &clear,
        };
        vk.vkCmdBeginRenderPass(impl.command, &begin, vk.VK_SUBPASS_CONTENTS_INLINE);
        for (fills) |fill| {
            const rect = clipped(fill.rect, extent) orelse continue;
            const attachment: vk.VkClearAttachment = .{
                .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT,
                .colorAttachment = 0,
                .clearValue = clearColor(fill.color),
            };
            const area: vk.VkClearRect = .{ .rect = rect, .layerCount = 1 };
            vk.vkCmdClearAttachments(impl.command, 1, &attachment, 1, &area);
        }
        vk.vkCmdEndRenderPass(impl.command);
        try impl.submit(.draw);
    }

    /// Explicit diagnostic GPU-to-host transfer, preserving target padding.
    /// Caller bytes change only after successful transfer completion and map.
    pub fn readback(self: *Offscreen, target: render.Target) Error!void {
        const impl = self.state();
        try target.validate();
        const extent = impl.options.extent;
        if (target.width_px != extent.width or target.height_px != extent.height) return error.InvalidExtent;
        if (impl.failed) return error.BackendFailed;
        if (impl.pending != .none) return error.GpuBusy;
        if (!impl.ready) return error.ImageUnavailable;
        try impl.begin();
        const copy: vk.VkBufferImageCopy = .{
            .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
            .imageExtent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
        };
        vk.vkCmdCopyImageToBuffer(impl.command, impl.image.handle, vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, impl.readback.buffer, 1, &copy);
        const barrier: vk.VkBufferMemoryBarrier = .{
            .sType = vk.VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER,
            .srcAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT,
            .dstAccessMask = vk.VK_ACCESS_HOST_READ_BIT,
            .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .buffer = impl.readback.buffer,
            .size = impl.payload_bytes,
        };
        vk.vkCmdPipelineBarrier(impl.command, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, vk.VK_PIPELINE_STAGE_HOST_BIT, 0, 0, null, 1, &barrier, 0, null);
        try impl.submit(.readback);
        // zig-audit: acknowledge anyopaque
        // reason: Vulkan returns the host-visible allocation through its void** ABI.
        var mapped: ?*anyopaque = null;
        checked(vk.vkMapMemory(impl.device.logical, impl.readback.memory, 0, impl.payload_bytes, 0, &mapped)) catch |err| {
            if (err == error.DeviceLost) impl.failed = true;
            return err;
        };
        defer vk.vkUnmapMemory(impl.device.logical, impl.readback.memory);
        // zig-audit: acknowledge ptr_cast
        // reason: The mapped coherent range is exactly payload_bytes readable bytes.
        const source: [*]const u8 = @ptrCast(mapped orelse return error.VulkanFailure);
        const row_bytes = @as(usize, extent.width) * 4;
        for (0..extent.height) |row| {
            @memcpy(target.pixels[row * target.stride_bytes ..][0..row_bytes], source[row * row_bytes ..][0..row_bytes]);
        }
    }
};
