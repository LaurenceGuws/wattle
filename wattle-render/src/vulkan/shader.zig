//! Shared Vulkan shader module construction.
const std = @import("std");
const vk = @import("vulkan_abi");
const owner = @import("offscreen.zig");
const Error = owner.Error;
const checked = owner.checked;

/// Construct a Vulkan shader module from the admitted little-endian SPIR-V.
pub fn create(device: vk.VkDevice, comptime bytes: []const u8) Error!vk.VkShaderModule {
    comptime std.debug.assert(bytes.len % 4 == 0);
    const words = comptime blk: {
        // Bound compile-time decoding work by the actual embedded module.
        @setEvalBranchQuota(1000 + bytes.len * 2);
        var result: [bytes.len / 4]u32 = undefined;
        for (&result, 0..) |*word, index| {
            word.* = std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little);
        }
        break :blk result;
    };
    const code: vk.VkShaderModuleCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = bytes.len,
        .pCode = &words,
    };
    var module: vk.VkShaderModule = null;
    try checked(vk.vkCreateShaderModule(device, &code, null, &module));
    return module;
}
