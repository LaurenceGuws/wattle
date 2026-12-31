//! Vulkan instance, physical device, logical device and queue ownership.
const vk = @import("vulkan_abi");
const render = @import("wattle_render");
const owner = @import("offscreen.zig");
const export_image = @import("export_image.zig");
const Error = owner.Error;
const checked = owner.checked;
const WaylandSurface = owner.WaylandSurface;
const DmaBufDevice = render.dmabuf.DmaBufDevice;
const DmaBufOptions = render.dmabuf.DmaBufOptions;
const wsi_enabled = @import("executor_selection").wsi_enabled;
const dmabuf_enabled = @import("executor_selection").dmabuf_enabled;

const max_devices = 16;
const max_queues = 64;

/// Own one instance, selected physical device, logical device and queue.
pub const Device = struct {
    instance: vk.VkInstance = null,
    // Constructor rollback owns this until the initial Wsi adopts it.
    seed_surface: if (wsi_enabled) vk.VkSurfaceKHR else void = if (wsi_enabled) null else {},
    presentation_capable: bool = false,
    export_device: if (dmabuf_enabled) ?DmaBufDevice else void = if (dmabuf_enabled) null else {},
    physical: vk.VkPhysicalDevice = null,
    logical: vk.VkDevice = null,
    queue: vk.VkQueue = null,
    family: u32 = 0,
    properties: vk.VkPhysicalDeviceProperties = undefined,
    memory: vk.VkPhysicalDeviceMemoryProperties = undefined,

    /// Admit the exact device and required execution capabilities.
    pub fn init(index: u32, compute: bool, wayland: ?WaylandSurface, dmabuf: ?DmaBufOptions) Error!Device {
        var self: Device = .{};
        if (!wsi_enabled and wayland != null) return error.PresentationUnavailable;
        if (dmabuf != null and (!dmabuf_enabled or wayland != null)) return error.PresentationUnavailable;
        errdefer self.deinit();
        const app: vk.VkApplicationInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_APPLICATION_INFO,
            .pApplicationName = "wattle",
            .apiVersion = if (compute or dmabuf != null) vk.VK_API_VERSION_1_2 else vk.VK_API_VERSION_1_1,
        };
        const instance_extensions = if (wsi_enabled) [_][*c]const u8{
            vk.VK_KHR_SURFACE_EXTENSION_NAME,
            vk.VK_KHR_WAYLAND_SURFACE_EXTENSION_NAME,
            vk.VK_KHR_GET_SURFACE_CAPABILITIES_2_EXTENSION_NAME,
            vk.VK_KHR_SURFACE_MAINTENANCE_1_EXTENSION_NAME,
        } else [_][*c]const u8{};
        const instance_info: vk.VkInstanceCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
            .pApplicationInfo = &app,
            .enabledExtensionCount = if (wayland != null) instance_extensions.len else 0,
            .ppEnabledExtensionNames = if (wayland != null) &instance_extensions else null,
        };
        var instance: vk.VkInstance = null;
        try checked(vk.vkCreateInstance(&instance_info, null, &instance));
        self.instance = instance;
        if (wsi_enabled) if (wayland) |handles| {
            self.seed_surface = try self.createSurface(handles);
        };
        var devices: [max_devices]vk.VkPhysicalDevice = undefined;
        var count: u32 = devices.len;
        const result = vk.vkEnumeratePhysicalDevices(self.instance, &count, &devices);
        if (result == vk.VK_INCOMPLETE) return error.DeviceUnavailable;
        try checked(result);
        if (dmabuf_enabled and dmabuf != null) {
            const requested = dmabuf.?;
            for (devices[0..count]) |candidate| {
                const identity = try export_image.deviceIdentity(candidate) orelse continue;
                if (identity.render != render.dmabuf.deviceNumber(requested.render_major, requested.render_minor)) continue;
                if (self.physical != null) return error.DeviceUnavailable;
                self.physical = candidate;
                self.export_device = identity;
            }
            if (self.physical == null) return error.DeviceUnavailable;
            try export_image.admitDevice(self.physical);
        } else {
            if (index >= count) return error.DeviceUnavailable;
            self.physical = devices[index];
        }
        vk.vkGetPhysicalDeviceProperties(self.physical, &self.properties);
        if (self.properties.apiVersion < (if (compute or dmabuf != null) vk.VK_API_VERSION_1_2 else vk.VK_API_VERSION_1_1)) return error.DeviceUnavailable;
        vk.vkGetPhysicalDeviceMemoryProperties(self.physical, &self.memory);

        var queue_count: u32 = 0;
        vk.vkGetPhysicalDeviceQueueFamilyProperties(self.physical, &queue_count, null);
        if (queue_count == 0 or queue_count > max_queues) return error.QueueUnavailable;
        var queues: [max_queues]vk.VkQueueFamilyProperties = undefined;
        vk.vkGetPhysicalDeviceQueueFamilyProperties(self.physical, &queue_count, &queues);
        self.family = for (queues[0..queue_count], 0..) |queue, family| {
            if (queue.queueCount == 0 or queue.queueFlags & vk.VK_QUEUE_GRAPHICS_BIT == 0 or (compute and queue.queueFlags & vk.VK_QUEUE_COMPUTE_BIT == 0)) continue;
            if (wsi_enabled) if (wayland) |handles| {
                const index_: u32 = @intCast(family);
                var support: vk.VkBool32 = vk.VK_FALSE;
                try checked(vk.vkGetPhysicalDeviceSurfaceSupportKHR(self.physical, index_, self.seed_surface, &support));
                if (support != vk.VK_TRUE or vk.vkGetPhysicalDeviceWaylandPresentationSupportKHR(self.physical, index_, handles.display) != vk.VK_TRUE) continue;
            };
            break @intCast(family);
        } else return error.QueueUnavailable;
        const priority: f32 = 1;
        const queue_info: vk.VkDeviceQueueCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .queueFamilyIndex = self.family,
            .queueCount = 1,
            .pQueuePriorities = &priority,
        };
        var maintenance: vk.VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SWAPCHAIN_MAINTENANCE_1_FEATURES_KHR,
        };
        if (wayland != null) {
            // zig-audit: acknowledge ptr_cast
            // reason: Query the exact standardized present-fence feature.
            var query: vk.VkPhysicalDeviceFeatures2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = @ptrCast(&maintenance) };
            vk.vkGetPhysicalDeviceFeatures2(self.physical, &query);
            if (maintenance.swapchainMaintenance1 != vk.VK_TRUE) return error.PresentationUnavailable;
        }
        var enabled12: vk.VkPhysicalDeviceVulkan12Features = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
            .shaderSampledImageArrayNonUniformIndexing = vk.VK_TRUE,
            .descriptorBindingPartiallyBound = vk.VK_TRUE,
            // zig-audit: acknowledge ptr_cast
            // reason: Preserve the exact compute feature chain plus explicit WSI.
            .pNext = if (wayland != null) @ptrCast(&maintenance) else null,
        };
        const enabled: vk.VkPhysicalDeviceFeatures = .{ .shaderInt64 = vk.VK_TRUE };
        if (compute) {
            var supported12: vk.VkPhysicalDeviceVulkan12Features = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES };
            // zig-audit: acknowledge ptr_cast
            // reason: Exact Vulkan feature query chain.
            var supported: vk.VkPhysicalDeviceFeatures2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = @ptrCast(&supported12) };
            vk.vkGetPhysicalDeviceFeatures2(self.physical, &supported);
            if (supported.features.shaderInt64 != vk.VK_TRUE or
                supported12.shaderSampledImageArrayNonUniformIndexing != vk.VK_TRUE or
                supported12.descriptorBindingPartiallyBound != vk.VK_TRUE) return error.DeviceUnavailable;
        }
        const device_extensions = [_][*c]const u8{ vk.VK_KHR_SWAPCHAIN_EXTENSION_NAME, vk.VK_KHR_SWAPCHAIN_MAINTENANCE_1_EXTENSION_NAME };
        const export_extensions = export_image.extensions;
        var info: vk.VkDeviceCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            .queueCreateInfoCount = 1,
            .pQueueCreateInfos = &queue_info,
            .pEnabledFeatures = if (compute) &enabled else null,
            .enabledExtensionCount = if (wayland != null) device_extensions.len else if (dmabuf != null) export_extensions.len else 0,
            .ppEnabledExtensionNames = if (wayland != null) &device_extensions else if (dmabuf != null) &export_extensions else null,
        };
        if (compute) {
            // zig-audit: acknowledge ptr_cast
            // reason: Exact Vulkan compute feature enable chain.
            info.pNext = @ptrCast(&enabled12);
        } else if (wayland != null) {
            // zig-audit: acknowledge ptr_cast
            // reason: Exact Vulkan swapchain-maintenance feature enable chain.
            info.pNext = @ptrCast(&maintenance);
        }
        var logical: vk.VkDevice = null;
        try checked(vk.vkCreateDevice(self.physical, &info, null, &logical));
        self.logical = logical;
        vk.vkGetDeviceQueue(self.logical, self.family, 0, &self.queue);
        if (self.queue == null) return error.QueueUnavailable;
        self.presentation_capable = wayland != null;
        return self;
    }

    /// Create one surface from the caller's explicit Wayland handles.
    pub fn createSurface(self: *const Device, handles: WaylandSurface) Error!vk.VkSurfaceKHR {
        if (comptime !wsi_enabled) return error.PresentationUnavailable;
        const info: vk.VkWaylandSurfaceCreateInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR,
            .display = handles.display,
            .surface = handles.surface,
        };
        var surface: vk.VkSurfaceKHR = null;
        try checked(vk.vkCreateWaylandSurfaceKHR(self.instance, &info, null, &surface));
        return surface;
    }

    /// Verify the selected queue accepts this exact surface.
    pub fn admitSurface(self: *const Device, handles: WaylandSurface, surface: vk.VkSurfaceKHR) Error!void {
        if (comptime !wsi_enabled) return error.PresentationUnavailable;
        var support: vk.VkBool32 = vk.VK_FALSE;
        try checked(vk.vkGetPhysicalDeviceSurfaceSupportKHR(self.physical, self.family, surface, &support));
        if (support != vk.VK_TRUE or vk.vkGetPhysicalDeviceWaylandPresentationSupportKHR(self.physical, self.family, handles.display) != vk.VK_TRUE)
            return error.QueueUnavailable;
    }

    /// Destroy the owned Vulkan handles after all borrowers retire.
    pub fn deinit(self: *Device) void {
        if (self.logical != null) vk.vkDestroyDevice(self.logical, null);
        if (wsi_enabled) if (self.seed_surface != null) vk.vkDestroySurfaceKHR(self.instance, self.seed_surface, null);
        if (self.instance != null) vk.vkDestroyInstance(self.instance, null);
    }

    /// Select an eligible memory type containing all required properties.
    pub fn memoryType(self: *const Device, allowed: u32, required: vk.VkMemoryPropertyFlags) Error!u32 {
        for (self.memory.memoryTypes[0..self.memory.memoryTypeCount], 0..) |memory, index| {
            const bit = @as(u32, 1) << @as(u5, @intCast(index));
            if (allowed & bit != 0 and memory.propertyFlags & required == required)
                return @intCast(index);
        }
        return error.MemoryTypeUnavailable;
    }
};
