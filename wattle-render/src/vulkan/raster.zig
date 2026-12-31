//! Vulkan raster execution over admitted commands and caller-owned Vulkan resources.
const std = @import("std");
const vk = @import("vulkan_abi");
const render = @import("wattle_render");
const owner = @import("offscreen.zig");
const Error = owner.Error;
const checked = owner.checked;
const Options = owner.Options;
const Resource = owner.Resource;
const draw_records = @import("commands.zig");
const Mapping = draw_records.Mapping;
const opaque_mapping_bytes = draw_records.opaque_mapping_bytes;
const Prepared = draw_records.Prepared;
const gpu_allocations = @import("allocation.zig");
const composite_stages = gpu_allocations.composite_stages;
const composite_access = gpu_allocations.composite_access;
const shader = @import("shader.zig");
const dmabuf_enabled = @import("executor_selection").dmabuf_enabled;

/// Convert exact logical RGB to Vulkan clear values for the target format.
pub fn clearColor(color: render.Rgb, alpha: bool) vk.VkClearValue {
    return .{ .color = .{ .float32 = .{
        @as(f32, @floatFromInt(color.red)) / 255,
        @as(f32, @floatFromInt(color.green)) / 255,
        @as(f32, @floatFromInt(color.blue)) / 255,
        if (alpha) 1 else 0,
    } } };
}

/// Raster pipelines, descriptor sets and ordered draw recording.
pub const Raster = struct {
    sampler: vk.VkSampler = null,
    set_layout: vk.VkDescriptorSetLayout = null,
    frame_layout: vk.VkDescriptorSetLayout = null,
    frame_set: vk.VkDescriptorSet = null,
    group_frame_set: vk.VkDescriptorSet = null,
    group_source_set: vk.VkDescriptorSet = null,
    pool: vk.VkDescriptorPool = null,
    layout: vk.VkPipelineLayout = null,
    pipelines: PipelineSet = .{},
    alpha_pipelines: ?PipelineSet = null,

    const PipelineSet = struct {
        sample: vk.VkPipeline = null,
        foreign: vk.VkPipeline = null,
        rounded: vk.VkPipeline = null,

        /// Retire the raster pipelines and descriptors.
        pub fn deinit(self: PipelineSet, device: vk.VkDevice) void {
            if (self.sample != null) vk.vkDestroyPipeline(device, self.sample, null);
            if (self.foreign != null) vk.vkDestroyPipeline(device, self.foreign, null);
            if (self.rounded != null) vk.vkDestroyPipeline(device, self.rounded, null);
        }
    };

    /// Create the pipelines and bounded descriptor owner.
    pub fn init(device: vk.VkDevice, pass: vk.VkRenderPass, count: u32, composite: bool, mapped: bool, rounded_geometry: bool, imports: bool, group_view: vk.VkImageView) Error!Raster {
        var self: Raster = .{};
        errdefer self.deinit(device);
        const groups: u32 = @intFromBool(group_view != null);
        std.debug.assert(groups == 0 or composite);
        const source_count = count + groups;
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
        var sampler: vk.VkSampler = null;
        try checked(vk.vkCreateSampler(device, &sampler_info, null, &sampler));
        self.sampler = sampler;
        const source_binding: vk.VkDescriptorSetLayoutBinding = .{
            .binding = 0,
            .descriptorType = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .descriptorCount = 1,
            .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
        };
        const source_info: vk.VkDescriptorSetLayoutCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .bindingCount = 1,
            .pBindings = &source_binding,
        };
        var set_layout: vk.VkDescriptorSetLayout = null;
        try checked(vk.vkCreateDescriptorSetLayout(device, &source_info, null, &set_layout));
        self.set_layout = set_layout;
        const shared = composite or mapped;
        if (shared) {
            var frame_bindings = [_]vk.VkDescriptorSetLayoutBinding{
                .{ .binding = 1, .descriptorType = vk.VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT, .descriptorCount = 1, .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT },
                .{ .binding = 2, .descriptorType = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1, .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT },
            };
            if (!composite) frame_bindings[0] = frame_bindings[1];
            const frame_info: vk.VkDescriptorSetLayoutCreateInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
                .bindingCount = @as(u32, @intFromBool(composite)) + @as(u32, @intFromBool(mapped)),
                .pBindings = &frame_bindings,
            };
            var frame_layout: vk.VkDescriptorSetLayout = null;
            try checked(vk.vkCreateDescriptorSetLayout(device, &frame_info, null, &frame_layout));
            self.frame_layout = frame_layout;
        }
        var sizes = [_]vk.VkDescriptorPoolSize{
            .{ .type = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = source_count },
            .{ .type = vk.VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT, .descriptorCount = 1 + groups },
            .{ .type = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1 + groups },
        };
        if (mapped and !composite) sizes[1] = sizes[2];
        const pool_info: vk.VkDescriptorPoolCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
            .flags = vk.VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT,
            .maxSets = source_count + @as(u32, @intFromBool(shared)) + groups,
            .poolSizeCount = @as(u32, @intFromBool(source_count != 0)) + @as(u32, @intFromBool(composite)) + @as(u32, @intFromBool(mapped)),
            .pPoolSizes = if (source_count != 0) &sizes else &sizes[1],
        };
        var pool: vk.VkDescriptorPool = null;
        try checked(vk.vkCreateDescriptorPool(device, &pool_info, null, &pool));
        self.pool = pool;
        if (shared) {
            const allocation: vk.VkDescriptorSetAllocateInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
                .descriptorPool = pool,
                .descriptorSetCount = 1,
                .pSetLayouts = &self.frame_layout,
            };
            var set: vk.VkDescriptorSet = null;
            try checked(vk.vkAllocateDescriptorSets(device, &allocation, &set));
            self.frame_set = set;
            if (groups != 0) try checked(vk.vkAllocateDescriptorSets(device, &allocation, &self.group_frame_set));
        }
        const range: vk.VkPushConstantRange = .{
            .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
            .offset = 0,
            .size = if (composite) @sizeOf(Mapping) else opaque_mapping_bytes,
        };
        const layouts = [_]vk.VkDescriptorSetLayout{ self.set_layout, self.frame_layout };
        const layout_info: vk.VkPipelineLayoutCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
            .setLayoutCount = 1 + @as(u32, @intFromBool(shared)),
            .pSetLayouts = &layouts,
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = &range,
        };
        var layout: vk.VkPipelineLayout = null;
        try checked(vk.vkCreatePipelineLayout(device, &layout_info, null, &layout));
        self.layout = layout;
        if (count != 0) self.pipelines.sample = try createPipeline(device, pass, layout, composite, mapped, false, false, false);
        if (imports or groups != 0) self.pipelines.foreign = try createPipeline(device, pass, layout, composite, mapped, false, true, false);
        if (rounded_geometry) self.pipelines.rounded = try createPipeline(device, pass, layout, true, false, true, false, false);
        if (groups != 0) {
            self.group_source_set = try self.allocateSet(device, group_view);
            try self.admitAlpha(device, pass, mapped);
        }
        return self;
    }

    /// Admit a sampled image descriptor.
    pub fn allocateSet(self: *const Raster, device: vk.VkDevice, view: vk.VkImageView) Error!vk.VkDescriptorSet {
        const allocation: vk.VkDescriptorSetAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
            .descriptorPool = self.pool,
            .descriptorSetCount = 1,
            .pSetLayouts = &self.set_layout,
        };
        var set: vk.VkDescriptorSet = null;
        try checked(vk.vkAllocateDescriptorSets(device, &allocation, &set));
        const image_info: vk.VkDescriptorImageInfo = .{
            .sampler = self.sampler,
            .imageView = view,
            .imageLayout = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        };
        const write: vk.VkWriteDescriptorSet = .{
            .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = set,
            .dstBinding = 0,
            .descriptorCount = 1,
            .descriptorType = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .pImageInfo = &image_info,
        };
        vk.vkUpdateDescriptorSets(device, 1, &write, 0, null);
        return set;
    }

    // A frame set belongs to one attachment and its shared mapping table.
    // The scratch pass has its own set so neither pass mutates a live binding.
    /// Bind the current target and mapping buffer.
    pub fn bindFrame(self: *const Raster, device: vk.VkDevice, prior: ?vk.VkImageView, coordinates: ?vk.VkDescriptorBufferInfo) void {
        bindFrameSet(device, self.frame_set, prior, coordinates);
    }

    /// Bind the independently owned group attachment to the same mapping table.
    pub fn bindGroupFrame(self: *const Raster, device: vk.VkDevice, prior: vk.VkImageView, coordinates: ?vk.VkDescriptorBufferInfo) void {
        std.debug.assert(self.group_frame_set != null);
        bindFrameSet(device, self.group_frame_set, prior, coordinates);
    }

    fn bindFrameSet(device: vk.VkDevice, set: vk.VkDescriptorSet, prior: ?vk.VkImageView, coordinates: ?vk.VkDescriptorBufferInfo) void {
        if (set == null) return;
        const prior_info: vk.VkDescriptorImageInfo = .{ .imageView = prior orelse null, .imageLayout = vk.VK_IMAGE_LAYOUT_GENERAL };
        var writes = [_]vk.VkWriteDescriptorSet{
            .{ .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .dstBinding = 1, .descriptorCount = 1, .descriptorType = vk.VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT, .pImageInfo = &prior_info },
            .{ .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .dstBinding = 2, .descriptorCount = 1, .descriptorType = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = if (coordinates) |*info| info else null },
        };
        if (prior == null) writes[0] = writes[1];
        const count = @as(u32, @intFromBool(prior != null)) + @as(u32, @intFromBool(coordinates != null));
        std.debug.assert(count != 0);
        vk.vkUpdateDescriptorSets(device, count, &writes, 0, null);
    }

    // Lazily specialize the same shader programs, layout and descriptor
    // owner for an explicitly requested alpha destination. Ordinary owners
    // never allocate these pipelines or execute an alpha-format branch.
    /// Admit the additional exact alpha destination pipelines.
    pub fn admitAlpha(self: *Raster, device: vk.VkDevice, pass: vk.VkRenderPass, mapped: bool) Error!void {
        if (self.alpha_pipelines != null) return;
        var set: PipelineSet = .{};
        errdefer set.deinit(device);
        if (self.pipelines.sample != null) set.sample = try createPipeline(device, pass, self.layout, true, mapped, false, false, true);
        if (self.pipelines.foreign != null) set.foreign = try createPipeline(device, pass, self.layout, true, mapped, false, true, true);
        if (self.pipelines.rounded != null) set.rounded = try createPipeline(device, pass, self.layout, true, false, true, false, true);
        self.alpha_pipelines = set;
    }

    fn createPipeline(device: vk.VkDevice, pass: vk.VkRenderPass, layout: vk.VkPipelineLayout, composite: bool, mapped: bool, rounding: bool, foreign: bool, alpha: bool) Error!vk.VkPipeline {
        const vertex = try shader.create(device, @embedFile("sampled.vert.spv"));
        defer vk.vkDestroyShaderModule(device, vertex, null);
        const fragment = if (rounding) try shader.create(device, @embedFile("rounded.frag.spv")) else if (foreign) blk: {
            if (comptime !dmabuf_enabled) return error.PresentationUnavailable;
            break :blk if (mapped)
                (if (composite) try shader.create(device, @embedFile("unorm-mapped-composite.frag.spv")) else try shader.create(device, @embedFile("unorm-mapped-opaque.frag.spv")))
            else
                (if (composite) try shader.create(device, @embedFile("unorm-composite.frag.spv")) else try shader.create(device, @embedFile("unorm-opaque.frag.spv")));
        } else if (mapped)
            (if (composite) try shader.create(device, @embedFile("mapped-composite.frag.spv")) else try shader.create(device, @embedFile("mapped-opaque.frag.spv")))
        else
            (if (composite) try shader.create(device, @embedFile("composite.frag.spv")) else try shader.create(device, @embedFile("opaque.frag.spv")));
        defer vk.vkDestroyShaderModule(device, fragment, null);
        const alpha_value: u32 = 1;
        const alpha_entry: vk.VkSpecializationMapEntry = .{ .constantID = 0, .offset = 0, .size = @sizeOf(u32) };
        const specialization: vk.VkSpecializationInfo = .{ .mapEntryCount = 1, .pMapEntries = &alpha_entry, .dataSize = @sizeOf(u32), .pData = &alpha_value };
        const stages = [_]vk.VkPipelineShaderStageCreateInfo{
            .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_VERTEX_BIT, .module = vertex, .pName = "main" },
            .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_FRAGMENT_BIT, .module = fragment, .pName = "main", .pSpecializationInfo = if (alpha) &specialization else null },
        };
        const vertex_input: vk.VkPipelineVertexInputStateCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
        const assembly: vk.VkPipelineInputAssemblyStateCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
            .topology = vk.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
        };
        const viewport: vk.VkPipelineViewportStateCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
            .viewportCount = 1,
            .scissorCount = 1,
        };
        const raster: vk.VkPipelineRasterizationStateCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
            .polygonMode = vk.VK_POLYGON_MODE_FILL,
            .cullMode = vk.VK_CULL_MODE_NONE,
            .frontFace = vk.VK_FRONT_FACE_COUNTER_CLOCKWISE,
            .lineWidth = 1,
        };
        const multisample: vk.VkPipelineMultisampleStateCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
            .rasterizationSamples = vk.VK_SAMPLE_COUNT_1_BIT,
        };
        const color: vk.VkPipelineColorBlendAttachmentState = .{
            .colorWriteMask = vk.VK_COLOR_COMPONENT_R_BIT | vk.VK_COLOR_COMPONENT_G_BIT | vk.VK_COLOR_COMPONENT_B_BIT | vk.VK_COLOR_COMPONENT_A_BIT,
        };
        const blend: vk.VkPipelineColorBlendStateCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
            .attachmentCount = 1,
            .pAttachments = &color,
        };
        const states = [_]vk.VkDynamicState{ vk.VK_DYNAMIC_STATE_VIEWPORT, vk.VK_DYNAMIC_STATE_SCISSOR };
        const dynamic: vk.VkPipelineDynamicStateCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
            .dynamicStateCount = states.len,
            .pDynamicStates = &states,
        };
        const info: vk.VkGraphicsPipelineCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
            .stageCount = stages.len,
            .pStages = &stages,
            .pVertexInputState = &vertex_input,
            .pInputAssemblyState = &assembly,
            .pViewportState = &viewport,
            .pRasterizationState = &raster,
            .pMultisampleState = &multisample,
            .pColorBlendState = &blend,
            .pDynamicState = &dynamic,
            .layout = layout,
            .renderPass = pass,
            .subpass = 0,
            .basePipelineIndex = -1,
        };
        var pipeline: vk.VkPipeline = null;
        checked(vk.vkCreateGraphicsPipelines(device, null, 1, &info, null, &pipeline)) catch |err| {
            if (pipeline != null) vk.vkDestroyPipeline(device, pipeline, null);
            return err;
        };
        return pipeline;
    }

    /// Retire the raster pipelines and descriptors.
    pub fn deinit(self: *Raster, device: vk.VkDevice) void {
        self.pipelines.deinit(device);
        if (self.alpha_pipelines) |set| set.deinit(device);
        if (self.layout != null) vk.vkDestroyPipelineLayout(device, self.layout, null);
        if (self.pool != null) vk.vkDestroyDescriptorPool(device, self.pool, null);
        if (self.frame_layout != null) vk.vkDestroyDescriptorSetLayout(device, self.frame_layout, null);
        if (self.set_layout != null) vk.vkDestroyDescriptorSetLayout(device, self.set_layout, null);
        if (self.sampler != null) vk.vkDestroySampler(device, self.sampler, null);
    }

    /// Record the admitted painter-ordered operations.
    pub fn record(self: *const Raster, command: vk.VkCommandBuffer, options: Options, extent: render.Extent, resources: []const ?Resource, commands: []const Prepared, alpha: bool, frame_set: vk.VkDescriptorSet) void {
        const pipelines = if (alpha) self.alpha_pipelines.? else self.pipelines;
        var overlap: render.CoverageGroup = .{};
        var bound_slot: ?u32 = null;
        var bound: enum { none, sample, foreign, rounded } = .none;
        var index: usize = 0;
        while (index < commands.len) {
            const operation = &commands[index];
            index += 1;
            if (operation.* == .group) index += operation.group.layers;
            std.debug.assert(index <= commands.len);
            const rect = switch (operation.*) {
                .fill => |fill| fill.rect,
                .sample => |sample| sample.rect,
                .rounded => |shape| shape.rect,
                .group => |group| group.rect,
            };
            // Leading clears/fills need only rasterization order. The first
            // sample must see all those writes. After that, track every
            // attachment access, including fills, across dependency groups.
            if (options.composite and (operation.* != .fill or bound != .none)) {
                const overlaps = overlap.include(rect);
                if (bound == .none or overlaps) {
                    const barrier: vk.VkMemoryBarrier = .{
                        .sType = vk.VK_STRUCTURE_TYPE_MEMORY_BARRIER,
                        .srcAccessMask = composite_access,
                        .dstAccessMask = composite_access,
                    };
                    vk.vkCmdPipelineBarrier(command, composite_stages, composite_stages, vk.VK_DEPENDENCY_BY_REGION_BIT, 1, &barrier, 0, null, 0, null);
                }
            }
            if (operation.* == .fill) {
                const attachment: vk.VkClearAttachment = .{
                    .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT,
                    .colorAttachment = 0,
                    .clearValue = clearColor(operation.fill.color, alpha),
                };
                const area: vk.VkClearRect = .{
                    .rect = .{ .offset = .{ .x = rect.x, .y = rect.y }, .extent = .{ .width = rect.width, .height = rect.height } },
                    .layerCount = 1,
                };
                vk.vkCmdClearAttachments(command, 1, &attachment, 1, &area);
                continue;
            }
            if (bound == .none) {
                const viewport: vk.VkViewport = .{ .width = @floatFromInt(extent.width), .height = @floatFromInt(extent.height), .maxDepth = 1 };
                vk.vkCmdSetViewport(command, 0, 1, &viewport);
            }
            const scissor: vk.VkRect2D = .{ .offset = .{ .x = rect.x, .y = rect.y }, .extent = .{ .width = rect.width, .height = rect.height } };
            vk.vkCmdSetScissor(command, 0, 1, &scissor);
            if (operation.* == .rounded) {
                if (bound != .rounded) {
                    vk.vkCmdBindPipeline(command, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipelines.rounded);
                    vk.vkCmdBindDescriptorSets(command, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, self.layout, 1, 1, &frame_set, 0, null);
                    bound = .rounded;
                    bound_slot = null;
                }
                vk.vkCmdPushConstants(command, self.layout, vk.VK_SHADER_STAGE_FRAGMENT_BIT, 0, @sizeOf(Mapping), &operation.rounded.mapping);
                vk.vkCmdDraw(command, 3, 1, 0, 0);
                continue;
            }
            // The scratch source has no registry slot.
            const slot = if (operation.* == .group) std.math.maxInt(u32) else operation.sample.slot;
            const resource = if (operation.* == .group) null else &resources[slot].?;
            const source_set = if (resource) |source| source.set else self.group_source_set;
            const mapping = if (operation.* == .group) &operation.group.mapping else &operation.sample.mapping;
            const normalized = if (resource) |source| dmabuf_enabled and source.foreign != null else true;
            const pipeline = if (normalized) pipelines.foreign else pipelines.sample;
            const binding: @TypeOf(bound) = if (normalized) .foreign else .sample;
            if (bound != binding) {
                vk.vkCmdBindPipeline(command, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
                bound = binding;
            }
            if (bound_slot != slot) {
                const sets = [_]vk.VkDescriptorSet{ source_set, frame_set };
                const count: u32 = if (bound_slot == null and frame_set != null) 2 else 1;
                vk.vkCmdBindDescriptorSets(command, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, self.layout, 0, count, &sets, 0, null);
                bound_slot = slot;
            }
            vk.vkCmdPushConstants(command, self.layout, vk.VK_SHADER_STAGE_FRAGMENT_BIT, 0, if (options.composite) @sizeOf(Mapping) else opaque_mapping_bytes, mapping);
            vk.vkCmdDraw(command, 3, 1, 0, 0);
        }
    }
};
