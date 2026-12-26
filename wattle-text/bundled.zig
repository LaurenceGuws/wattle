//! Pinned FreeType/HarfBuzz builds for host and memory-only Wasm consumers.
const std = @import("std");

/// Adds font shaping and rasterization with target-built C/C++ dependencies.
/// No source lookup, browser API, renderer policy, or font data belongs in this build.
pub fn addModule(
    b: *std.Build,
    package_root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const wasm = target.result.cpu.arch == .wasm32;
    if (target.result.cpu.arch == .wasm64 or (wasm and (target.result.os.tag != .wasi or
        !target.result.cpu.features.isEnabled(@backingInt(std.Target.wasm.Feature.exception_handling)) or
        !target.result.cpu.features.isEnabled(@backingInt(std.Target.wasm.Feature.reference_types)))))
        // zig-audit: acknowledge panic
        // reason: The caller selected an unsupported bundled Wasm target/feature set; configuration fails before publishing an invalid text module.
        @panic("bundled Wasm text requires wasm32-wasi with exception_handling and reference_types");
    // A missing lazy package must restart configuration before a downstream
    // consumer asks for this module, not return a half-configured dependency.
    const ft = b.dependency("freetype", .{});
    const hb = b.dependency("harfbuzz", .{});
    const ft_root = ft.path("");
    const hb_root = hb.path("");
    const ft_include = ft_root.path(b, "include");
    const hb_include = hb_root.path(b, "src");
    const ftmod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    ftmod.addIncludePath(ft_include);
    ftmod.addIncludePath(package_root.path(b, "config"));
    // On the host, FontSet.init opens caller-selected paths; Wasm uses initMemory.
    ftmod.addCSourceFiles(.{
        .root = ft_root,
        .files = &.{
            "src/autofit/autofit.c",   "src/base/ftbase.c",       "src/base/ftbbox.c",
            "src/base/ftbdf.c",        "src/base/ftbitmap.c",     "src/base/ftcid.c",
            "src/base/ftfstype.c",     "src/base/ftgasp.c",       "src/base/ftglyph.c",
            "src/base/ftgxval.c",      "src/base/ftinit.c",       "src/base/ftmm.c",
            "src/base/ftotval.c",      "src/base/ftpatent.c",     "src/base/ftpfr.c",
            "src/base/ftstroke.c",     "src/base/ftsynth.c",      "src/base/fttype1.c",
            "src/base/ftwinfnt.c",     "src/bdf/bdf.c",           "src/bzip2/ftbzip2.c",
            "src/cache/ftcache.c",     "src/cff/cff.c",           "src/cid/type1cid.c",
            "src/gzip/ftgzip.c",       "src/hvf/hvf.c",           "src/lzw/ftlzw.c",
            "src/pcf/pcf.c",           "src/pfr/pfr.c",           "src/psaux/psaux.c",
            "src/pshinter/pshinter.c", "src/psnames/psnames.c",   "src/raster/raster.c",
            "src/sdf/sdf.c",           "src/sfnt/sfnt.c",         "src/smooth/smooth.c",
            "src/svg/svg.c",           "src/truetype/truetype.c", "src/type1/type1.c",
            "src/type42/type42.c",     "src/winfonts/winfnt.c",   "src/base/ftsystem.c",
            "src/base/ftdebug.c",
        },
        .flags = if (wasm) &.{
            "-mllvm",              "-wasm-enable-sjlj",                         "-mllvm",                                    "-wasm-use-legacy-eh=false",
            "-DFT2_BUILD_LIBRARY", "-DFT_CONFIG_OPTIONS_H=\"howl-ftoption.h\"", "-DFT_CONFIG_OPTION_DISABLE_STREAM_SUPPORT",
        } else &.{ "-DFT2_BUILD_LIBRARY", "-DFT_CONFIG_OPTIONS_H=\"howl-ftoption.h\"" },
    });
    const ftlib = b.addLibrary(.{ .name = "howl-freetype", .linkage = .static, .root_module = ftmod });
    const hbmod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = true });
    hbmod.addIncludePath(ft_include);
    hbmod.addIncludePath(hb_include);
    hbmod.addCSourceFile(.{ .file = hb_root.path(b, "src/harfbuzz.cc"), .flags = &.{
        "-std=c++17",   "-fno-exceptions", "-fno-rtti",         "-DHAVE_FREETYPE", "-DHB_NO_MT",
        "-DHB_NO_MMAP", "-DHB_NO_OPEN",    "-DHB_NO_SETLOCALE", "-DHB_NO_GETENV",  "-DHB_NO_ATEXIT",
    } });
    const hblib = b.addLibrary(.{ .name = "howl-harfbuzz", .linkage = .static, .root_module = hbmod });
    const translated = b.addTranslateC(.{ .root_source_file = package_root.path(b, "config/font_abi.h"), .target = target, .optimize = optimize });
    // MinGW enables fortified CRT inline bodies in optimized translation.
    // This Zig pin translates two unused wide-string secure wrappers into
    // invalid Zig. The translated module is declarations only; the actual
    // FreeType/HarfBuzz C/C++ objects retain their ordinary compiler flags.
    if (target.result.os.tag == .windows) translated.defineCMacro("_FORTIFY_SOURCE", "0");
    // This exact Zig pin's TranslateC omits CPU-feature defines. Mirror the EH
    // declaration macro only; real C objects still use the actual target feature.
    if (wasm) translated.defineCMacro("__wasm_exception_handling__", "1");
    translated.addIncludePath(ft_include);
    translated.addIncludePath(hb_include);
    const module = b.addModule("wattle_text", .{
        .root_source_file = package_root.path(b, "src/text.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    module.addImport("font_abi", translated.createModule());
    module.linkLibrary(hblib);
    module.linkLibrary(ftlib);
    // The pinned WASI libc has the real jump runtime, but needs LLVM 22's tag.
    // Keep the compatibility definition with its consuming target libraries.
    if (wasm) module.addCSourceFile(.{ .file = package_root.path(b, "config/wasi-exception-tag.c"), .flags = &.{} });
    return module;
}
