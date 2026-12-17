const std = @import("std");

pub fn build(b: *std.Build) void {
    // Default to each architecture's baseline CPU unless the caller names one
    // with `-Dcpu=`. Release assets are built with only `-Dtarget=` (see the
    // Makefile), which resolves to that baseline, so the shipped level is the
    // baseline on every arch. A bare `zig build` with no `-Dtarget=` at all
    // is the empty default target, whose host CPU model Zig resolves to the
    // build machine's native CPU: naming the baseline here is what keeps
    // the README's plain `zig build -Doptimize=ReleaseSmall` and the
    // Makefile's host build at the level that ships, since the default
    // alone would carry AVX/AVX-512 and fault on any simpler CPU while
    // passing every test run on the machine that built it. An explicit
    // `-Dcpu=<model>` (including `native` for a local experiment) is the
    // only way off the baseline, and a `-Dtarget=` naming a machine-aware
    // CPU model of its own overrides this default the same way.
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{});
    // A bare `zig build` is the README's first command, so it cannot leave the
    // compiler question to the Makefile: `make install` and `release-assets`
    // refuse a zig other than the pin through `zig-release-version`, and a
    // build that installs bytes a checksum never described is the same defect
    // spelled without make. Debug and test builds keep the looser rule
    // `zig-version` states (a newer compiler may still compile and test), so
    // the refusal keys on the optimization mode that puts a binary on a
    // machine, not on the compile itself.
    if (optimize != .debug) {
        const pinned = std.SemanticVersion.parse(@import("build.zig.zon").minimum_zig_version) catch
            @panic("build.zig.zon names no .minimum_zig_version to build a release with");
        if (!std.meta.eql(@import("builtin").zig_version, pinned))
            @panic("release builds need the zig build.zig.zon pins; this compiler is a different binary");
    }
    const zig_lib = fixedSpawnLibrary(b);

    const exe = b.addExecutable(.{
        .name = "microagent",
        .zig_lib_dir = zig_lib,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            // Debug keeps symbols so a panic is readable; release builds are
            // stripped because nothing reads them at runtime.
            .strip = optimize != .debug,
            // Nothing unwinds the stack in a release build, and the tables are 62 KB of read-only
            // data the kernel maps in around every page the program touches.
            .unwind_tables = if (optimize == .debug) null else .none,
        }),
    });
    // A fixed-address image, not a position-independent one, on the platforms
    // that honour it: Linux. Address-space randomization protects nothing this
    // program keeps secret, and a PIE pays for it on every start: the loader
    // applies over a thousand relative relocations (about 11,000 instructions)
    // and dirties the pages they land in, which is resident memory the run
    // holds for its whole life. macOS ignores `pie = false` and links a PIE
    // Mach-O regardless, so the shipped `*-macos` assets are position
    // independent: the cost above is paid there and bought by nothing here,
    // because Apple forces every executable into one.
    //
    // There is no stack canary: Zig's -fstack-protector needs a libc to call
    // __stack_chk_fail through, and nothing here links one, so the flag is a
    // build error rather than a weaker binary. A canary arrives with the libc
    // link, not before.
    exe.pie = false;
    // No RELRO segment on Linux. Nothing in a static, libc-free binary applies
    // PT_GNU_RELRO: the kernel ignores it, only a dynamic loader or a libc's
    // startup mprotects it, and std's start code does neither, so the segment
    // protected nothing. What it did do was stop the x86_64 build under
    // Rosetta (macOS amd64 containers): the linker emits it as a writable
    // LOAD with no file bytes, which Rosetta rejects as "bss_size overflow"
    // before main. A trivial Zig hello-world fails the same way.
    if (target.result.os.tag == .linux) exe.link_z_relro = false;
    // Group the code reached by short and streamed loopback requests.
    if (optimize == .small and target.result.os.tag == .linux and target.result.cpu.arch == .x86_64) {
        exe.link_function_sections = true;
        exe.link_data_sections = true;
        exe.setLinkerScript(b.path("src/linux-x86_64.ld"));
    }
    // The release version comes from build.zig.zon, so `--version` and the
    // update check compare against the same number the release was tagged with.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    // The first run with no config file writes this out, so an installed binary
    // hands the user the same commented template the repository ships. Embedded
    // from the tracked file rather than a second copy, and a test compares the
    // two, so the template cannot drift from the one the tests apply.
    build_options.addOption([]const u8, "config_template", @embedFile("config.example.toml"));
    const build_options_module = build_options.createModule();
    exe.root_module.addImport("build_options", build_options_module);
    // A word-at-a-time `memcpy` for `ReleaseSmall`, whose compiler runtime copies a byte at a time.
    // It is a module of its own because it has to be built with `-fno-builtin`: otherwise LLVM turns
    // its copy loop back into a call to `memcpy`, which is itself.
    const copy_module = b.createModule(.{
        .root_source_file = b.path("src/copy.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .unwind_tables = if (optimize == .debug) null else .none,
        .no_builtin = true,
    });
    exe.root_module.addImport("copy", copy_module);
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run microagent").dependOn(&run.step);

    // -Dtest-filter runs one test by name, so editing a function does not mean
    // re-running the whole suite to see its own test.
    const test_filter = b.option([]const u8, "test-filter", "run only tests whose name contains this text");
    // One filter for every test artifact below, so a name picks a test of the
    // suite rather than a test of the module beside it. The copy module took
    // none: `make test FILTER=...` ran its two tests whatever the filter
    // named, so a run of the one test being edited reported three.
    const test_filters: []const []const u8 = if (test_filter) |f| &[_][]const u8{f} else &.{};
    const tests = b.addTest(.{
        .root_module = exe.root_module,
        .zig_lib_dir = zig_lib,
        .filters = test_filters,
    });
    const run_tests = b.addRunArtifact(tests);
    // The suite spawns real `/bin/sh` children and several tests assert on the
    // bytes a child printed, so the environment the run inherits has to be one
    // the host's own settings cannot change: a shell under an LC_ALL naming a
    // locale this machine does not have prints a `setlocale` warning on stderr
    // and turns those assertions into failures on a tree that is correct. The
    // Makefile exports the same two for the release builds, and `zig build
    // test` is the command the README and ci.yml both run, so the guarantee
    // belongs here rather than only under `make`.
    //
    // Both test runs get it, and through this one function so they cannot drift:
    // the optimized safety run is the same suite, so a child it spawns is under the
    // same host locale, and pinning only the plain run left
    // `zig build test-sanitize` failing a child-environment test that the plain
    // run passed.
    const pin_test_env = struct {
        fn pin(step: *std.Build.Step.Run) void {
            step.setEnvironmentVariable("LC_ALL", "C");
            step.setEnvironmentVariable("TZ", "UTC");
        }
    }.pin;
    pin_test_env(run_tests);
    // No standalone binary over `copy_module`: the main test binary collects
    // its tests through the `_ = @import("copy");` test block in main.zig
    // (pinned by the import-graph test), so a second binary over the same
    // root paid a second compile and link to run the same tests again on
    // every `test` and `test-sanitize` run.
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
    // Compiling the program, not just running the tests. Zig analyzes a
    // function body only when something calls it, and the test binary calls
    // none of `main`'s: a change to the entry point that no test reaches is
    // therefore not type-checked by the run above, so `zig build test` passed
    // on a tree whose `make build` and `make check` both failed to compile,
    // and the edit-test loop a contributor uses all day said green about a
    // binary that did not exist. The compile is a cache hit whenever the
    // sources behind the tests are unchanged, so it costs a run that edited
    // the test fixtures nothing and a run that touched main the seconds an
    // optimizing-less build of one file costs.
    //
    // A filtered run is the edit loop and names the tests it runs, so it
    // brings neither the compile above nor the clispec run below into the
    // test step, and pays for neither on every iteration. The unfiltered
    // run keeps both, because it is the one that has to say the entry
    // point compiles, and CONTRIBUTING.md already says a green filtered
    // run is not the gate. The safety step below keeps its filter either
    // way: it compiles no program, so there is nothing to skip there.
    if (test_filter == null) test_step.dependOn(&exe.step);

    // The suite cannot call `main` with a real argv. This runs the binary the
    // test step just compiled and checks schema, `-o json`, and a JSON failure.
    const clispec_check = b.addExecutable(.{
        .name = "clispec_check",
        .zig_lib_dir = zig_lib,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/clispec_check.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
        }),
    });
    const run_clispec = b.addRunArtifact(clispec_check);
    run_clispec.addArtifactArg2(exe, .{});
    pin_test_env(run_clispec);
    if (test_filter == null) test_step.dependOn(&run_clispec.step);

    // Keep the existing test-sanitize command, but use Zig's optimized safety
    // checks: sanitize_c only instruments C, and this program has no C sources.
    // Separate modules keep the executable's requested optimization mode intact.
    const safe_copy_module = b.createModule(.{
        .root_source_file = b.path("src/copy.zig"),
        .target = target,
        .optimize = .safe,
        .no_builtin = true,
    });
    const safety_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = .safe,
    });
    safety_module.addImport("build_options", build_options_module);
    safety_module.addImport("copy", safe_copy_module);
    const safety_tests = b.addTest(.{
        .root_module = safety_module,
        .zig_lib_dir = zig_lib,
        .filters = test_filters,
    });
    const run_safety = b.addRunArtifact(safety_tests);
    pin_test_env(run_safety);

    // These tests read tracked files directly from the build root.
    // Every Run step above gets them, not only the two main binaries:
    // clispec runs the built binary, whose bytes already carry
    // its sources. A run step with no file inputs is hashed on its artifact
    // alone, so Zig may reuse its recorded pass after an input its tests read
    // has changed, and the gate reports a suite that did not execute on the
    // tree in front of it.
    const fixed_inputs = [_][]const u8{
        "src/acp.zig",
        "src/chat.zig",
        "src/clispec.zig",
        "src/config.zig",
        "src/conversation.zig",
        "src/main.zig",
        "src/mcp.zig",
        "src/net.zig",
        "src/otel.zig",
        "src/sandbox.zig",
        "src/session.zig",
        "src/setup.zig",
        "src/skill.zig",
        "src/stream.zig",
        "src/tool.zig",
        "src/update.zig",
        "docs/usage.md",
        "docs/microagent.1",
        "config.example.toml",
        "integrations/harbor/microagent_agent.py",
        "integrations/harbor/README.md",
    };
    for (fixed_inputs) |path| {
        run_tests.addFileInput(b.path(path));
        run_safety.addFileInput(b.path(path));
        // `run_clispec` takes none of these: `clispec_check` reads no
        // tracked file (its only input is the binary argv), and every
        // source behind that binary is already the exe step's input, so
        // hashing them here re-ran the whole clispec spawn sequence on
        // any docs/config edit that could not change its outcome.
    }

    // The import-graph test iterates src/ itself, so the set of files there
    // is an input no fixed list can name: a new module nobody imports yet
    // changed no listed file, and the cached run step passed without
    // re-reading the directory the test exists to check. Depend on the
    // directory's entries so adding or removing a file re-configures the
    // graph (and the run step's hash), and enumerate src/*.zig at graph
    // time so each file is named as a run input.
    b.dependOnDirectoryContents(b.path("src"));
    {
        var src_dir = std.Io.Dir.cwd().openDir(b.graph.io, "src", .{ .iterate = true }) catch
            @panic("cannot open src/ to name the test inputs it holds");
        defer src_dir.close(b.graph.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = src_dir.iterate();
        while (it.next(b.graph.io) catch @panic("cannot list src/ to name the test inputs it holds")) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
            names.append(b.allocator, b.dupe(entry.name)) catch @panic("OOM");
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.lessThan(u8, lhs, rhs);
            }
        }.lessThan);
        for (names.items) |name| {
            const path = b.pathJoin(&.{ "src", name });
            var listed = false;
            for (fixed_inputs) |fixed| {
                if (std.mem.eql(u8, fixed, path)) {
                    listed = true;
                    break;
                }
            }
            if (listed) continue;
            run_tests.addFileInput(b.path(path));
            run_safety.addFileInput(b.path(path));
        }
    }

    const safety_step = b.step("test-sanitize", "Run unit tests optimized with runtime safety checks");
    safety_step.dependOn(&run_safety.step);

    const tool_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/tool.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bench_imports: []const std.Build.Module.Import = &.{
        .{ .name = "tool", .module = tool_bench_mod },
    };
    const bench_tools_exe = b.addExecutable(.{
        .name = "bench-tools",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/tools.zig"),
            .target = target,
            .optimize = optimize,
            .imports = bench_imports,
        }),
    });
    const run_bench_tools = b.addRunArtifact(bench_tools_exe);
    const bench_tools_step = b.step("bench-tools", "Run per-tool microbenchmarks for all tools");
    bench_tools_step.dependOn(&run_bench_tools.step);

    const run_bench_tools_sweep = b.addRunArtifact(bench_tools_exe);
    run_bench_tools_sweep.addArg("--sweep");
    const bench_tools_sweep_step = b.step("bench-tools-sweep", "Sweep all 14 tools from 1 to 100B (10x steps)");
    bench_tools_sweep_step.dependOn(&run_bench_tools_sweep.step);

    const bench_concurrent_exe = b.addExecutable(.{
        .name = "bench-concurrent-all",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/concurrent_all.zig"),
            .target = target,
            .optimize = optimize,
            .imports = bench_imports,
        }),
    });
    const run_bench_concurrent = b.addRunArtifact(bench_concurrent_exe);
    const bench_concurrent_step = b.step("bench-concurrent-all", "Run all 28 tools concurrently across 1->100B scale");
    bench_concurrent_step.dependOn(&run_bench_concurrent.step);
}

/// Zig loses the pipes and PID when a POSIX child reports an exec error.
/// Patch only our cached library, using its existing child cleanup routine.
/// Remove this workaround when the pinned toolchain closes and reaps that path.
fn fixedSpawnLibrary(b: *std.Build) std.Build.LazyPath {
    // Homebrew separates bin/zig from lib/zig; use the compiler's own
    // installation discovery for both packaged and archive toolchains.
    const cwd = std.zig.getResolvedCwd(b.graph.io, b.allocator) catch
        @panic("cannot resolve the build directory");
    const library = std.zig.findZigLibDirFromSelfExe(b.allocator, b.graph.io, cwd, b.graph.zig_exe) catch
        @panic("cannot find Zig's library directory");
    defer library.handle.close(b.graph.io);
    const lib_dir = library.path orelse cwd;
    const threaded_path = b.pathJoin(&.{ lib_dir, "std/Io/Threaded.zig" });
    b.dependOnFileContents(b.graph.cwdRelativePath(threaded_path));
    // Bounded, not `.unlimited`: the pinned file is 829,113 bytes on 0.17.1.
    // A larger bound that still refuses a runaway read (a replaced lib dir
    // handing back something else) without refusing the pinned toolchain;
    // the `count != 1` check below proves the content is the expected one.
    const source = std.Io.Dir.cwd().readFileAlloc(b.graph.io, threaded_path, b.allocator, .limited(4 * 1024 * 1024)) catch
        @panic("cannot read Zig's process spawn implementation");
    const old =
        \\        const child_err: process.SpawnError = @errorCast(@errorFromInt(child_err_int));
        \\        return child_err;
    ;
    const replacement =
        \\        const child_err: process.SpawnError = @errorCast(@errorFromInt(child_err_int));
        \\        var child: process.Child = .{
        \\            .id = spawned.pid,
        \\            .thread_handle = {},
        \\            .stdin = spawned.stdin,
        \\            .stdout = spawned.stdout,
        \\            .stderr = spawned.stderr,
        \\            .request_resource_usage_statistics = options.request_resource_usage_statistics,
        \\        };
        \\        const protection = swapCancelProtection(userdata, .blocked);
        \\        defer _ = swapCancelProtection(userdata, protection);
        \\        _ = childWaitPosix(&child) catch {};
        \\        return child_err;
    ;
    if (std.mem.count(u8, source, old) != 1)
        @panic("Zig's process spawn implementation changed; review the cleanup workaround");
    const patched = std.mem.replaceOwned(u8, b.allocator, source, old, replacement) catch @panic("OOM");
    const files = b.addWriteFiles();
    // Only the `.zig` sources (and `zig.h`) are ever opened by compiling this
    // graph: it links no libc, imports no C, and `@embedFile`s nothing from
    // std. Copying the whole lib dir beside them put 19,515 files (187 MB,
    // 133 MB of it `libc/` headers no target here reads) into every cold
    // cache; `include_extensions` keeps the 887 `.zig`/`zig.h` files.
    // The macOS cross build opens two non-sources from the zig lib dir: the
    // target reader parses `libc/darwin/SDKSettings.json` before linking,
    // and the linker reads `libc/darwin/libSystem.tbd` for the libSystem
    // symbols a Mach-O references, so filtering either out made every
    // `-macos` target fail (first `FileNotFound`, then undefined symbols)
    // off a copied lib while Linux built clean.
    _ = files.addCopyDirectory(b.graph.cwdRelativePath(lib_dir), "", .{
        .exclude_extensions = &.{"Threaded.zig"},
        .include_extensions = &.{ ".zig", "zig.h", "SDKSettings.json", "libSystem.tbd" },
    });
    _ = files.add("std/Io/Threaded.zig", patched);
    return files.getDirectory();
}
