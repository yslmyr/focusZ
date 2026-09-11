const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Default to ReleaseFast: a plain `zig build` should produce the fast
    // binary users run (Debug is 5-10x slower and visibly janks animations;
    // focus ships optimized). Override with -Doptimize=Debug for debugging.
    //
    // ADVERSARIAL-REVIEW L6 decision: the review suggested defaulting to
    // ReleaseSafe so latent overflow/OOB bugs panic loudly. Deliberate
    // deviation: those bugs (H1-H5, N1...) are FIXED with regression tests
    // now, and the ReleaseFast default underpins the editor's smooth
    // scrolling at 200% DPI (an explicit requirement of this project).
    // Run `zig build -Doptimize=ReleaseSafe` when auditing new code.
    // (standardOptimizeOption's preferred_optimize_mode only applies to a
    // bare `--release`, so use a direct option with a ReleaseFast default.)
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size") orelse .ReleaseFast;
    // TEST targets get their OWN mode, defaulting to ReleaseSafe (adversarial
    // review r2, P1-1b): tests used to inherit `optimize`, so the default
    // ReleaseFast run had runtime safety (and the debug allocator's leak
    // detection) compiled out - "69/69 green" proved nothing about OOB/overflow.
    // Safe-by-default tests keep the audit mode on every plain `zig build test`
    // without slowing the shipped binary. Override with -Dtest-optimize=Debug.
    const test_optimize = b.option(std.builtin.OptimizeMode, "test-optimize", "Optimize mode for the TEST targets (default ReleaseSafe)") orelse .ReleaseSafe;

    const exe = b.addExecutable(.{
        .name = "focusZ",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    // Windows subsystem: WINDOWS hides the console window, matching the Jai
    // build (first.jai links /SUBSYSTEM:windows for release). CLI modes that
    // print (--bench) attach to the parent console at startup instead - see
    // attachParentConsole() in main.zig. Test artifacts stay console-subsystem,
    // so `zig build test` / `test-render` output is unaffected.
    if (target.result.os.tag == .windows) exe.subsystem = .windows;

    // Link GDI, GDI+, User32, etc. (Zig 0.16: link on the root module)
    exe.root_module.linkSystemLibrary("gdi32", .{});
    exe.root_module.linkSystemLibrary("gdiplus", .{});
    exe.root_module.linkSystemLibrary("user32", .{});
    exe.root_module.linkSystemLibrary("shell32", .{});
    exe.root_module.linkSystemLibrary("comdlg32", .{}); // GetSaveFileNameW
    exe.root_module.linkSystemLibrary("imm32", .{}); // IME composition/candidate window
    exe.root_module.linkSystemLibrary("ole32", .{});
    exe.root_module.linkSystemLibrary("dwmapi", .{});
    // D2D/DWrite backend (render.zig)
    exe.root_module.linkSystemLibrary("d2d1", .{});
    exe.root_module.linkSystemLibrary("dwrite", .{});
    exe.root_module.linkSystemLibrary("d3d11", .{});
    exe.root_module.linkSystemLibrary("dxgi", .{});

    exe.root_module.link_libc = true;

    // App icon: compiled into the PE as RT_ICON resource (Explorer file icon)
    // and loaded at startup for the window class / taskbar (main.zig).
    exe.root_module.addWin32ResourceFile(.{ .file = b.path("src/assets/icon.rc") });

    // Build timestamp shown in the title bar, so "which binary is running"
    // is always answerable at a glance (stale-exe confusion cost us a round).

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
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
    // The test build now covers file_io/build (Win32 bindings), so it needs
    // libc + the same system libraries as the executable.
    tests.root_module.link_libc = true;
    tests.root_module.linkSystemLibrary("gdi32", .{});
    tests.root_module.linkSystemLibrary("gdiplus", .{});
    tests.root_module.linkSystemLibrary("user32", .{});
    tests.root_module.linkSystemLibrary("shell32", .{});
    tests.root_module.linkSystemLibrary("ole32", .{});
    tests.root_module.linkSystemLibrary("dwmapi", .{});
    tests.root_module.linkSystemLibrary("comdlg32", .{});
    tests.root_module.linkSystemLibrary("imm32", .{}); // IME positioning lives in platform/
    for ([_][]const u8{ "d2d1", "dwrite", "d3d11", "dxgi" }) |lib|
        tests.root_module.linkSystemLibrary(lib, .{});
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // Exercise the real Win32/GDI+ paint paths against an offscreen bitmap.
    const render_tests = b.addTest(.{
        .root_module = b.createModule(.{
            // P5: the pixel/backend tests moved out of main.zig; this root
            // imports main.zig back so its input-frame test still runs here.
            .root_source_file = b.path("src/test_render.zig"),
            .target = target,
            .optimize = test_optimize,
        }),
    });
    // comdlg32 is here for the same reason it is on the exe: the render tests now
    // reach src/actions.zig (input dispatch guard), which references the Save As
    // dialog through the platform layer.
    for ([_][]const u8{ "gdi32", "gdiplus", "user32", "shell32", "ole32", "dwmapi", "comdlg32", "imm32", "d2d1", "dwrite", "d3d11", "dxgi" }) |lib|
        render_tests.root_module.linkSystemLibrary(lib, .{});
    render_tests.root_module.link_libc = true;
    const run_render_tests = b.addRunArtifact(render_tests);
    const render_test_step = b.step("test-render", "Compare scrolling with a clean GDI+ repaint (Windows)");
    render_test_step.dependOn(&run_render_tests.step);
}
