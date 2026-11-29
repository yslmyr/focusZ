const std = @import("std");
const Translator = @import("translate_c").Translator;

/// Every system library the exe and both test targets link (gdi/gdi+,
/// user32, shell (drag-drop), common dialogs (Save As), IME, ole, dwm,
/// and the D2D/DWrite/D3D backend chain).
const sys_libs = [_][]const u8{
    "gdi32",    "gdiplus", "user32", "shell32",
    "comdlg32", "imm32",   "ole32",  "dwmapi",
    "d2d1",     "dwrite",  "d3d11",  "dxgi",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Default to fast (formerly ReleaseFast): `zig build` produces the fast
    // binary users run (Debug is 5-10x slower and visibly janks animations;
    // focus ships optimized). Override with -Doptimize=debug for debugging.
    //
    // ADVERSARIAL-REVIEW L6 decision: the review suggested defaulting to
    // ReleaseSafe so latent overflow/OOB bugs panic loudly. Deliberate
    // deviation: those bugs (H1-H5, N1...) are FIXED with regression tests
    // now, and the ReleaseFast default underpins the editor's smooth
    // scrolling at 200% DPI (an explicit requirement of this project).
    // Run `zig build -Doptimize=safe` when auditing new code.
    // (standardOptimizeOption's preferred_optimize_mode only applies to a
    // bare `--release`, so use a direct option with a ReleaseFast default.)
    const optimize = b.option(std.lang.Optimize, "optimize", "Prioritize performance, safety, or binary size") orelse .fast;
    // TEST targets get their OWN mode, defaulting to ReleaseSafe (adversarial
    // review r2, P1-1b): tests used to inherit `optimize`, so the default
    // ReleaseFast run had runtime safety (and the debug allocator's leak
    // detection) compiled out - "69/69 green" proved nothing about OOB/overflow.
    // Safe-by-default tests keep the audit mode on every plain `zig build test`
    // without slowing the shipped binary. Override with -Dtest-optimize=debug.
    const test_optimize = b.option(std.lang.Optimize, "test-optimize", "Optimize mode for the TEST targets (default safe)") orelse .safe;

    // Zig 0.17 removed @cImport. Each target graph uses one translated
    // Win32 module, preserving C type identity across every source file.
    const translate_c = b.dependency("translate_c", .{});
    const bindings = Translator.init(translate_c, .{
        .c_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true, // Preserve @cImport's zero-default C struct fields.
    });
    const test_bindings = Translator.init(translate_c, .{
        .c_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = test_optimize,
        .default_init = true,
    });

    const exe = b.addExecutable(.{
        .name = "focusZ",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("win32", bindings.mod);

    // Windows subsystem: WINDOWS hides the console window, matching the Jai
    // build (first.jai links /SUBSYSTEM:windows for release). CLI modes that
    // print (--bench) attach to the parent console at startup instead - see
    // attachParentConsole() in main.zig. Test artifacts stay console-subsystem,
    // so `zig build test` / `test-render` output is unaffected.
    if (target.result.os.tag == .windows) exe.subsystem = .windows;

    // ONE system-library list for all three link targets (architecture
    // review 2026-09-26, B7): exe / test / test-render used to spell it
    // three times and a new lib was easy to miss on one of them.
    for (sys_libs) |lib| exe.root_module.linkSystemLibrary(lib, .{});

    exe.root_module.link_libc = true;

    // App icon: compiled into the PE as RT_ICON resource (Explorer file icon)
    // and loaded at startup for the window class / taskbar (main.zig).
    exe.root_module.addWin32ResourceFile(.{ .file = b.path("src/assets/icon.rc") });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the editor");
    run_step.dependOn(&run_cmd.step);

    // Unit tests (buffer/editor logic)
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_all.zig"),
            .target = target,
            .optimize = test_optimize,
        }),
    });
    tests.root_module.addImport("win32", test_bindings.mod);
    // The test build now covers file_io/build (Win32 bindings), so it needs
    // libc + the same system libraries as the executable.
    tests.root_module.link_libc = true;
    for (sys_libs) |lib| tests.root_module.linkSystemLibrary(lib, .{});
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // Exercise the real Win32 D2D/GDI+ paint paths against offscreen surfaces.
    const render_backend = b.option(
        enum { all, d2d, gdip },
        "backend",
        "Render test backend (all|d2d|gdip, default all)",
    ) orelse .all;
    const render_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_render.zig"),
            .target = target,
            .optimize = test_optimize,
        }),
        // Filter out transitive unit tests from imported src/ files; they run in `zig build test`.
        .filters = &.{"test_render.test."},
    });
    render_tests.root_module.addImport("win32", test_bindings.mod);
    // comdlg32 is here for the same reason it is on the exe: the render tests now
    // reach src/actions.zig (input dispatch guard), which references the Save As
    // dialog through the platform layer.
    for (sys_libs) |lib| render_tests.root_module.linkSystemLibrary(lib, .{});
    render_tests.root_module.link_libc = true;
    const render_test_step = b.step("test-render", "Run offscreen render tests (D2D and GDI+ backends)");
    var d2d_step: ?*std.Build.Step = null;
    if (render_backend == .all or render_backend == .d2d) {
        const run_render_d2d = b.addRunArtifact(render_tests);
        run_render_d2d.setEnvironmentVariable("FOCUSZ_BACKEND", "d2d");
        render_test_step.dependOn(&run_render_d2d.step);
        d2d_step = &run_render_d2d.step;
    }
    if (render_backend == .all or render_backend == .gdip) {
        const run_render_gdip = b.addRunArtifact(render_tests);
        run_render_gdip.setEnvironmentVariable("FOCUSZ_BACKEND", "gdip");
        if (d2d_step) |prev| run_render_gdip.step.dependOn(prev);
        render_test_step.dependOn(&run_render_gdip.step);
    }
}
