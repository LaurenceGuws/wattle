//! Vulkan compute pipeline and CPU preparation of bounded tile work.
const std = @import("std");
const vk = @import("vulkan_abi");
const render = @import("wattle_render");
const owner = @import("offscreen.zig");
const Error = owner.Error;
const checked = owner.checked;
const Options = owner.Options;
const Device = @import("device.zig").Device;
const Transfer = @import("allocation.zig").Transfer;
const draw_records = @import("commands.zig");
const Prepared = draw_records.Prepared;
const MappedAxes = draw_records.MappedAxes;
const Load = draw_records.Load;
const shader = @import("shader.zig");

// Private compute executor. One device-local storage image; all
// work, coordinates and CSR tile links share the coherent transfer buffer.
/// Compute pipeline and cached bounded tile work.
pub const Tiles = struct {
    const side = 16;
    const local_width = side / 2;
    /// Maximum representable sampled image slots.
    pub const image_slots = 512;
    const max_links = 1024 * 1024;
    const plain_words = 16;
    const rounded_words = 20;
    const CentreKey = struct { logical: f64, physical: f64 };
    work: []u32 = &.{},
    upload: []u8 = &.{},
    centres: []f64 = &.{},
    centre_keys: [2]?CentreKey = @splat(null),
    sampled_images: u32 = 0,
    record_words: usize = plain_words,
    sampler: vk.VkSampler = null,
    set_layout: vk.VkDescriptorSetLayout = null,
    pool: vk.VkDescriptorPool = null,
    set: vk.VkDescriptorSet = null,
    layout: vk.VkPipelineLayout = null,
    pipeline: vk.VkPipeline = null,
    rounded_pipeline: vk.VkPipeline = null,
    export_pipeline: vk.VkPipeline = null,

    /// Exact compute shader push constants.
    pub const Push = extern struct {
        width: u32,
        height: u32,
        columns: u32,
        coordinates: u32,
        headers: u32,
        links: u32,
        background: u32,
        preserve: u32,
        active_tiles: u32,
        active_count: u32,
    };

    /// Used work words and their admitted dispatch constants.
    pub const Work = struct { push: Push, used_words: usize };

    /// Compute the exact tile grid.
    pub fn grid(size: render.Extent) render.Extent {
        return .{ .width = (size.width + side - 1) / side, .height = (size.height + side - 1) / side };
    }

    /// Check the selected device's dispatch limits.
    pub fn validateExtent(device: *const Device, size: render.Extent) Error!void {
        const cells = grid(size);
        const limits = device.properties.limits;
        if (cells.width > limits.maxComputeWorkGroupCount[0] or cells.height > limits.maxComputeWorkGroupCount[1]) return error.InvalidExtent;
    }

    /// Calculate the admitted tile and coordinate capacity.
    pub fn workBytes(options: Options, size: render.Extent) usize {
        const cells = grid(size);
        const reserved = grid(options.reserve_tile_extent orelse size);
        const count = @max(@as(usize, cells.width) * cells.height, @as(usize, reserved.width) * reserved.height);
        const words: usize = if (options.rounded_geometry) rounded_words else plain_words;
        return 4 * (@as(usize, options.mapping_coordinates) + options.max_commands * words +
            count * 3 + @min(max_links, count *| options.max_commands));
    }

    /// Construct the compute descriptor and pipeline owner.
    pub fn init(allocator: std.mem.Allocator, device: *const Device, image: vk.VkImageView, transfer: Transfer, words: usize, upload_bytes: usize, sampled_images: u32, rounded_geometry: bool) Error!Tiles {
        std.debug.assert(sampled_images > 0);
        std.debug.assert(sampled_images <= image_slots);
        const limits = device.properties.limits;
        if (limits.maxPerStageDescriptorSamplers < sampled_images or limits.maxPerStageDescriptorSampledImages < sampled_images or
            limits.maxDescriptorSetSamplers < sampled_images or limits.maxDescriptorSetSampledImages < sampled_images or
            limits.maxPerStageResources < sampled_images + 2 or limits.maxComputeWorkGroupInvocations < local_width * side or
            limits.maxComputeWorkGroupSize[0] < local_width or limits.maxComputeWorkGroupSize[1] < side or
            transfer.capacity > limits.maxStorageBufferRange) return error.DeviceUnavailable;
        const logical = device.logical;
        var self: Tiles = .{ .sampled_images = sampled_images, .record_words = if (rounded_geometry) rounded_words else plain_words };
        errdefer self.deinit(allocator, logical);
        self.work = try allocator.alloc(u32, words);
        if (upload_bytes != 0) self.upload = try allocator.alloc(u8, upload_bytes);
        const sampler_info: vk.VkSamplerCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
            .magFilter = vk.VK_FILTER_NEAREST,
            .minFilter = vk.VK_FILTER_NEAREST,
            .mipmapMode = vk.VK_SAMPLER_MIPMAP_MODE_NEAREST,
            .addressModeU = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeV = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeW = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .borderColor = vk.VK_BORDER_COLOR_INT_TRANSPARENT_BLACK,
        };
        try checked(vk.vkCreateSampler(logical, &sampler_info, null, &self.sampler));
        const bindings = [_]vk.VkDescriptorSetLayoutBinding{
            .{ .binding = 0, .descriptorType = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = sampled_images, .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT },
            .{ .binding = 1, .descriptorType = vk.VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, .descriptorCount = 1, .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT },
            .{ .binding = 2, .descriptorType = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1, .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT },
        };
        const flags = [_]vk.VkDescriptorBindingFlags{ vk.VK_DESCRIPTOR_BINDING_PARTIALLY_BOUND_BIT, 0, 0 };
        const binding_info: vk.VkDescriptorSetLayoutBindingFlagsCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO,
            .bindingCount = flags.len,
            .pBindingFlags = &flags,
        };
        const set_info: vk.VkDescriptorSetLayoutCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            // zig-audit: acknowledge ptr_cast
            // reason: Vulkan consumes the exact binding flags chain.
            .pNext = @ptrCast(&binding_info),
            .bindingCount = bindings.len,
            .pBindings = &bindings,
        };
        try checked(vk.vkCreateDescriptorSetLayout(logical, &set_info, null, &self.set_layout));
        const sizes = [_]vk.VkDescriptorPoolSize{
            .{ .type = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = sampled_images },
            .{ .type = vk.VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, .descriptorCount = 1 },
            .{ .type = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1 },
        };
        const pool_info: vk.VkDescriptorPoolCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
            .maxSets = 1,
            .poolSizeCount = sizes.len,
            .pPoolSizes = &sizes,
        };
        try checked(vk.vkCreateDescriptorPool(logical, &pool_info, null, &self.pool));
        const allocation: vk.VkDescriptorSetAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
            .descriptorPool = self.pool,
            .descriptorSetCount = 1,
            .pSetLayouts = &self.set_layout,
        };
        try checked(vk.vkAllocateDescriptorSets(logical, &allocation, &self.set));
        const range: vk.VkPushConstantRange = .{ .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT, .size = @sizeOf(Push) };
        const layout_info: vk.VkPipelineLayoutCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
            .setLayoutCount = 1,
            .pSetLayouts = &self.set_layout,
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = &range,
        };
        try checked(vk.vkCreatePipelineLayout(logical, &layout_info, null, &self.layout));
        self.pipeline = try self.createPipeline(logical, @embedFile("tile.comp.spv"));
        if (rounded_geometry) self.rounded_pipeline = try self.createPipeline(logical, @embedFile("tile-rounded.comp.spv"));
        self.bindTarget(logical, image, transfer);
        return self;
    }

    /// Specialize a compute shader to the admitted image count and record size.
    pub fn createPipeline(self: *const Tiles, device: vk.VkDevice, comptime bytes: []const u8) Error!vk.VkPipeline {
        const module = try shader.create(device, bytes);
        defer vk.vkDestroyShaderModule(device, module, null);
        const entries = [_]vk.VkSpecializationMapEntry{
            .{ .constantID = 0, .offset = 0, .size = @sizeOf(u32) },
            .{ .constantID = 1, .offset = @sizeOf(u32), .size = @sizeOf(u32) },
        };
        const values = [_]u32{ self.sampled_images, @intCast(self.record_words) };
        const specialization: vk.VkSpecializationInfo = .{ .mapEntryCount = entries.len, .pMapEntries = &entries, .dataSize = @sizeOf(@TypeOf(values)), .pData = &values };
        const info: vk.VkComputePipelineCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, .stage = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_COMPUTE_BIT, .module = module, .pName = "main", .pSpecializationInfo = &specialization }, .layout = self.layout, .basePipelineIndex = -1 };
        var pipeline: vk.VkPipeline = null;
        checked(vk.vkCreateComputePipelines(device, null, 1, &info, null, &pipeline)) catch |err| {
            if (pipeline != null) vk.vkDestroyPipeline(device, pipeline, null);
            return err;
        };
        return pipeline;
    }

    /// Bind the selected target and shared transfer buffer.
    pub fn bindTarget(self: *const Tiles, device: vk.VkDevice, image: vk.VkImageView, transfer: Transfer) void {
        const target: vk.VkDescriptorImageInfo = .{ .imageView = image, .imageLayout = vk.VK_IMAGE_LAYOUT_GENERAL };
        const buffer: vk.VkDescriptorBufferInfo = .{ .buffer = transfer.buffer, .range = transfer.capacity };
        const writes = [_]vk.VkWriteDescriptorSet{
            .{ .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = self.set, .dstBinding = 1, .descriptorCount = 1, .descriptorType = vk.VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, .pImageInfo = &target },
            .{ .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = self.set, .dstBinding = 2, .descriptorCount = 1, .descriptorType = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &buffer },
        };
        vk.vkUpdateDescriptorSets(device, writes.len, &writes, 0, null);
    }

    /// Bind one admitted sampled image slot.
    pub fn bindTexture(self: *const Tiles, device: vk.VkDevice, slot: u32, view: vk.VkImageView) void {
        std.debug.assert(slot < self.sampled_images);
        const source: vk.VkDescriptorImageInfo = .{ .sampler = self.sampler, .imageView = view, .imageLayout = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL };
        const write: vk.VkWriteDescriptorSet = .{
            .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = self.set,
            .dstBinding = 0,
            .dstArrayElement = slot,
            .descriptorCount = 1,
            .descriptorType = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .pImageInfo = &source,
        };
        vk.vkUpdateDescriptorSets(device, 1, &write, 0, null);
    }

    /// Retire compute pipelines and bounded host work.
    pub fn deinit(self: *Tiles, allocator: std.mem.Allocator, device: vk.VkDevice) void {
        allocator.free(self.upload);
        allocator.free(self.centres);
        allocator.free(self.work);
        if (self.pipeline != null) vk.vkDestroyPipeline(device, self.pipeline, null);
        if (self.export_pipeline != null) vk.vkDestroyPipeline(device, self.export_pipeline, null);
        if (self.rounded_pipeline != null) vk.vkDestroyPipeline(device, self.rounded_pipeline, null);
        if (self.layout != null) vk.vkDestroyPipelineLayout(device, self.layout, null);
        if (self.pool != null) vk.vkDestroyDescriptorPool(device, self.pool, null);
        if (self.set_layout != null) vk.vkDestroyDescriptorSetLayout(device, self.set_layout, null);
        if (self.sampler != null) vk.vkDestroySampler(device, self.sampler, null);
    }

    fn writeAxis(self: *Tiles, lane: usize, axis: render.sampling_mapping.Axis, start: u32, output: []u32) void {
        const count: usize = @intFromFloat(axis.physical_extent);
        std.debug.assert(lane < 2 and count <= 4096 and start + output.len <= count);
        const key: CentreKey = .{ .logical = axis.logical_extent, .physical = axis.physical_extent };
        const centres = self.centres[lane * 4096 ..][0..count];
        if (self.centre_keys[lane] == null or !std.meta.eql(self.centre_keys[lane].?, key)) {
            axis.writeCentres(0, centres);
            self.centre_keys[lane] = key;
        }
        axis.writeCoordinatesFromCentres(centres[start..][0..output.len], output);
    }

    // Encode into cached storage at admission. The command prefix is
    // followed by the exact coordinate table, tile headers and links.
    /// Encode an admitted operation into the cached work prefix.
    pub inline fn encode(self: *Tiles, index: usize, op: Prepared) void {
        const record = self.work[index * self.record_words ..][0..self.record_words];
        const rect = switch (op) {
            inline else => |value| value.rect,
        };
        record[0..4].* = .{ @intCast(rect.x), @intCast(rect.y), rect.width, rect.height };
        switch (op) {
            .fill => |fill| {
                @memset(record[4..], 0);
                record[4] = std.math.maxInt(u32);
                record[6] = fill.color.word();
            },
            .rounded => |shape| {
                std.debug.assert(self.record_words == rounded_words);
                record[4..8].* = .{ std.math.maxInt(u32) - 1, shape.mapping.opacity, shape.mapping.tint, shape.mapping.linear_filter };
                record[8..12].* = @bitCast(shape.mapping.source);
                record[12..16].* = @bitCast(shape.mapping.destination);
                record[16..20].* = @splat(0);
            },
            .sample => |sample| {
                const m = sample.mapping;
                record[4..8].* = .{ sample.slot, m.linear_filter | (m.source_format << 2) | (m.opacity << 8), m.tint, m.clip_radius };
                record[8..12].* = @bitCast(m.source);
                record[12..16].* = @bitCast(m.destination);
                if (self.record_words == rounded_words) {
                    record[16..20].* = @bitCast(m.clip_bounds);
                } else std.debug.assert(m.clip_radius == 0);
            },
            // zig-audit: acknowledge unreachable
            // reason: Group admission is restricted to the raster executor.
            .group => unreachable,
        }
    }

    /// Build admitted tile links and exact mapped axes without touching GPU work.
    pub fn prepare(self: *Tiles, size: render.Extent, capacity: usize, command_count: usize, coordinate_count: u32, mapped_axes: []const MappedAxes, load: Load) Error!Work {
        const cells = grid(size);
        const count: usize = @as(usize, cells.width) * cells.height;
        const coordinate_start = command_count * self.record_words;
        const header_start = coordinate_start + coordinate_count;
        const link_start = header_start + count * 2;
        std.debug.assert(link_start <= capacity);
        const words = self.work;
        std.debug.assert(words.len >= capacity);
        {
            const headers = words[header_start..link_start];
            @memset(headers, 0);
            var total: usize = 0;
            var axis_index: usize = 0;
            for (0..command_count) |index| {
                const record = words[index * self.record_words ..][0..self.record_words];
                const x, const y, const width, const height = record[0..4].*;
                const left = x / side;
                const right = (x + width - 1) / side;
                const top = y / side;
                const bottom = (y + height - 1) / side;
                const entries = @as(usize, right - left + 1) * (bottom - top + 1);
                if (entries > max_links - total or entries > capacity - link_start - count - total) return error.CommandBudget;
                total += entries;
                for (top..bottom + 1) |row| {
                    for (left..right + 1) |col| headers[(row * cells.width + col) * 2 + 1] += 1;
                }
                if (record[4] < image_slots and record[5] & 2 != 0) {
                    const axes = mapped_axes[axis_index];
                    axis_index += 1;
                    const start = coordinate_start + record[15];
                    self.writeAxis(0, axes.mapping.horizontal, axes.x, words[start..][0..width]);
                    self.writeAxis(1, axes.mapping.vertical, axes.y, words[start + width ..][0..height]);
                }
            }
            std.debug.assert(axis_index == mapped_axes.len);
            // In preserve mode the CSR headers also identify exactly the
            // tiles needing execution. Build a compact ordered dispatch
            // list in the same bounded host/GPU work allocation.
            const tile_start = link_start + total;
            var tile_count: u32 = 0;
            var offset: u32 = 0;
            for (0..count) |tile| {
                if (load == .preserve and headers[tile * 2 + 1] != 0) {
                    words[tile_start + tile_count] = @intCast(tile);
                    tile_count += 1;
                }
                headers[tile * 2] = offset;
                offset += headers[tile * 2 + 1];
                headers[tile * 2 + 1] = 0;
            }
            std.debug.assert(offset == total);
            const links = words[link_start..][0..total];
            for (0..command_count) |index| {
                const x, const y, const width, const height = words[index * self.record_words ..][0..4].*;
                for (y / side..(y + height - 1) / side + 1) |row| {
                    for (x / side..(x + width - 1) / side + 1) |col| {
                        const tile = (row * cells.width + col) * 2;
                        links[headers[tile] + headers[tile + 1]] = @intCast(index);
                        headers[tile + 1] += 1;
                    }
                }
            }
            return .{
                .push = .{
                    .width = size.width,
                    .height = size.height,
                    .columns = cells.width,
                    .coordinates = @intCast(coordinate_start),
                    .headers = @intCast(header_start),
                    .links = @intCast(link_start),
                    .background = switch (load) {
                        .clear => |background| background.word(),
                        .preserve => 0,
                    },
                    .preserve = @intFromBool(load == .preserve),
                    .active_tiles = @intCast(tile_start),
                    .active_count = tile_count,
                },
                .used_words = tile_start + tile_count,
            };
        }
    }
};
