const std = @import("std");
const native_build = @import("src/native/build_helper.zig");

/// Creates an options step with a distinct name. Every options step needs a
/// distinct name, because Zig 0.17.1 deduplicates build configuration entries
/// by their serialized shape, and an options step's values are not part of
/// that shape. As a result, two unnamed steps would collapse into one, and
/// every module that imports either of them would read whichever generated
/// file remained.
fn namedOptions(b: *std.Build, name: []const u8) *std.Build.Step.Options {
    const options = b.addOptions();
    options.step.name = name;
    return options;
}

/// Adds a test artifact that runs under test/test_runner.zig. Every test
/// artifact except the fuzz tests uses this runner. The runner keeps Zig's
/// checked testing allocator, but records only as many allocation trace frames
/// as `-Dalloc-trace-frames` requests.
fn addEclTest(b: *std.Build, options: std.Build.TestOptions) *std.Build.Step.Compile {
    var with_runner = options;
    with_runner.test_runner = .{ .path = b.path("test/test_runner.zig"), .mode = .simple };
    with_runner.root_module.addImport("alloc_options", alloc_options);
    return b.addTest(with_runner);
}

/// When a captured check executes.
const Rerun = enum {
    /// The check runs on every request, because the command reads inputs that
    /// the build graph cannot hash.
    always,
    /// The check runs only when an argument or a declared file input
    /// changes.
    on_input_change,
};

/// Configures `run` as a captured check. A Run step that inherits stdio, which
/// is the default for a step with no captured or output argument, holds the
/// build runner's global stderr lock for its whole run. Therefore a step that
/// depends on several such steps runs them one at a time. A captured check
/// captures both streams instead, so it runs in parallel with its siblings.
/// The build runner prints captured stderr only when the command fails, so a
/// passing check prints nothing. Standard input is empty instead of
/// inherited.
fn captureCheck(run: *std.Build.Step.Run, rerun: Rerun) void {
    run.has_side_effects = rerun == .always;
    run.setStdIn(.{ .bytes = "" });
    _ = run.captureStdOut(.{});
    _ = run.captureStdErr(.{});
}

/// Adds a captured check for a command that reports failures on stdout, such
/// as `ecl test` or `pant`. The shell redirects stdout into stderr, which is the
/// stream that the build runner prints on failure. The caller appends the
/// command with `addArgs` or `addArtifactArg`.
fn addCheckCommand(b: *std.Build, name: []const u8, rerun: Rerun) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{ "sh", "-c", "exec \"$@\" >&2", "sh" });
    run.setName(name);
    captureCheck(run, rerun);
    return run;
}

/// Adds a step that runs one runner of the package application's acceptance
/// tests as `ecl test`. The step runs in a fresh directory that the build
/// owns, with the application's directory on ECL_PATH.
fn addPkgAcceptance(b: *std.Build, exe: *std.Build.Step.Compile, name: []const u8, runner: []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{ "sh", "-c", "ECL_PATH=\"$(cd \"$1\" && pwd)\" exec \"$2\" test --runner \"$3\" >&2", "sh" });
    run.setName(name);
    captureCheck(run, .always);
    run.addDirectoryArg(b.path("apps/pkg"));
    run.addArtifactArg(exe);
    run.addArg(runner);
    run.setCwd(b.tmpPath());
    return run;
}

/// Adds a step that runs a test artifact as a captured check. The test runner
/// reports failures on stderr.
fn addTestRun(b: *std.Build, tests: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(tests);
    captureCheck(run, .always);
    return run;
}

/// The module that holds the only allocation-tracing setting for the CLI and
/// every test allocator. `-Dalloc-trace-frames` sets it, as
/// agent-guides/testing.md describes.
// SAFETY: `build` assigns this first, before any helper that reads it runs.
var alloc_options: *std.Build.Module = undefined;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const alloc_values = namedOptions(b, "allocation options");
    alloc_values.addOption(usize, "trace_frames", b.option(
        usize,
        "alloc-trace-frames",
        "Allocation stack-trace frames recorded by the Debug CLI and every test allocator (default 0)",
    ) orelse 0);
    alloc_options = alloc_values.createModule();
    const git_tsan = b.option(bool, "git-tsan", "Instrument the executable and Git extension for the Docker TSan gate") orelse false;
    const runtime_linkage: ?std.builtin.LinkMode =
        if (target.result.os.tag == .linux) .dynamic else null;
    const minish = b.dependency("minish", .{}).module("minish");
    const native = createNativeModules(b, target, optimize, .public);
    const native_abi = native.abi;

    const runtime_options = namedOptions(b, "runtime options");
    runtime_options.addOption(usize, "default_worker_count", 1);
    runtime_options.addOption(bool, "instrument_root_execution", false);

    const native_sdk = native.sdk;
    const internal_mod = b.createModule(.{
        .root_source_file = b.path("src/internal.zig"),
        .target = target,
        .optimize = optimize,
    });
    configureRuntime(internal_mod, native_abi, native_sdk, runtime_options);
    internal_mod.sanitize_thread = git_tsan;
    const native_sample = native.sample;
    const native_instance = native.instance;

    const fixture = native_build.addExtension(b, .{
        .name = "sample",
        .root_source_file = b.path("test/native/sample.zig"),
        .target = target,
        .optimize = optimize,
        .ecl_native = native_sdk,
    });
    fixture.root_module.link_libc = true;
    const fixture_install = native_build.installExtension(b, fixture, "native-fixture");
    const sample_fixture_step = b.step("native-sample-fixture", "Build the sample native extension for CLI memory checks");
    sample_fixture_step.dependOn(fixture_install);
    const native_fixture_step = b.step("native-fixture", "Build the native SDK fixture artifacts");
    native_fixture_step.dependOn(fixture_install);
    const fixture_files = b.addWriteFiles();
    _ = fixture_files.addCopyFile(fixture.getEmittedBin(), "sample.eclmod");
    for ([_][]const u8{ "portprobe", "foreignport" }) |name| {
        const options = namedOptions(b, b.fmt("{s} port fixture options", .{name}));
        options.addOption([]const u8, "module_name", name);
        const port_fixture = native_build.addExtension(b, .{
            .name = name,
            .root_source_file = b.path("test/native/ports.zig"),
            .target = target,
            .optimize = optimize,
            .ecl_native = native_sdk,
        });
        port_fixture.root_module.addOptions("port_fixture_options", options);
        port_fixture.root_module.link_libc = true;
        native_fixture_step.dependOn(native_build.installExtension(b, port_fixture, "native-fixture"));
        _ = fixture_files.addCopyFile(port_fixture.getEmittedBin(), b.fmt("{s}.eclmod", .{name}));
    }
    const tutorial = native_build.addExtension(b, .{
        .name = "tutorial",
        .root_source_file = b.path("test/native/tutorial.zig"),
        .target = target,
        .optimize = optimize,
        .ecl_native = native_sdk,
    });
    tutorial.root_module.link_libc = true;
    native_fixture_step.dependOn(native_build.installExtension(b, tutorial, "native-fixture"));
    _ = fixture_files.addCopyFile(tutorial.getEmittedBin(), "tutorial.eclmod");
    // The instance probe and two separately loaded modules from the same
    // source: one with only a cooperative resource, and one whose resources
    // are issued by an instance foreign to the probe's.
    for ([_]struct { library: []const u8, module: []const u8, root: []const u8 }{
        .{ .library = "instanceprobe", .module = "instanceprobe", .root = "test/native/instance_dynamic.zig" },
        .{ .library = "cooperativeprobe", .module = "cooperative.probe", .root = "test/native/cooperative_dynamic.zig" },
        .{ .library = "loanforeign", .module = "loanforeign", .root = "test/native/loanforeign_dynamic.zig" },
    }) |probe| {
        const instance_fixture = native_build.addExtension(b, .{
            .name = probe.library,
            .root_source_file = b.path(probe.root),
            .target = target,
            .optimize = optimize,
            .ecl_native = native_sdk,
        });
        instance_fixture.root_module.link_libc = true;
        native_fixture_step.dependOn(native_build.installExtension(b, instance_fixture, "native-fixture"));
        _ = fixture_files.addCopyFile(instance_fixture.getEmittedBin(), b.fmt("{s}.eclmod", .{probe.module}));
    }
    const native_fixture_options = namedOptions(b, "native fixture options");
    native_fixture_options.addOptionPathDirectory(
        "directory",
        fixture_files.getDirectory(),
    );
    const archive_fixture_options = namedOptions(b, "archive fixture options");
    archive_fixture_options.addOption([]const u8, "empty", @embedFile("test/fixtures/archive/empty.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "valid", @embedFile("test/fixtures/archive/valid.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "pax", @embedFile("test/fixtures/archive/pax.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "gnu_long_name", @embedFile("test/fixtures/archive/gnu-long-name.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "absolute_path", @embedFile("test/fixtures/archive/absolute-path.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "parent_path", @embedFile("test/fixtures/archive/parent-path.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "symlink", @embedFile("test/fixtures/archive/symlink.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "hardlink", @embedFile("test/fixtures/archive/hardlink.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "char_device", @embedFile("test/fixtures/archive/char-device.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "block_device", @embedFile("test/fixtures/archive/block-device.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "fifo", @embedFile("test/fixtures/archive/fifo.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "duplicate", @embedFile("test/fixtures/archive/duplicate.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "oversized", @embedFile("test/fixtures/archive/oversized.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "malformed_tar", @embedFile("test/fixtures/archive/malformed-tar.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "malformed_pax", @embedFile("test/fixtures/archive/malformed-pax.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "malformed", @embedFile("test/fixtures/archive/malformed.tgz.hex"));
    archive_fixture_options.addOption([]const u8, "long_path", "pkg/" ++ (&@as([110]u8, @splat('s'))) ++ ".ecl");

    const malformed_defects = [_][]const u8{
        "wrong-name",
        "abi-version",
        "descriptor-size",
        "duplicate-word",
        "missing-doc",
        "entry-failure",
        "entry-size",
        "invalid-effect",
        "unsupported-capability",
        "invalid-continuation",
        "unknown-entry-status",
        "stride-overread",
        "unknown-result",
        "result-size",
        "unknown-failure-kind",
        "unknown-scalar-kind",
        "scalar-size",
        "oversized-scalar",
        "invalid-utf8-scalar",
        "partial-complete",
        "undeclared-yield",
        "consume-without-state",
    };
    for (malformed_defects) |defect| {
        const malformed_options = namedOptions(b, b.fmt("malformed {s} options", .{defect}));
        malformed_options.addOption([]const u8, "defect", defect);
        const malformed_module = b.createModule(.{
            .root_source_file = b.path("test/native/malformed.zig"),
            .target = target,
            .optimize = optimize,
        });
        malformed_module.addImport("native-abi", native_abi);
        malformed_module.addOptions("malformed_options", malformed_options);
        const malformed = b.addLibrary(.{
            .name = "sample",
            .root_module = malformed_module,
            .linkage = .dynamic,
        });
        const install = b.addInstallFileWithDir(
            malformed.getEmittedBin(),
            .{ .custom = b.fmt("native-fixture/{s}", .{defect}) },
            "sample.eclmod",
        );
        native_fixture_step.dependOn(&install.step);
        _ = fixture_files.addCopyFile(
            malformed.getEmittedBin(),
            b.fmt("{s}/sample.eclmod", .{defect}),
        );
    }

    const negative_cases = [_]struct { file: []const u8, message: []const u8 }{
        .{ .file = "activity_finish_output", .message = "ecl-native: activity finishes resource byte inputs" },
        .{ .file = "activity_stop_input", .message = "ecl-native: activity stops resource byte outputs" },
        .{ .file = "rejected_open_resource_authority", .message = "no field or member function named 'builder' in 'ports.RejectedOpen'" },
        .{ .file = "resource_kind_state", .message = "ecl-native: resource observation requires a declared Port type" },
        .{ .file = "cooperative_prepared_failure", .message = "no field or member function named 'preparedFailure' in 'ports.Cooperative'" },
        .{ .file = "finalizer_resource_lease", .message = "no field or member function named 'initializationResource' in 'ports.Finalizer'" },
        .{ .file = "rejected_open_clock_authority", .message = "no field or member function named 'monotonicMilliseconds' in 'ports.RejectedOpen'" },
        .{ .file = "rejected_open_child_authority", .message = "no field or member function named 'child' in 'ports.RejectedErrorDataBuilder'" },
        .{ .file = "invalid_instance_callbacks", .message = "ecl-native: invalid instance lifecycle signatures" },
        .{ .file = "cooperative_blocking_endpoint", .message = "no field or member function named 'endpoint' in 'ports.Cooperative'" },
        .{ .file = "cooperative_commit_authority", .message = "no field or member function named 'beginCommit' in 'ports.Cooperative'" },
        .{ .file = "invalid_qualified_module", .message = "ecl-native: module name must contain nonempty identifier segments" },
        .{ .file = "overload_duplicate_resource", .message = "ecl-native: operation selector repeats a resource kind" },
        .{ .file = "overload_undeclared_resource", .message = "ecl-native: registered capability requires a declared port" },
        .{ .file = "diagnostic_child_creation", .message = "no field or member function named 'child' in 'ports.ErrorDataBuilder'" },
        .{ .file = "cooperative_diagnostic_child_creation", .message = "no field or member function named 'child' in 'ports.CooperativeErrorDataBuilder'" },
        .{ .file = "finalizer_child_creation", .message = "no field or member function named 'child' in 'ports.FinalizerBuilder'" },
        .{ .file = "activity_construction_authority", .message = "no field or member function named 'builder' in 'ports.Activity'" },
        .{ .file = "shutdown_stream_authority", .message = "no field or member function named 'endpoint' in 'ports.Shutdown'" },
        .{ .file = "activity_duplicate_endpoints", .message = "ecl-native: resource endpoints belong to one activity" },
        .{ .file = "invalid_cooperative_handler", .message = "ecl-native: cooperative initialization requires cooperative context" },
        .{ .file = "missing_port_recovery", .message = "ecl-native: recoverable cancellation requires fn cancelOperation(*State, Lane) void" },
        .{ .file = "wrong_controller_direction", .message = "has no member named 'read'" },
        .{ .file = "resource_operation_endpoint", .message = "port: operation endpoints must belong to the exchange" },
        .{ .file = "invalid_port_lanes", .message = "ecl-native: Port Lane values must be contiguous from zero" },
        .{ .file = "invalid_port_callbacks", .message = "ecl-native: Port callbacks have invalid signatures" },
        .{ .file = "undeclared_port", .message = "ecl-native: registered capability requires a declared port" },
        .{ .file = "retained_port_candidate", .message = "ecl-native: Reschedule State cannot embed an ephemeral capability" },
        .{ .file = "no_call_parameter", .message = "ecl-native: callback first parameter must be *ecl.Call(\"inputs -- outputs\")" },
        .{ .file = "wrong_return_type", .message = "ecl-native: callback return type must be ecl.CallbackResult" },
        .{ .file = "generic_callback", .message = "ecl-native: callback must be non-generic and non-variadic" },
        .{ .file = "malformed_effect", .message = "ecl-native: effect must contain exactly one -- separator" },
        .{ .file = "partial_effect", .message = "ecl-native: effect rows are exact; `...` is not a native slot" },
        .{ .file = "output_arity_mismatch", .message = "ecl-native: complete output arity does not match the declared effect" },
        .{ .file = "unknown_capability", .message = "ecl-native: callback parameter is not a supported capability" },
        .{ .file = "duplicate_word", .message = "ecl-native: module contains a duplicate word name" },
        .{ .file = "empty_doc", .message = "ecl-native: word documentation must not be empty" },
    };
    const native_negative_step = b.step(
        "test-native-sdk-negative",
        "Check native SDK compile-time rejections",
    );
    for (negative_cases) |case| {
        const negative_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("test/native/negative/{s}.zig", .{case.file})),
            .target = target,
            .optimize = optimize,
        });
        negative_module.addImport("ecl-native", native_sdk);
        const negative = b.addObject(.{
            .name = b.fmt("native-negative-{s}", .{case.file}),
            .root_module = negative_module,
        });
        negative.expect_errors = .{ .contains = case.message };
        native_negative_step.dependOn(&negative.step);
    }

    // Debug info costs about a quarter of a release compile, because LLVM
    // processes it in every pass, and it costs nothing at run time. `-fstrip`
    // also removes the symbol table, so a release binary meant for profiling,
    // sanitizers, or Memcheck must be built with `-Dstrip=false`. Only the CLI
    // is stripped. Tests and tools keep their symbols.
    const strip = b.option(
        bool,
        "strip",
        "Omit debug info and symbols from the CLI (default: on for release modes without -Dgit-tsan)",
    ) orelse (optimize != .debug and !git_tsan);
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = git_tsan,
        .strip = strip,
    });
    const apps = b.option(bool, "apps", "Build and install maintained applications and their native extensions") orelse true;
    const git_extension: ?*std.Build.Step.Compile = if (apps) extension: {
        const libgit2 = b.lazyDependency("libgit2", .{ .target = target, .optimize = optimize, .@"enable-ssh" = false, .@"tls-backend" = .mbedtls }) orelse break :extension null;
        const ordinary_git = native_build.addExtension(b, .{
            .name = "git",
            .root_source_file = b.path("extensions/git/git.zig"),
            .target = target,
            .optimize = optimize,
            .ecl_native = native_sdk,
        });
        const git_source = ordinary_git.root_module;
        git_source.link_libc = true;
        git_source.pic = true;
        git_source.sanitize_thread = git_tsan;
        git_source.addIncludePath(b.path("extensions/git"));
        const snapshot_header = b.addTranslateC(.{
            .root_source_file = b.path("extensions/git/snapshot.h"),
            .target = target,
            .optimize = optimize,
        });
        git_source.addImport("c", snapshot_header.createModule());
        git_source.addIncludePath(libgit2.artifact("git2").getEmittedIncludeTree());
        git_source.addCSourceFile(.{ .file = b.path("extensions/git/snapshot.c"), .flags = &.{ "-std=c11", "-D_POSIX_C_SOURCE=200809L", "-Wall", "-Wextra", "-Werror" } });
        const git_extension = if (git_tsan) instrumented: {
            // First compile the instrumented code into an object, and then
            // link the shared library without another TSan runtime. Otherwise
            // Zig bundles a second runtime whose static TLS dlopen cannot
            // allocate. The executable exports the only runtime, which tracks
            // all instrumented threads and loaded code.
            const object = b.addObject(.{ .name = "git-instrumented", .root_module = git_source });
            object.use_llvm = true;
            object.linkage = .dynamic;
            const linker = b.createModule(.{ .target = target, .optimize = optimize, .sanitize_thread = false });
            linker.addObject(object);
            break :instrumented b.addLibrary(.{ .name = "git", .root_module = linker, .linkage = .dynamic });
        } else ordinary_git;
        git_extension.root_module.linkLibrary(libgit2.artifact("git2"));
        break :extension git_extension;
    } else null;
    const git_extension_step = b.step("git-extension", "Build the SDK-only HTTPS Git snapshot extension");
    if (git_extension) |extension| git_extension_step.dependOn(native_build.installExtension(b, extension, "extensions/git"));
    exe_mod.addImport("ecl-internal", internal_mod);
    exe_mod.addImport("alloc_options", alloc_options);
    const exe = b.addExecutable(.{
        .name = "ecl",
        .root_module = exe_mod,
        .linkage = runtime_linkage,
    });
    if (git_tsan) {
        exe.use_llvm = true;
        exe.use_lld = true;
        exe.rdynamic = true;
        // The loaded C backend needs the atomic interface archive member even
        // when the interpreter's own instrumentation does not reference it.
        exe.forceUndefinedSymbol("__tsan_atomic32_load");
    }
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);
    var git_native_run: ?*std.Build.Step = null;
    var pkg_fetch_run: ?*std.Build.Step = null;
    var pkg_git_run: ?*std.Build.Step = null;
    if (git_extension) |extension| {
        b.installDirectory(.{
            .source_dir = b.path("apps/pkg/src"),
            .install_dir = .prefix,
            .install_subdir = "share/ecl/apps/pkg/src",
        });
        b.installFile("apps/pkg/main.ecl", "share/ecl/apps/pkg/main.ecl");
        b.getInstallStep().dependOn(native_build.installExtension(b, extension, "share/ecl/apps/pkg"));
        const pkg_git_acceptance = addCheckCommand(b, "pkg git acceptance", .always);
        pkg_git_acceptance.addArgs(&.{ "python3", "test/package_git_application.py" });
        pkg_git_acceptance.addArtifactArg(exe);
        pkg_git_acceptance.addArtifactArg(extension);
        pkg_git_run = &pkg_git_acceptance.step;
        b.step("test-pkg-git", "Run installed package commands, mixed sources, and portable-lock reproduction in ECL").dependOn(&pkg_git_acceptance.step);
        const git_native_acceptance = addCheckCommand(b, "git extension acceptance", .always);
        git_native_acceptance.addArgs(&.{ "python3", "test/git_extension.py" });
        git_native_acceptance.addArtifactArg(exe);
        git_native_acceptance.addArtifactArg(extension);
        const git_native_step = b.step("test-git-extension", "Verify the standalone Git snapshot port over controlled HTTPS");
        git_native_step.dependOn(&git_native_acceptance.step);
        const pkg_fetch_acceptance = addCheckCommand(b, "pkg fetch acceptance", .always);
        pkg_fetch_acceptance.addArgs(&.{ "python3", "test/git_extension.py" });
        pkg_fetch_acceptance.addArtifactArg(exe);
        pkg_fetch_acceptance.addArtifactArg(extension);
        pkg_fetch_acceptance.addArg("--application");
        pkg_fetch_acceptance.addFileArg(b.path("apps/pkg/test/acceptance/fetch.ecl"));
        git_native_run = &git_native_acceptance.step;
        pkg_fetch_run = &pkg_fetch_acceptance.step;
        const pkg_fetch_step = b.step("test-pkg-fetch", "Run ECL application fetch assertions against a controlled HTTPS Git server");
        pkg_fetch_step.dependOn(&pkg_fetch_acceptance.step);
    }
    b.installFile("THIRD_PARTY_NOTICES.md", "share/doc/ecl/THIRD_PARTY_NOTICES.md");
    const native_runtime_options = namedOptions(b, "native runtime options");
    // This option holds the installed path instead of the emitted binary,
    // because an emitted path makes every test compile that imports these
    // options wait for the CLI to link. An untracked path adds no build
    // dependency, so each run of such a test depends on `install_exe`
    // instead.
    native_runtime_options.addOptionPathUntracked("ecl_exe", .{ .relative = .{
        .base = .install_bin,
        .sub_path = exe.out_filename,
    } });
    native_runtime_options.addOptionPathDirectory(
        "fixture_dir",
        fixture_files.getDirectory(),
    );

    // A loopback HTTP fixture for the tests of the http module that need a
    // server.
    const http_fixture_mod = b.createModule(.{
        .root_source_file = b.path("test/http_fixture_server.zig"),
        .target = target,
        .optimize = optimize,
    });
    const http_fixture = b.addExecutable(.{
        .name = "ecl-http-fixture",
        .root_module = http_fixture_mod,
    });
    const http_fixture_options = namedOptions(b, "http fixture options");
    http_fixture_options.addOptionPath("server_exe", http_fixture.getEmittedBin());

    // A self-contained child executable for the process-port tests. Every
    // caller receives its emitted absolute path through build options, so no
    // test searches PATH or invokes a shell.
    const process_fixture_mod = b.createModule(.{
        .root_source_file = b.path("test/process_fixture.zig"),
        .target = target,
        .optimize = optimize,
    });
    const process_fixture = b.addExecutable(.{
        .name = "ecl-process-fixture",
        .root_module = process_fixture_mod,
    });
    const process_fixture_options = namedOptions(b, "process fixture options");
    process_fixture_options.addOptionPath("process_exe", process_fixture.getEmittedBin());

    // A self-contained HTTPS and package fixture. The test process receives
    // every path explicitly. The fixture binds only to loopback, and it
    // generates its deterministic package graph after it learns the port that
    // the OS selected.
    const pkg_fixture_options = namedOptions(b, "pkg fixture options");
    pkg_fixture_options.addOptionPath("server_script", b.path("test/pkg_https_fixture.py"));
    pkg_fixture_options.addOptionPath("ca_file", b.path("test/fixtures/pkg/ca.pem"));
    pkg_fixture_options.addOptionPath("server_cert", b.path("test/fixtures/pkg/server.pem"));
    pkg_fixture_options.addOptionPath("server_key", b.path("test/fixtures/pkg/server-key.pem"));

    const repl_tests = addCheckCommand(b, "repl expect", .always);
    repl_tests.addArg("expect");
    repl_tests.addFileArg(b.path("test/repl.exp"));
    repl_tests.addArtifactArg(exe);
    const repl_step = b.step("test-repl", "Run the real REPL under a PTY");
    repl_step.dependOn(&repl_tests.step);

    const test_imports = [_]std.Build.Module.Import{
        .{ .name = "minish", .module = minish },
        .{ .name = "native-sample", .module = native_sample },
        .{ .name = "native-instance", .module = native_instance },
    };
    const host_fixture_inputs = [_]FixtureInput{
        .{ .name = "native_fixture_options", .options = native_fixture_options },
        .{ .name = "archive_fixture_options", .options = archive_fixture_options },
        .{ .name = "process_fixture_options", .options = process_fixture_options },
    };
    const test_fixture_inputs = host_fixture_inputs ++ [_]FixtureInput{
        .{ .name = "native_runtime_options", .options = native_runtime_options },
        .{ .name = "http_fixture_options", .options = http_fixture_options },
        .{ .name = "pkg_fixture_options", .options = pkg_fixture_options },
    };

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/internal.zig"),
        .target = target,
        .optimize = optimize,
    });
    configureRuntime(test_mod, native_abi, native_sdk, runtime_options);
    addTestInputs(test_mod, &test_imports, &test_fixture_inputs);
    const tests = addEclTest(b, .{ .root_module = test_mod });
    tests.linkage = runtime_linkage;
    const run_tests = addTestRun(b, tests);
    run_tests.step.dependOn(&fixture_files.step);
    run_tests.step.dependOn(&install_exe.step);
    const test_step = b.step("test", "Run the ecl test suite");
    test_step.dependOn(&run_tests.step);
    if (git_native_run) |step| test_step.dependOn(step);
    if (pkg_fetch_run) |step| test_step.dependOn(step);
    if (pkg_git_run) |step| test_step.dependOn(step);
    test_step.dependOn(native_negative_step);
    const run_ecl_tests = addCheckCommand(b, "ecl test", .always);
    run_ecl_tests.addArtifactArg(exe);
    run_ecl_tests.addArg("test");
    run_ecl_tests.setCwd(b.path("test/stdlib-tests"));
    const ecl_test_step = b.step(
        "test-ecl",
        "Run the first-class ECL test suite",
    );
    ecl_test_step.dependOn(&run_ecl_tests.step);
    test_step.dependOn(&run_ecl_tests.step);
    // The application's directory is the project its policy tests run in.
    const run_pkg_tests = addCheckCommand(b, "ecl pkg tests", .always);
    run_pkg_tests.addArtifactArg(exe);
    run_pkg_tests.addArg("test");
    run_pkg_tests.setCwd(b.path("apps/pkg"));
    const pkg_test_step = b.step("test-pkg-app", "Run package application policy through ECL's built-in test runner");
    pkg_test_step.dependOn(&run_pkg_tests.step);
    test_step.dependOn(&run_pkg_tests.step);
    // Installation and the command workflow each work in a fresh build-owned
    // temporary directory and find the application's modules on ECL_PATH.
    // Full installation verification repeatedly inspects archives, so it
    // stays outside the fast precommit policy-test tier. The application
    // resolves relative cache and temporary settings against the working
    // directory, which keeps every write out of the caller's real cache.
    const run_pkg_install = addPkgAcceptance(b, exe, "ecl pkg install acceptance", "pkg.test.install.run");
    const pkg_install_step = b.step("test-pkg-install", "Run offline installation, lock selection, and verification acceptance in ECL");
    pkg_install_step.dependOn(&run_pkg_install.step);
    test_step.dependOn(&run_pkg_install.step);
    const pkg_command_acceptance = addPkgAcceptance(b, exe, "ecl pkg command acceptance", "pkg.test.command.run");
    pkg_command_acceptance.setEnvironmentVariable("ECL_CACHE", "cache");
    pkg_command_acceptance.setEnvironmentVariable("TMPDIR", ".");
    const pkg_command_step = b.step("test-pkg-application", "Run the package application's command acceptance through ECL tests");
    pkg_command_step.dependOn(&pkg_command_acceptance.step);
    test_step.dependOn(&pkg_command_acceptance.step);
    const native_runtime_tests = addEclTest(b, .{
        .root_module = test_mod,
        .filters = &.{ "native:", "concurrency: native shutdown" },
    });
    native_runtime_tests.linkage = runtime_linkage;
    const run_native_runtime_tests = addTestRun(b, native_runtime_tests);
    run_native_runtime_tests.step.dependOn(&fixture_files.step);
    run_native_runtime_tests.step.dependOn(&install_exe.step);
    const native_runtime_step = b.step(
        "test-native-runtime",
        "Run native loader and transactional-call tests",
    );
    native_runtime_step.dependOn(&run_native_runtime_tests.step);
    const port_filter = b.option([]const u8, "port-test-filter", "Run matching public port behavior tests");
    const port_tests = addEclTest(b, .{ .root_module = test_mod, .filters = if (port_filter) |filter| &.{filter} else &.{ "process:", "net:", "native:", "port_message.test.", "heap.test.port" } });
    port_tests.linkage = runtime_linkage;
    const run_port_tests = addTestRun(b, port_tests);
    run_port_tests.step.dependOn(&fixture_files.step);
    run_port_tests.step.dependOn(&install_exe.step);
    b.step("test-ports", "Run shared process, network, and native port behavior").dependOn(&run_port_tests.step);
    const native_acceptance_mod = b.createModule(.{
        .root_source_file = b.path("test/native_runtime.zig"),
        .target = target,
        .optimize = optimize,
    });
    native_acceptance_mod.addOptions("native_runtime_options", native_runtime_options);
    const native_acceptance_tests = addEclTest(b, .{ .root_module = native_acceptance_mod });
    const run_native_acceptance = addTestRun(b, native_acceptance_tests);
    run_native_acceptance.step.dependOn(&fixture_files.step);
    run_native_acceptance.step.dependOn(&install_exe.step);
    const native_acceptance_step = b.step(
        "test-native-acceptance",
        "Run the standalone native CLI acceptance tests",
    );
    native_acceptance_step.dependOn(&run_native_acceptance.step);
    native_runtime_step.dependOn(&run_native_acceptance.step);

    const fuzz_targets = [_]struct {
        step_name: []const u8,
        test_name: []const u8,
        description: []const u8,
    }{
        .{
            .step_name = "fuzz-render-cursor",
            .test_name = "fuzz: moved render cursor preserves its inline first action",
            .description = "Fuzz RenderCursor relocation with an inline first action",
        },
        .{
            .step_name = "fuzz-reader",
            .test_name = "fuzz: reader accepts arbitrary bounded input",
            .description = "Fuzz bounded reader input",
        },
        .{
            .step_name = "fuzz-formatter",
            .test_name = "fuzz: formatter is idempotent for every accepted source",
            .description = "Fuzz formatter acceptance and idempotence",
        },
        .{
            .step_name = "fuzz-editor",
            .test_name = "fuzz: editor action traces preserve scalar boundaries and ownership",
            .description = "Fuzz editor actions and owned-line transitions",
        },
        .{
            .step_name = "fuzz-completion",
            .test_name = "fuzz: completion survives prefixes definitions and reloads",
            .description = "Fuzz completion across live mutation and reloads",
        },
        .{
            .step_name = "fuzz-history",
            .test_name = "fuzz: history parsing merging and corruption preservation",
            .description = "Fuzz history parsing, merging, and corruption handling",
        },
        .{
            .step_name = "fuzz-pending",
            .test_name = "fuzz: pending submission accumulates lines and lexical state",
            .description = "Fuzz pending-submission accumulation and incremental lexical state",
        },
        .{
            .step_name = "fuzz-scheduler",
            .test_name = "fuzz: real scheduler publication cancellation and join traces settle",
            .description = "Fuzz production scheduler publication and cancellation traces",
        },
        .{
            .step_name = "fuzz-native-descriptor",
            .test_name = "fuzz: native descriptor metadata never escapes validation",
            .description = "Fuzz bounded native descriptor metadata",
        },
        .{
            .step_name = "fuzz-native-call",
            .test_name = "fuzz: native call transactions stay atomic under yield and cancellation",
            .description = "Fuzz native call transaction completion, yield, failure, and cancellation",
        },
    };
    const fuzz_step = b.step(
        "fuzz",
        "Run every fuzz seed corpus; use the named fuzz-* steps for bounded campaigns",
    );
    var fuzz_campaign_steps: [fuzz_targets.len]*std.Build.Step = undefined;
    for (fuzz_targets, 0..) |fuzz_target, index| {
        const fuzz_mod = b.createModule(.{
            .root_source_file = b.path("src/fuzz_root.zig"),
            .target = target,
            .optimize = optimize,
            // Zig 0.16.0's bundled fuzz runner passes builtin.StackTrace to
            // std.debug.writeStackTrace when error-return tracing is enabled,
            // and the types do not match. This setting disables only that
            // runner path until the upstream mismatch is fixed. Panics and
            // sanitizer crashes still keep their diagnostics.
            .error_tracing = false,
        });
        configureRuntime(fuzz_mod, native_abi, native_sdk, runtime_options);
        fuzz_mod.addOptions("native_runtime_options", native_runtime_options);
        const fuzz_tests = b.addTest(.{
            .root_module = fuzz_mod,
            .filters = &.{fuzz_target.test_name},
        });
        fuzz_tests.linkage = runtime_linkage;
        // Zig 0.16's x86_64 self-hosted backend accepts -ffuzz but emits an
        // empty sanitizer-coverage PC table. Therefore the build selects the
        // LLVM backend, which provides coverage, instead of letting a campaign
        // silently run an uninstrumented executable.
        fuzz_tests.use_llvm = true;
        const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
        run_fuzz_tests.step.dependOn(&fixture_files.step);
        run_fuzz_tests.step.dependOn(&install_exe.step);
        fuzz_step.dependOn(&run_fuzz_tests.step);
        const campaign_step = b.step(fuzz_target.step_name, fuzz_target.description);
        campaign_step.dependOn(&run_fuzz_tests.step);
        fuzz_campaign_steps[index] = campaign_step;
    }

    const oom_mod = b.createModule(.{
        .root_source_file = b.path("src/oom_root.zig"),
        .target = target,
        .optimize = .safe,
    });
    configureRuntime(oom_mod, native_abi, native_sdk, runtime_options);
    addTestInputs(oom_mod, &.{.{ .name = "native-instance", .module = native_instance }}, &host_fixture_inputs);
    const oom_tests = addEclTest(b, .{
        .root_module = oom_mod,
        // The build compiles one stable artifact for every OOM family. The
        // selection at run time, below, keeps the family and ordinal shards
        // independent without changing the compiler command or its cache
        // key.
        .filters = &.{"oom:"},
    });
    oom_tests.linkage = runtime_linkage;
    const oom_surface_filter = b.option(
        []const u8,
        "oom-filter",
        "Run OOM tests whose names contain this substring",
    ) orelse "oom: standard-library and host:";
    const run_core_oom_tests = addTestRun(b, oom_tests);
    run_core_oom_tests.setEnvironmentVariable("ECL_OOM_FILTER", "oom: core:");
    run_core_oom_tests.step.dependOn(&fixture_files.step);
    const run_surface_oom_tests = addTestRun(b, oom_tests);
    run_surface_oom_tests.setEnvironmentVariable("ECL_OOM_FILTER", oom_surface_filter);
    run_surface_oom_tests.step.dependOn(&fixture_files.step);

    const oom_compile_step = b.step(
        "test-oom-compile",
        "Compile the shared initialized-Session OOM test artifact (ReleaseSafe)",
    );
    oom_compile_step.dependOn(&oom_tests.step);
    oom_compile_step.dependOn(&fixture_files.step);

    const oom_core_step = b.step(
        "test-oom-core",
        "Exhaust core initialized-Session allocation failures (ReleaseSafe)",
    );
    oom_core_step.dependOn(&run_core_oom_tests.step);
    const oom_surfaces_step = b.step(
        "test-oom-surfaces",
        "Exhaust standard-library and host allocation failures (ReleaseSafe)",
    );
    oom_surfaces_step.dependOn(&run_surface_oom_tests.step);
    const oom_step = b.step(
        "test-oom",
        "Exhaust initialized-session allocation failures in parallel (ReleaseSafe)",
    );
    oom_step.dependOn(oom_core_step);
    oom_step.dependOn(oom_surfaces_step);

    const audit_mod = b.createModule(.{
        .root_source_file = b.path("src/source_audit.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    const audit_options = namedOptions(b, "audit options");
    audit_options.addOption([:0]const u8, "git_extension_source", @embedFile("extensions/git/git.zig"));
    audit_options.addOption([:0]const u8, "proc_extension_source", @embedFile("extensions/proc/proc.zig"));
    audit_options.addOption([:0]const u8, "net_extension_source", @embedFile("extensions/net/net.zig"));

    audit_options.addOption(
        []const u8,
        "formal_values",
        @embedFile("design/formal/values.pant"),
    );
    audit_options.addOption(
        []const u8,
        "interpreter_doc",
        @embedFile("design/INTERPRETER.md"),
    );
    audit_mod.addOptions("source_audit_options", audit_options);
    const audit_exe = b.addExecutable(.{ .name = "ecl-source-audit", .root_module = audit_mod });
    const run_audit = addCheckCommand(b, "source audit", .always);
    run_audit.addArtifactArg(audit_exe);
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/bench_kernels.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("ecl-internal", internal_mod);
    bench_mod.link_libc = true;
    const bench_exe = b.addExecutable(.{ .name = "ecl-bench-kernels", .root_module = bench_mod });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step(
        "bench-kernels",
        "Characterize the typed kernel seam (select a mode with -Doptimize)",
    );
    bench_step.dependOn(&run_bench.step);

    const workdriver_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/bench_workdrivers.zig"),
        .target = target,
        .optimize = optimize,
    });
    workdriver_bench_mod.addImport("ecl-internal", internal_mod);
    workdriver_bench_mod.link_libc = true;
    const workdriver_bench_exe = b.addExecutable(.{
        .name = "ecl-bench-workdrivers",
        .root_module = workdriver_bench_mod,
    });
    const run_workdriver_timing = b.addRunArtifact(workdriver_bench_exe);
    run_workdriver_timing.addArg("--timing");
    run_workdriver_timing.addPassthruArgs();

    const instrumented_options = namedOptions(b, "instrumented runtime options");
    instrumented_options.addOption(usize, "default_worker_count", 1);
    instrumented_options.addOption(bool, "instrument_root_execution", true);
    const instrumented_ecl = b.createModule(.{
        .root_source_file = b.path("src/internal.zig"),
        .target = target,
        .optimize = optimize,
    });
    configureRuntime(instrumented_ecl, native_abi, native_sdk, instrumented_options);
    const workdriver_counter_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/bench_workdrivers.zig"),
        .target = target,
        .optimize = optimize,
    });
    workdriver_counter_mod.addImport("ecl-internal", instrumented_ecl);
    workdriver_counter_mod.link_libc = true;
    const workdriver_counter_exe = b.addExecutable(.{
        .name = "ecl-bench-workdriver-counters",
        .root_module = workdriver_counter_mod,
    });
    const run_workdriver_counters = b.addRunArtifact(workdriver_counter_exe);
    run_workdriver_counters.addArg("--counters");
    run_workdriver_counters.addPassthruArgs();
    run_workdriver_counters.step.dependOn(&run_workdriver_timing.step);
    const workdriver_bench_step = b.step(
        "bench-workdrivers",
        "Characterize WorkDriver and scheduler overhead (ReleaseSafe/ReleaseFast only)",
    );
    const build_workdriver_bench_step = b.step(
        "build-bench-workdrivers",
        "Install timing and counter artifacts without running measurements",
    );
    switch (optimize) {
        .safe, .fast => {
            workdriver_bench_step.dependOn(&run_workdriver_counters.step);
            build_workdriver_bench_step.dependOn(&b.addInstallArtifact(workdriver_bench_exe, .{}).step);
            build_workdriver_bench_step.dependOn(&b.addInstallArtifact(workdriver_counter_exe, .{}).step);
        },
        else => {
            const release_required = b.addFail(
                "WorkDriver benchmarks require -Doptimize=safe or fast",
            );
            workdriver_bench_step.dependOn(&release_required.step);
            build_workdriver_bench_step.dependOn(&release_required.step);
        },
    }

    const audit_step = b.step("source-audit", "Check source architecture");
    audit_step.dependOn(&run_audit.step);
    fuzz_step.dependOn(&run_audit.step);
    for (fuzz_campaign_steps) |campaign_step| campaign_step.dependOn(&run_audit.step);
    repl_step.dependOn(&run_audit.step);
    test_step.dependOn(&run_audit.step);
    oom_core_step.dependOn(&run_audit.step);
    oom_surfaces_step.dependOn(&run_audit.step);

    const e2e_options = namedOptions(b, "e2e options");
    e2e_options.addOptionPath("ecl_exe", exe.getEmittedBin());
    e2e_options.addOptionPath("process_exe", process_fixture.getEmittedBin());
    e2e_options.addOption(std.lang.Optimize, "optimize", optimize);
    e2e_options.addOptionPathDirectory(
        "native_fixture_dir",
        fixture_files.getDirectory(),
    );
    const e2e_mod = b.createModule(.{
        .root_source_file = b.path("test/e2e.zig"),
        .target = target,
        .optimize = optimize,
    });
    e2e_mod.addOptions("build_options", e2e_options);
    e2e_mod.addImport("minish", minish);
    const e2e_tests = addEclTest(b, .{ .root_module = e2e_mod });
    const run_e2e_tests = addTestRun(b, e2e_tests);
    run_e2e_tests.step.dependOn(&fixture_files.step);
    test_step.dependOn(&run_e2e_tests.step);
    // The same CLI acceptance run, as a named step, so that it can be run as a
    // gate on its own without building the whole suite.
    const e2e_step = b.step("test-e2e", "Run the CLI acceptance tests");
    e2e_step.dependOn(&run_e2e_tests.step);

    const scheduler_shell_mod = b.createModule(.{
        .root_source_file = b.path("test/scheduler_shell_property.zig"),
        .target = target,
        .optimize = optimize,
    });
    scheduler_shell_mod.addOptions("build_options", e2e_options);
    scheduler_shell_mod.addImport("minish", minish);
    const scheduler_shell_tests = addEclTest(b, .{ .root_module = scheduler_shell_mod });
    const run_scheduler_shell_tests = addTestRun(b, scheduler_shell_tests);
    const scheduler_shell_step = b.step(
        "test-scheduler-shell",
        "Run public executable scheduler properties",
    );
    scheduler_shell_step.dependOn(&run_scheduler_shell_tests.step);
    test_step.dependOn(&run_scheduler_shell_tests.step);
    // A filtered part of the same suite, for iterating on one area without
    // running the whole suite. Name fragments select tests by their fully
    // qualified names. For example, `zig build test-kernels` covers the
    // kernel, capability, idiom, and combinator tests.
    const kernel_slice_tests = addEclTest(b, .{
        .root_module = test_mod,
        .filters = &.{
            "typed kernels",
            "typed differential",
            "kernel",
            "leaf capabilities",
            "idiom",
            "combinator",
        },
    });
    kernel_slice_tests.linkage = runtime_linkage;
    const run_kernel_slice_tests = addTestRun(b, kernel_slice_tests);
    run_kernel_slice_tests.step.dependOn(&fixture_files.step);
    run_kernel_slice_tests.step.dependOn(&install_exe.step);
    const kernel_slice_step = b.step("test-kernels", "Run the kernel and capability test slice");
    kernel_slice_step.dependOn(&run_kernel_slice_tests.step);

    const worker_step = b.step("test-workers", "Run worker-sensitive Session tests at one and eight workers");
    const worker_eight_step = b.step(
        "test-workers-8",
        "Run worker-sensitive Session tests with eight workers",
    );
    for ([_]usize{ 1, 8 }) |worker_count| {
        const worker_test_mod = b.createModule(.{
            .root_source_file = b.path("src/internal.zig"),
            .target = target,
            .optimize = optimize,
        });
        const worker_options = namedOptions(b, b.fmt("{d}-worker runtime options", .{worker_count}));
        worker_options.addOption(usize, "default_worker_count", worker_count);
        worker_options.addOption(bool, "instrument_root_execution", false);
        configureRuntime(worker_test_mod, native_abi, native_sdk, worker_options);
        addTestInputs(worker_test_mod, &test_imports, &test_fixture_inputs);
        const worker_tests = addEclTest(b, .{
            .root_module = worker_test_mod,
            .filters = &.{"concurrency:"},
        });
        worker_tests.linkage = runtime_linkage;
        const run_worker_tests = addTestRun(b, worker_tests);
        run_worker_tests.step.dependOn(&fixture_files.step);
        run_worker_tests.step.dependOn(&install_exe.step);
        worker_step.dependOn(&run_worker_tests.step);
        if (worker_count == 8) worker_eight_step.dependOn(&run_worker_tests.step);
    }

    // The TSan suite tests only behavior that is actually threaded. The
    // ordinary suite already provides exhaustive property and allocator-failure
    // coverage. Instrumenting those single-threaded cases would turn this race
    // detector into a multi-minute stress test without adding race coverage.
    //
    // The TSan suite is built ReleaseSafe regardless of `-Doptimize`. Debug
    // code generation copies a tagged union's whole payload in order to read
    // its tag, so a tag check races with any thread that writes the payload.
    // As a result, TSan would report races that no optimized build contains.
    // Safety checks stay on. The fixed optimization mode applies to the whole
    // import graph, because the SDK also runs on native port threads.
    const tsan_supported = target.result.os.tag == .linux or target.result.os.tag == .macos;
    const tsan_native = createNativeModules(b, target, .safe, .private);
    const tsan_mod = b.createModule(.{
        .root_source_file = b.path("src/internal.zig"),
        .target = target,
        .optimize = .safe,
        .sanitize_thread = tsan_supported,
    });
    configureRuntime(tsan_mod, tsan_native.abi, tsan_native.sdk, runtime_options);
    const tsan_imports = [_]std.Build.Module.Import{
        .{ .name = "minish", .module = b.dependency("minish", .{ .optimize = .safe }).module("minish") },
        .{ .name = "native-sample", .module = tsan_native.sample },
        .{ .name = "native-instance", .module = tsan_native.instance },
    };
    addTestInputs(tsan_mod, &tsan_imports, &test_fixture_inputs);
    const tsan_tests = addEclTest(b, .{
        .root_module = tsan_mod,
        .filters = &.{
            "invocation effects:",
            "loader: maps load native artifacts through concurrent public requests",
            "concurrency:",
            "env: concurrent cell publication is lease-safe and TSan-clean",
            "env: concurrent readers writers and retirement reclaim production snapshots",
            "env: retirement claims coalesce descendant wakes and republish availability",
            "registry: concurrent commits are linearized without lost names",
            "session: mutation settlement is independent of a busy sole worker",
            "word cells: reloading a module under running tasks keeps live memory bounded",
            "word cells: redefinition under running tasks keeps live memory bounded",
            "native:",
            "tar: unpack preserves existing destinations and has one concurrent winner",
            "tar: unpack uses directory leases inside staged generations",
            "tar: read returns members as values without package rules",
            "pkg store: existing immutable entry wins concurrent install",
            "pkg store: concurrent catalog repairs publish complete metadata",
            "process:",
            "net:",
            "http server:",
            "http:",
            "clock:",
            "fs: recursive directory operations preserve containment and existing parents",
            "fs: advisory locks serialize mutations and release after cancellation",
            "fs: directory closure joins admitted descriptor leases",
            "fs: staging directories publish atomically and join descendant cleanup",
            "fs: staging closure joins concurrent and reused child groups",
            "fs: cold worker pools join scope-owned filesystem resources",
            "fs: incremental enumeration owns its cursor and joins staging closure",
            "fs: directory resources own confined descriptors and close with their scope",
            "fs: concurrent creates have exactly one winner and no staging residue",
            "fs: cancellation before commit leaves the destination unchanged",
            "fs: streaming publication enforces total limits and rollback",
            "fs: directory kinds and child errors retain public type precedence and context",
            "fs: concurrent symlink replacement cannot escape retained roots",
            "fs: open writers and lock waiters hold no admission permit",
            "fs: completed operations release admission before the next call",
            "fs: direct writers serialize chunks and preserve validation before admission",
            "fs: direct writer finalization joins admitted chunks",
            "tar: extraction applies the filesystem transfer limit and rolls back",
        },
    });
    tsan_tests.linkage = runtime_linkage;
    const run_tsan_tests = addTestRun(b, tsan_tests);
    run_tsan_tests.step.dependOn(&fixture_files.step);
    run_tsan_tests.step.dependOn(&install_exe.step);
    const tsan_step = b.step("test-tsan", "Run tests under ThreadSanitizer");
    tsan_step.dependOn(&run_tsan_tests.step);

    const differential_mod = b.createModule(.{
        .root_source_file = b.path("test/idiom_differential.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The differential test asserts that idiom recognition happened, and only
    // the instrumented runtime counts recognitions.
    differential_mod.addImport("ecl-internal", instrumented_ecl);
    const differential_tests = addEclTest(b, .{ .root_module = differential_mod });
    const run_differential = addTestRun(b, differential_tests);
    const differential_step = b.step("differential", "Compare automatic and generic idiom execution");
    differential_step.dependOn(&run_differential.step);

    const reference_options = namedOptions(b, "reference options");
    reference_options.addOptionPath("zig_exe", exe.getEmittedBin());
    const reference_mod = b.createModule(.{
        .root_source_file = b.path("test/reference_snapshots.zig"),
        .target = target,
        .optimize = optimize,
    });
    reference_mod.addOptions("reference_options", reference_options);
    const reference_tests = addEclTest(b, .{ .root_module = reference_mod });
    const run_reference_tests = addTestRun(b, reference_tests);
    const reference_step = b.step(
        "test-snapshots",
        "Check promoted Zig CLI behavior against reference snapshots",
    );
    reference_step.dependOn(&run_reference_tests.step);
    test_step.dependOn(&run_reference_tests.step);

    const acceptance_step = b.step(
        "acceptance",
        "Run the v1 terminal acceptance suite with a release binary",
    );
    if (optimize == .debug) {
        const release_required = b.addFail(
            "v1 acceptance requires a release binary; pass -Doptimize=safe or fast",
        );
        acceptance_step.dependOn(&release_required.step);
    } else {
        // GitHub Actions runs the workflow gates sequentially. The earlier
        // named CI gates already run the full behavioral, PTY, native,
        // worker-count, OOM, differential, TSan, and lint matrices, so running
        // them again here would add no evidence. This target runs only the
        // release acceptance assertions and the architecture audit that they
        // rely on.
        const acceptance_unit_tests = addEclTest(b, .{
            .root_module = test_mod,
            .filters = &.{"acceptance:"},
        });
        acceptance_unit_tests.linkage = runtime_linkage;
        const run_acceptance_unit_tests = addTestRun(b, acceptance_unit_tests);
        run_acceptance_unit_tests.step.dependOn(&fixture_files.step);
        run_acceptance_unit_tests.step.dependOn(&install_exe.step);

        const acceptance_e2e_tests = addEclTest(b, .{
            .root_module = e2e_mod,
            .filters = &.{
                "soul test executes the installed artifact",
                "e2e: pp and final stack display elide huge leaves",
            },
        });
        const run_acceptance_e2e_tests = addTestRun(b, acceptance_e2e_tests);
        run_acceptance_e2e_tests.step.dependOn(&fixture_files.step);

        acceptance_step.dependOn(&run_audit.step);
        acceptance_step.dependOn(&run_acceptance_unit_tests.step);
        acceptance_step.dependOn(&run_acceptance_e2e_tests.step);
    }

    // ── Tier 1: the local precommit gate ───────────────────────────────────
    //
    // `zig build test` takes about five minutes after a one-line change, and
    // a few high-volume tests take most of that time: the concurrency fan-in,
    // the typed differential, the dict-text update sweep, the cross-home
    // effect/TCO walk, the maximum-nesting formatter case, and the
    // twenty-thousand-deep recursion. None of those tests is the one that
    // catches an ordinary edit. Therefore a developer runs this tier on every
    // commit instead. Pull-request CI runs this tier in Debug and one complete
    // ReleaseSafe suite. The broader matrix of build types runs after merge,
    // and the release-candidate matrix runs the exhaustive OOM sweep over an
    // initialized Session and the full ReleaseFast suite.
    //
    // The tier deliberately separates *analysis* from *execution*. First, every
    // test root is semantically analyzed without code generation. As a result,
    // a stale API call anywhere, including in a test that this tier does not
    // run, fails locally instead of in CI. Then only the fast core is
    // executed.
    const analyzed_roots = [_]*std.Build.Module{
        test_mod,
        e2e_mod,
        native_acceptance_mod,
        differential_mod,
        reference_mod,
        oom_mod,
        scheduler_shell_mod,
    };
    const analysis_step = b.step(
        "check",
        "Semantically analyze every test root without running or linking it",
    );
    for (analyzed_roots) |analyzed| {
        const analysis = addEclTest(b, .{ .root_module = analyzed });
        // No step requests this artifact's binary, so the build only analyzes
        // it, and the expensive code generation and link stages never run.
        // This code must not set the runtime linkage, because pure-Zig test
        // roots have no shared library that could satisfy -dynamic.
        analysis_step.dependOn(&analysis.step);
    }

    // Tests are selected by fully qualified test name, so a new test in an
    // included source or family joins the tier automatically. The following
    // families are excluded, because of their measured cost or because they
    // need an external resource: `concurrency:`, `typed differential:`,
    // `dict-text:`, `module:`, `native:`, `fuzz:`, `acceptance:`,
    // `line editor:` (PTY), `http:` (sockets), `process:` (child processes),
    // and `pkg sync:` / `pkg store:` (a Python TLS process). Those tests are
    // still analyzed through the analyzed roots. Starting the processes that
    // some of them need would exceed the measured time budget.
    const precommit_tests = addEclTest(b, .{
        .root_module = test_mod,
        .filters = &.{
            // Whole verification sources whose every test is fast.
            "session.test.",
            "poll.test.",
            "heap.test.",
            // Bounded message validation and allocation rollback are small
            // component checks and introduce no controller or Session startup.
            "port_bytes.test.",
            "port_message.test.",
            "list.test.",
            "dict.test.",
            "equal.test.",
            "print.test.",
            "spans.test.",
            "env.test.",
            "console.test.",
            // Two-allocation startup capture and validation have no Session cost.
            "startup_environment.test.",
            "tests.value_test.",
            "tests.cursor_budget_test.",
            "tests.interleaving_test.",
            "tests.mailbox_test.",
            "turn_core.test.",
            "scheduler_core.test.",
            "tests.reader_test.",
            "tests.machine_test.",
            // Both module suites are selected whole. Selecting them by test
            // family would skip this file's tests that have no family prefix,
            // and a failure that only CI finds costs the most in the registry
            // and module-lifetime area.
            "tests.module_test.",
            "tests.module_source_test.",
            // This whole source stays in the local gate. Its large catalog
            // case is deliberate: it proves that discovery can be cancelled
            // across more than one kernel quantum, so that the closed test
            // substrate is not tested only in CI.
            "tests.test_language_test.",
            // The allocation budget tests add about twenty seconds to this
            // tier, taking it from roughly eighty seconds to roughly a hundred.
            // That is the largest single entry here, and it is deliberate. A
            // fast path that stops being taken still returns the right answer,
            // so no other test in the suite detects the regression, and a
            // benchmark detects it only much later. The cost is already one
            // session per case instead of one per measurement, so reducing it
            // further would mean measuring fewer operations.
            "tests.allocation_budget_test.",
            "tests.kernel_numeric_test.",
            // Three reduction spellings around quantum boundaries: one
            // Session, no timing assertions, and no per-element dispatch.
            "tests.kernel_typed_test.test.typed kernels: transitioning reduction seeds",
            "tests.kernel_sequence_test.",
            "tests.kernel_order_test.",
            "tests.combinator_test.",
            "tests.flatten_test.",
            "tests.prelude_test.",
            "tests.definition_test.",
            "tests.formatter_test.",
            "tests.module_registration_test.",
            "tests.unit_boundary_test.",
            "tests.module_body_test.",
            "tests.stdlib_test.",
            "tests.tar_test.",
            "tests.random_test.",
            "tests.hostio_test.",
            // Filesystem words and the pure path module. Every
            // case runs against a temporary directory through the public
            // Session and finishes well inside the fast budget.
            "tests.filesystem_test.",
            // Clock policy and scheduler-backed sleep. Every timing case runs
            // under a manual clock the test advances, so nothing here waits
            // on host time.
            "tests.clock_test.",
            // TCP listeners. Every case binds an ephemeral loopback port
            // through the public Session and connects to it from the test.
            // The tests use no fixture process and no sleeps, and they finish
            // well inside the fast budget.
            "tests.net_test.",
            // The `http.@serve` server module. Every case serves loopback
            // sockets through the public Session and reads the bytes sent
            // from a peer thread. One case waits for a 20 ms read deadline to
            // pass, no case sleeps, and there is no fixture process.
            "tests.http_server_test.",
            "byte_ring.test.",
            // Unit tests of the filesystem owner, resolver, and admission
            // queue over a temporary directory. They use no Session and no
            // sleeps.
            "filesystem_port.test.",
            // Kind conversions and the reserved `core.` qualifier. Every case
            // runs a few scalar words through the public Session, and the
            // whole file takes well under a second.
            "tests.conversion_test.",
            // Word resolution through the public Session: where a word
            // resolves and when a definition change reaches running code.
            "tests.word_cells_test.",
            // Fast families inside sources that also hold heavy tests.
            "env:",
            "modules:",
            "module names:",
            "registry:",
            "loader:",
            "reflection",
            "session completion:",
            "binding:",
            "scope:",
        },
    });
    precommit_tests.linkage = runtime_linkage;
    const run_precommit_tests = addTestRun(b, precommit_tests);
    run_precommit_tests.step.dependOn(&fixture_files.step);
    run_precommit_tests.step.dependOn(&install_exe.step);
    const precommit_test_step = b.step(
        "test-precommit",
        "Run the fast core test tier (the test half of `precommit`)",
    );
    precommit_test_step.dependOn(&run_precommit_tests.step);

    // These checks verify that Zig sources and every checked-in ECL source are
    // canonically formatted, and that every standard module ends in `@defm`.
    // The checks are cheap, so there is no reason to leave them to CI.
    const check_zig_fmt = b.addFmt(.{
        .paths = b.pathList(&.{ "build.zig", "src", "test", "extensions" }),
        .check = true,
    });
    const ecl_source_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/ecl_source_check.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    ecl_source_mod.addImport("ecl-internal", internal_mod);
    ecl_source_mod.link_libc = true;
    const ecl_source_exe = b.addExecutable(.{
        .name = "ecl-source-check",
        .root_module = ecl_source_mod,
    });
    const run_ecl_source = addCheckCommand(b, "ecl source check", .always);
    run_ecl_source.addArtifactArg(ecl_source_exe);
    const ecl_source_step = b.step(
        "check-ecl",
        "Check checked-in ECL source conventions: canonical formatting and module registration",
    );
    ecl_source_step.dependOn(&run_ecl_source.step);

    // SPEC.md is a checked-in rendering assembled by ECL. The build graph
    // supplies paths and generated fragments; language-level ordering and
    // inclusion remain ordinary ECL behavior in assemble.ecl.
    const formal_models = discoverFormalModels(b);
    const rendered_models = b.allocator.alloc(std.Build.LazyPath, formal_models.len) catch @panic("OOM");
    for (formal_models, rendered_models) |model, *rendered| {
        rendered.* = renderFormalModel(b, formal_models, model);
    }

    // The assembler reads and writes through the `'cwd` filesystem root that
    // the command line supplies. Therefore it receives the build root, and it
    // converts the absolute paths from the build graph into paths relative to
    // that root.
    const assemble_spec = b.addRunArtifact(exe);
    assemble_spec.addFileArg(b.path("design/spec/assemble.ecl"));
    assemble_spec.addDirectoryArg(b.path("."));
    const assembled_spec = assemble_spec.addOutputFileArg("SPEC.md");
    addSpecSources(b, assemble_spec, formal_models, rendered_models);
    const update_spec = b.addUpdateSourceFiles();
    update_spec.addCopyFileToSource(assembled_spec, "design/SPEC.md");
    const spec_step = b.step("spec", "Assemble design/SPEC.md from its authored sources");
    spec_step.dependOn(&update_spec.step);

    const check_spec_run = addCheckCommand(b, "check spec", .always);
    check_spec_run.addArtifactArg(exe);
    check_spec_run.addFileArg(b.path("design/spec/assemble.ecl"));
    check_spec_run.addDirectoryArg(b.path("."));
    check_spec_run.addArg("--check");
    check_spec_run.addFileArg(b.path("design/SPEC.md"));
    addSpecSources(b, check_spec_run, formal_models, rendered_models);
    const check_spec_step = b.step(
        "check-spec",
        "Check that design/SPEC.md matches its authored sources",
    );
    check_spec_step.dependOn(&check_spec_run.step);

    // STDLIB.md is likewise assembled by ECL, from one fragment per section
    // under design/stdlib. The script orders each section's entries by
    // dependency rank and refuses a prelude out of that order. It discovers
    // fragments and module sources by listing directories, which the build
    // cannot hash, so both steps always run.
    const assemble_stdlib = b.addRunArtifact(exe);
    assemble_stdlib.addFileArg(b.path("design/stdlib/assemble.ecl"));
    assemble_stdlib.setCwd(b.path("."));
    assemble_stdlib.has_side_effects = true;
    const stdlib_step = b.step("stdlib", "Assemble design/STDLIB.md from design/stdlib");
    stdlib_step.dependOn(&assemble_stdlib.step);

    const check_stdlib_run = addCheckCommand(b, "check stdlib", .always);
    check_stdlib_run.addArtifactArg(exe);
    check_stdlib_run.addFileArg(b.path("design/stdlib/assemble.ecl"));
    check_stdlib_run.addArg("--check");
    check_stdlib_run.setCwd(b.path("."));
    const check_stdlib_step = b.step(
        "check-stdlib",
        "Check that design/STDLIB.md matches design/stdlib and the prelude is in rank order",
    );
    check_stdlib_step.dependOn(&check_stdlib_run.step);

    const check_formal_step = b.step(
        "check-formal",
        "Check the bounded Pantagruel language models (needs pant and z3)",
    );
    // Each check is a pure function of the formal sources, so it reruns only
    // when one of them changes. Upgrading pant does not invalidate a pass.
    // Every model takes the same bounds: a model without actions passes its
    // step bound trivially, and the timeout is only a ceiling.
    for (formal_models) |model| {
        const run = addCheckCommand(b, b.fmt("pant check {s}", .{model}), .on_input_change);
        run.addArgs(&.{
            "pant", "--check",   "--bound", "2",             "--steps",
            "2",    "--timeout", "12",      "--module-path", formal_dir,
        });
        run.addFileArg(formalModelPath(b, model));
        addFormalInputs(b, run, formal_models);
        check_formal_step.dependOn(&run.step);
    }

    // zlint is a downloaded binary and not a Zig dependency, so it is optional
    // here and required in CI. This tier runs it when it is on PATH, because
    // otherwise a lint failure would be found only after a push, which is the
    // round trip that this tier exists to remove. Untracked sources are
    // included, because a new file is the one most likely to break a rule. The
    // step checks for zlint when it runs, not during configuration, because a
    // check during configuration would make every configuration depend on
    // PATH.
    const lint_sources = "{ git ls-files '*.zig'; git ls-files --others --exclude-standard '*.zig'; } | " ++
        "zlint -S --deny-warnings >&2";
    const lint_step = b.step("lint", "Run zlint over first-party Zig sources (needs zlint on PATH)");
    const run_lint = b.addSystemCommand(&.{
        "sh", "-c",
        "command -v zlint >/dev/null || " ++
            "{ echo 'zlint is not on PATH; install it from github.com/DonIsaac/zlint to run this gate' >&2; exit 1; }; " ++
            lint_sources,
    });
    captureCheck(run_lint, .always);
    lint_step.dependOn(&run_lint.step);
    const run_lint_when_present = b.addSystemCommand(&.{
        "sh", "-c", "command -v zlint >/dev/null || exit 0; " ++ lint_sources,
    });

    // CLI acceptance launches copies of the binary under test from ECL. Its
    // files are a project of their own, copied into a fresh build-owned
    // directory where each test owns a subdirectory.
    const cli_acceptance = b.addSystemCommand(&.{ "sh", "-c", "cp -R \"$1\"/. . && exec \"$2\" test >&2", "sh" });
    cli_acceptance.setName("ecl cli acceptance");
    captureCheck(cli_acceptance, .always);
    cli_acceptance.addDirectoryArg(b.path("test/cli-acceptance"));
    cli_acceptance.addArtifactArg(exe);
    cli_acceptance.setCwd(b.tmpPath());
    const cli_acceptance_step = b.step(
        "test-cli-acceptance",
        "Verify installed dispatch and host metadata through the public CLI",
    );
    cli_acceptance_step.dependOn(&cli_acceptance.step);

    const precommit_step = b.step(
        "precommit",
        "The local gate: formatting, architecture audit, whole-tree analysis, and the fast test tier",
    );
    captureCheck(run_lint_when_present, .always);
    precommit_step.dependOn(&run_lint_when_present.step);
    precommit_step.dependOn(&check_zig_fmt.step);
    precommit_step.dependOn(&run_audit.step);
    precommit_step.dependOn(&run_ecl_source.step);
    precommit_step.dependOn(&check_spec_run.step);
    precommit_step.dependOn(&check_stdlib_run.step);
    precommit_step.dependOn(check_formal_step);
    precommit_step.dependOn(b.getInstallStep());
    precommit_step.dependOn(analysis_step);
    precommit_step.dependOn(native_negative_step);
    precommit_step.dependOn(&run_precommit_tests.step);
    // A small, isolated CLI fixture tests the behavior of applications, the
    // working directory, arguments, and streams, without an external service
    // or an inherited input stream.
    precommit_step.dependOn(&cli_acceptance.step);
    precommit_step.dependOn(&run_pkg_tests.step);
    precommit_step.dependOn(git_extension_step);
}

const formal_dir = "design/formal";

fn formalModelPath(b: *std.Build, model: []const u8) std.Build.LazyPath {
    return b.path(b.fmt(formal_dir ++ "/{s}.pant", .{model}));
}

/// Returns every Pantagruel model under `design/formal`, as file stems in name
/// order. The directory's contents are the list, so adding or removing a
/// `.pant` file reconfigures the build. Each model is rendered into SPEC.md
/// and checked.
fn discoverFormalModels(b: *std.Build) []const []const u8 {
    const io = b.graph.io;
    b.dependOnDirectoryContents(b.path(formal_dir));
    var dir = b.root.openDir(io, formal_dir, .{ .iterate = true }) catch |err|
        std.debug.panic("cannot open {s}: {t}", .{ formal_dir, err });
    defer dir.close(io);
    var models: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (entries.next(io) catch |err| std.debug.panic("cannot list {s}: {t}", .{ formal_dir, err })) |entry| {
        if (entry.kind != .file) continue;
        const stem = std.mem.cutSuffix(u8, entry.name, ".pant") orelse continue;
        models.append(b.allocator, b.dupe(stem)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, models.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return models.items;
}

/// Declares every model as an input of `run`. A model imports other models
/// through `--module-path`, which the build cannot hash, so each render and
/// each check must declare every model.
fn addFormalInputs(b: *std.Build, run: *std.Build.Step.Run, models: []const []const u8) void {
    for (models) |model| run.addFileInput(formalModelPath(b, model));
}

/// Renders one model to Markdown for SPEC.md assembly.
fn renderFormalModel(b: *std.Build, models: []const []const u8, model: []const u8) std.Build.LazyPath {
    const run = b.addSystemCommand(&.{ "pant", "--markdown", "--module-path", formal_dir });
    run.addFileArg(formalModelPath(b, model));
    addFormalInputs(b, run, models);
    return run.captureStdOut(.{ .basename = b.fmt("{s}.md", .{model}) });
}

/// Appends the template and one `NAME FRAGMENT` pair per model to an assembler
/// invocation. The template includes `NAME.pant` as `<!-- include:NAME-model -->`.
fn addSpecSources(
    b: *std.Build,
    run: *std.Build.Step.Run,
    models: []const []const u8,
    rendered: []const std.Build.LazyPath,
) void {
    run.addFileArg(b.path("design/SPEC.src.md"));
    for (models, rendered) |model, fragment| {
        run.addArg(b.fmt("{s}-model", .{model}));
        run.addFileArg(fragment);
    }
}

const NativeModules = struct {
    abi: *std.Build.Module,
    sdk: *std.Build.Module,
    sample: *std.Build.Module,
    instance: *std.Build.Module,
};

/// Creates the native ABI module, the SDK built on the ABI, and the test
/// extensions built on the SDK. `.public` registers the SDK and the port
/// declarations as this package's modules. A second module graph at another
/// optimization mode must be `.private`.
fn createNativeModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    visibility: enum { public, private },
) NativeModules {
    const abi = b.createModule(.{
        .root_source_file = b.path("src/native/abi.zig"),
        .target = target,
        .optimize = optimize,
    });
    const declarations_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/port_declarations.zig"),
        .target = target,
        .optimize = optimize,
    };
    const sdk_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/native/sdk.zig"),
        .target = target,
        .optimize = optimize,
    };
    const port_declarations, const sdk = switch (visibility) {
        .public => .{ b.addModule("port-declarations", declarations_options), b.addModule("ecl-native", sdk_options) },
        .private => .{ b.createModule(declarations_options), b.createModule(sdk_options) },
    };
    sdk.addImport("ecl-native-abi", abi);
    sdk.addImport("port-declarations", port_declarations);
    const sample = b.createModule(.{
        .root_source_file = b.path("test/native/sample.zig"),
        .target = target,
        .optimize = optimize,
    });
    sample.addImport("ecl-native", sdk);
    const instance = b.createModule(.{
        .root_source_file = b.path("test/native/instance.zig"),
        .target = target,
        .optimize = optimize,
    });
    instance.addImport("ecl-native", sdk);
    return .{ .abi = abi, .sdk = sdk, .sample = sample, .instance = instance };
}

fn configureRuntime(
    module: *std.Build.Module,
    abi: *std.Build.Module,
    sdk: *std.Build.Module,
    options: *std.Build.Step.Options,
) void {
    // Every runtime root uses the ports, which need libc, and the first-party
    // standard library, which needs the SDK.
    module.link_libc = true;
    module.addImport("alloc_options", alloc_options);
    module.addImport("native-abi", abi);
    module.addImport("ecl-native", sdk);
    const net = module.owner.createModule(.{
        .root_source_file = module.owner.path("extensions/net/net.zig"),
        .target = module.resolved_target,
        .optimize = module.optimize,
        .sanitize_thread = module.sanitize_thread,
    });
    net.addImport("ecl-native", sdk);
    module.addImport("bundled-net", net);
    const proc = module.owner.createModule(.{
        .root_source_file = module.owner.path("extensions/proc/proc.zig"),
        .target = module.resolved_target,
        .optimize = module.optimize,
        .sanitize_thread = module.sanitize_thread,
    });
    proc.addImport("ecl-native", sdk);
    module.addImport("bundled-proc", proc);
    module.addImport("port-declarations", sdk.import_table.get("port-declarations").?);
    module.addOptions("session_options", options);
}

const FixtureInput = struct {
    name: []const u8,
    options: *std.Build.Step.Options,
};

fn addTestInputs(
    module: *std.Build.Module,
    imports: []const std.Build.Module.Import,
    fixtures: []const FixtureInput,
) void {
    for (imports) |import| module.addImport(import.name, import.module);
    for (fixtures) |fixture| module.addOptions(fixture.name, fixture.options);
}
