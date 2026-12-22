const std = @import("std");

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    // Standard optimization options allow the person running `zig build` to select
    // between debug, safe, fast, and small. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("fudum", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        // Later on we'll use this module as the root module of a test executable
        // which requires us to specify a target.
        .target = target,
    });
    const exe = b.addExecutable(.{
        .name = "fudum",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                // Here "fudum" is the name you will use in your source code to
                // import this module (e.g. `@import("fudum")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "fudum", .module = mod },
            },
        }),
    });
    exe.entry = .disabled;
    exe.rdynamic = true;
    const install_exe = b.addInstallFileWithDir(
        exe.getEmittedBin(),
        .{ .custom = "web" },
        exe.out_filename,
    );
    const install_html = b.addInstallFileWithDir(
        b.path("src/web/index.html"),
        .{ .custom = "web" },
        "index.html",
    );
    const install_js = b.addInstallFileWithDir(
        b.path("src/web/index.js"),
        .{ .custom = "web" },
        "index.js",
    );
    b.getInstallStep().dependOn(&install_exe.step);
    b.getInstallStep().dependOn(&install_html.step);
    b.getInstallStep().dependOn(&install_js.step);

    const install_controls_web = b.addInstallFileWithDir(
        b.path("src/web/camera_controls.js"),
        .{ .custom = "web" },
        "camera_controls.js",
    );
    b.getInstallStep().dependOn(&install_controls_web.step);

    // Stress test: standalone wasm + page, served from zig-out/stress.
    const stress_exe = b.addExecutable(.{
        .name = "stress",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/stress.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    stress_exe.entry = .disabled;
    stress_exe.rdynamic = true;
    const install_stress_exe = b.addInstallFileWithDir(
        stress_exe.getEmittedBin(),
        .{ .custom = "stress" },
        "stress.wasm",
    );
    const install_stress_html = b.addInstallFileWithDir(
        b.path("src/stress/index.html"),
        .{ .custom = "stress" },
        "index.html",
    );
    const install_stress_js = b.addInstallFileWithDir(
        b.path("src/stress/index.js"),
        .{ .custom = "stress" },
        "index.js",
    );
    const install_controls_stress = b.addInstallFileWithDir(
        b.path("src/web/camera_controls.js"),
        .{ .custom = "stress" },
        "camera_controls.js",
    );
    b.getInstallStep().dependOn(&install_controls_stress.step);
    b.getInstallStep().dependOn(&install_stress_exe.step);
    b.getInstallStep().dependOn(&install_stress_html.step);
    b.getInstallStep().dependOn(&install_stress_js.step);

    // Shadow lab: separate page for testing shadow algorithms against a
    // brute-force analytic reference without touching app files.
    const shadowlab_exe = b.addExecutable(.{
        .name = "shadowlab",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/shadowlab.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    shadowlab_exe.entry = .disabled;
    shadowlab_exe.rdynamic = true;
    const install_shadowlab_exe = b.addInstallFileWithDir(
        shadowlab_exe.getEmittedBin(),
        .{ .custom = "shadowlab" },
        "shadowlab.wasm",
    );
    const install_shadowlab_html = b.addInstallFileWithDir(
        b.path("src/shadowlab/index.html"),
        .{ .custom = "shadowlab" },
        "index.html",
    );
    const install_shadowlab_js = b.addInstallFileWithDir(
        b.path("src/shadowlab/index.js"),
        .{ .custom = "shadowlab" },
        "index.js",
    );
    const install_controls_shadowlab = b.addInstallFileWithDir(
        b.path("src/web/camera_controls.js"),
        .{ .custom = "shadowlab" },
        "camera_controls.js",
    );
    b.getInstallStep().dependOn(&install_controls_shadowlab.step);
    b.getInstallStep().dependOn(&install_shadowlab_exe.step);
    b.getInstallStep().dependOn(&install_shadowlab_html.step);
    b.getInstallStep().dependOn(&install_shadowlab_js.step);

    // 2D Radiance Cascades lab: standalone wasm + page, served from zig-out/cascades.
    const cascades_exe = b.addExecutable(.{
        .name = "cascades",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cascades.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    cascades_exe.entry = .disabled;
    cascades_exe.rdynamic = true;
    const install_cascades_exe = b.addInstallFileWithDir(
        cascades_exe.getEmittedBin(),
        .{ .custom = "cascades" },
        "cascades.wasm",
    );
    const install_cascades_html = b.addInstallFileWithDir(
        b.path("src/cascades/index.html"),
        .{ .custom = "cascades" },
        "index.html",
    );
    const install_cascades_js = b.addInstallFileWithDir(
        b.path("src/cascades/index.js"),
        .{ .custom = "cascades" },
        "index.js",
    );
    b.getInstallStep().dependOn(&install_cascades_exe.step);
    b.getInstallStep().dependOn(&install_cascades_html.step);
    b.getInstallStep().dependOn(&install_cascades_js.step);

    // 3D screenspace Radiance Cascades lab: served from zig-out/cascades3d.
    const cascades3d_exe = b.addExecutable(.{
        .name = "cascades3d",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cascades3d.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    cascades3d_exe.entry = .disabled;
    cascades3d_exe.rdynamic = true;
    const install_cascades3d_exe = b.addInstallFileWithDir(
        cascades3d_exe.getEmittedBin(),
        .{ .custom = "cascades3d" },
        "cascades3d.wasm",
    );
    const install_cascades3d_html = b.addInstallFileWithDir(
        b.path("src/cascades3d/index.html"),
        .{ .custom = "cascades3d" },
        "index.html",
    );
    const install_cascades3d_js = b.addInstallFileWithDir(
        b.path("src/cascades3d/index.js"),
        .{ .custom = "cascades3d" },
        "index.js",
    );
    b.getInstallStep().dependOn(&install_cascades3d_exe.step);
    b.getInstallStep().dependOn(&install_cascades3d_html.step);
    b.getInstallStep().dependOn(&install_cascades3d_js.step);

    // RC3D stress: 1k-SDF stress scene with RC passes tracing sparse bricks.
    const rc3dstress_exe = b.addExecutable(.{
        .name = "rc3dstress",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/rc3dstress.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    rc3dstress_exe.entry = .disabled;
    rc3dstress_exe.rdynamic = true;
    const install_rc3dstress_exe = b.addInstallFileWithDir(
        rc3dstress_exe.getEmittedBin(),
        .{ .custom = "rc3dstress" },
        "rc3dstress.wasm",
    );
    const install_rc3dstress_html = b.addInstallFileWithDir(
        b.path("src/rc3dstress/index.html"),
        .{ .custom = "rc3dstress" },
        "index.html",
    );
    const install_rc3dstress_js = b.addInstallFileWithDir(
        b.path("src/rc3dstress/index.js"),
        .{ .custom = "rc3dstress" },
        "index.js",
    );
    const install_rc3dstress_controls = b.addInstallFileWithDir(
        b.path("src/web/camera_controls.js"),
        .{ .custom = "rc3dstress" },
        "camera_controls.js",
    );
    b.getInstallStep().dependOn(&install_rc3dstress_exe.step);
    b.getInstallStep().dependOn(&install_rc3dstress_html.step);
    b.getInstallStep().dependOn(&install_rc3dstress_js.step);
    b.getInstallStep().dependOn(&install_rc3dstress_controls.step);

    // Reflection stress hall: standalone wasm + page using the app's RC +
    // reflection + composite pipeline, served from zig-out/reflstress.
    const reflstress_exe = b.addExecutable(.{
        .name = "reflstress",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/reflstress.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    reflstress_exe.entry = .disabled;
    reflstress_exe.rdynamic = true;
    const install_reflstress_exe = b.addInstallFileWithDir(
        reflstress_exe.getEmittedBin(),
        .{ .custom = "reflstress" },
        "reflstress.wasm",
    );
    const install_reflstress_html = b.addInstallFileWithDir(
        b.path("src/reflstress/index.html"),
        .{ .custom = "reflstress" },
        "index.html",
    );
    const install_reflstress_js = b.addInstallFileWithDir(
        b.path("src/reflstress/index.js"),
        .{ .custom = "reflstress" },
        "index.js",
    );
    const install_reflstress_controls = b.addInstallFileWithDir(
        b.path("src/reflstress/camera_controls.js"),
        .{ .custom = "reflstress" },
        "camera_controls.js",
    );
    b.getInstallStep().dependOn(&install_reflstress_exe.step);
    b.getInstallStep().dependOn(&install_reflstress_html.step);
    b.getInstallStep().dependOn(&install_reflstress_js.step);
    b.getInstallStep().dependOn(&install_reflstress_controls.step);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    // Host-native test suite. Only files listed in src/test.nat.zig run here.
    const nat_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test.nat.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_nat_tests = b.addRunArtifact(nat_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_nat_tests.step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
}
