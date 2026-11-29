const vulkan = @import("vulkan");

/// Fail a proof rather than conceal a live GPU owner.
pub fn retire(owner: *vulkan.Offscreen) void {
    owner.deinit() catch |err| {
        // zig-audit: acknowledge panic
        // reason: Fail the test rather than hide an unretired GPU owner.
        @panic(@errorName(err));
    };
}
