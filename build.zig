//! Builds the compiler `ozone`.
//!
//! | Command              | What it does                                                             |
//! |----------------------|--------------------------------------------------------------------------|
//! | `zig build`          | builds the compiler and installs it with the library into `~/ozone`       |
//! | `zig build test`     | runs the tests of the compiler                                           |
//! | `zig build docs`     | makes these pages, in `zig-out/docs`                                     |
//! | `zig build fuzz`     | looks for sources that make the compiler crash                           |
//! | `zig build check-parser` | compares the parser with `docs/ozone.ebnf`                              |
//! | `zig build differ`   | compares random programs with the same programs in C                     |
//! | `zig build archive`  | packs a version that can be given to others                              |
//!
//! The folder `~/.ozone`, with the dot, belongs to the old compiler. Nothing here writes to it, so that both can be used side by side.
//!
//! # LLVM
//!
//! The compiler needs LLVM to make machine code. There are two ways to link it:
//!
//! ```text
//!    normal build        ozone --> libLLVM on this computer        fast to build
//!    -Dstatic-llvm       ozone with LLVM inside                    runs without LLVM installed
//! ```
//!
//! For the second one, `OZONE_LLVM_PREFIX` names a folder with the static libraries of LLVM. `-Dinprocess-lld` adds the
//! linker LLD in the same manner, so that `ozone` does not need one on the computer either.
//!
//! The version of Zig is fixed in `pinned_zig_version`, as other versions often do not compile this source.

const std = @import("std");
const builtin = @import("builtin");

const dynamic_llvm_prefix = "/opt/homebrew/opt/llvm";

/// Dynamic builds default to Homebrew LLVM. Static/release builds are expected to
/// point at their own LLVM tree explicitly; there is deliberately no machine-local
/// fallback, so a clean checkout never depends on a developer's home directory.
fn llvmPrefix(b: *std.Build, static: bool) []const u8 {
    if (b.graph.environ_map.get("OZONE_LLVM_PREFIX")) |prefix| return prefix;
    if (static) {
        @panic("-Dstatic-llvm requires OZONE_LLVM_PREFIX=<path to static LLVM>");
    }
    return dynamic_llvm_prefix;
}

const llvm_libs_macos = @embedFile("deps/llvm-zig/llvm-libs.txt");
const llvm_libs_linux = @embedFile("deps/llvm-zig/llvm-libs-linux.txt");

/// Links LLVM into the module `m`: the shared library, or with `static` each of its parts. Which parts there are is read from
/// the folder that `OZONE_LLVM_PREFIX` names. The lists in `deps/llvm-zig` are for a build without that variable, but
/// [`llvmPrefix`] does not allow one at the moment.
fn configureLlvmLink(b: *std.Build, m: *std.Build.Module, static: bool, os_tag: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) void {
    const lib_dir = b.pathJoin(&.{ llvmPrefix(b, static), "lib" });
    m.addLibraryPath(.{ .cwd_relative = lib_dir });

    if (!static) {
        if (os_tag == .windows) {
            m.linkSystemLibrary("LLVM-C", .{ .use_pkg_config = .no });
            return;
        }
        m.linkSystemLibrary("LLVM", .{ .use_pkg_config = .no });
        m.linkSystemLibrary("z", .{});
        return;
    }

    var count: usize = 0;
    if (b.graph.environ_map.get("OZONE_LLVM_PREFIX")) |prefix| {
        const io = b.graph.io;
        const lib_dir_path = b.pathJoin(&.{ prefix, "lib" });
        var dir = b.build_root.handle.openDir(io, lib_dir_path, .{ .iterate = true }) catch
            std.debug.panic("configureLlvmLink: cannot open OZONE_LLVM_PREFIX lib dir {s}", .{lib_dir_path});
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (os_tag == .windows) {
                // Windows/MSVC static components are `LLVMCore.lib`, not `libLLVMCore.a`. Skip the
                // dynamic C-API import lib if the prebuilt ships one -- linking `LLVM-C.lib` would pull
                // LLVM-C.dll back in and defeat the entire point of a static, DLL-free ozone.exe.
                if (!std.mem.startsWith(u8, entry.name, "LLVM")) continue;
                if (!std.mem.endsWith(u8, entry.name, ".lib")) continue;
                if (std.mem.eql(u8, entry.name, "LLVM-C.lib")) continue;
                const comp = entry.name[0 .. entry.name.len - ".lib".len];
                m.linkSystemLibrary(b.dupe(comp), .{ .preferred_link_mode = .static, .use_pkg_config = .no });
                count += 1;
            } else {
                if (!std.mem.startsWith(u8, entry.name, "libLLVM")) continue;
                if (!std.mem.endsWith(u8, entry.name, ".a")) continue;
                const comp = entry.name["lib".len .. entry.name.len - ".a".len];
                m.linkSystemLibrary(b.dupe(comp), .{ .preferred_link_mode = .static, .use_pkg_config = .no });
                count += 1;
            }
        }
    } else {
        const llvm_libs = if (os_tag == .linux) llvm_libs_linux else llvm_libs_macos;
        var lines = std.mem.tokenizeScalar(u8, llvm_libs, '\n');
        while (lines.next()) |raw| {
            const comp = std.mem.trim(u8, raw, " \r\t");
            if (comp.len == 0) continue;
            m.linkSystemLibrary(comp, .{ .preferred_link_mode = .static, .use_pkg_config = .no });
            count += 1;
        }
    }
    if (count == 0) std.debug.panic("configureLlvmLink: empty llvm-libs list", .{});

    if (os_tag == .linux) {
        for (&[_][]const u8{ "z", "zstd", "xml2", "lzma" }) |lib|
            m.linkSystemLibrary(lib, .{ .preferred_link_mode = .static, .use_pkg_config = .no });
        const stdcxx_dir = b.graph.environ_map.get("OZONE_LLVM_STDCXX_DIR") orelse
            b.pathJoin(&.{ llvmPrefix(b, static), "lib" });
        m.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ stdcxx_dir, "libstdc++.so" }) });
        m.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ stdcxx_dir, "libgcc_s.so" }) });
    } else if (os_tag == .windows) {
        // Static LLVM on Windows pulls the Win32 system import libs LLVM's own CMake links; they come
        // from the Windows SDK on the runner. The prebuilt static LLVM MUST be built with zlib / zstd /
        // libxml2 / terminfo DISABLED (see the "Releasing a static, DLL-free Windows ozone.exe" section
        // in CLAUDE.md) so there are no extra external deps to resolve here -- only these OS libs. The
        // MSVC C++ runtime is folded in by link.exe via the exe's own C++ objects, so no libc++ here.
        for (&[_][]const u8{ "ntdll", "ole32", "oleaut32", "uuid", "psapi", "shell32", "advapi32", "version" }) |lib|
            m.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
    } else {
        if (arch == .aarch64) {
            m.addLibraryPath(b.path("deps/zstd"));
            m.linkSystemLibrary("zstd", .{ .preferred_link_mode = .static, .use_pkg_config = .no });
        } else {
            if (b.graph.environ_map.get("OZONE_ZSTD_PREFIX")) |zp|
                m.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ zp, "lib" }) });
            m.linkSystemLibrary("zstd", .{ .use_pkg_config = .no });
        }
        m.linkSystemLibrary("z", .{});
        m.linkSystemLibrary("xml2", .{});
        m.link_libcpp = true;
    }
}

/// Links the linker LLD into the compiler.
fn addInprocessLld(b: *std.Build, m: *std.Build.Module) void {
    const headers = b.graph.environ_map.get("OZONE_LLVM_HEADERS") orelse
        @panic("-Dinprocess-lld requires OZONE_LLVM_HEADERS=<LLVM prefix with include/>");
    m.addCSourceFile(.{
        .file = b.path("src/backend/linker/lld_link.cpp"),
        .flags = &.{
            "-std=c++20",                       "-fno-rtti",
            b.fmt("-I{s}/include", .{headers}), "-D_FILE_OFFSET_BITS=64",
            "-D__STDC_CONSTANT_MACROS",         "-D__STDC_FORMAT_MACROS",
            "-D__STDC_LIMIT_MACROS",
        },
    });
    m.link_libcpp = true;
    m.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ llvmPrefix(b, true), "lib" }) });
    for ([_][]const u8{ "lldMachO", "lldELF", "lldCommon" }) |l| {
        m.linkSystemLibrary(l, .{ .preferred_link_mode = .static, .use_pkg_config = .no });
    }
}

const pinned_zig_version = std.SemanticVersion{ .major = 0, .minor = 16, .patch = 0 };

const ozone_version = "0.1.0";
const ozone_abi_version: u32 = 2;

/// Ends the build with a message if this is another version of Zig than the compiler is written for.
fn assertPinnedZig(b: *std.Build) void {
    if (b.option(bool, "allow-zig-drift", "Bypass the pinned-Zig-version check (toolchain bring-up only)") orelse false) return;
    const v = builtin.zig_version;
    if (v.order(pinned_zig_version) != .eq) {
        std.debug.print(
            \\
            \\error: Ozone is pinned to Zig {f} but you are building with Zig {f}.
            \\       The compiler tracks this exact toolchain (std.Io / std.Build surface);
            \\       a different version can miscompile or fail obscurely.
            \\       Install Zig {f} (scripts/bootstrap-zig.sh fetches + checksum-verifies it),
            \\       or pass -Dallow-zig-drift=true if you are intentionally moving the pin.
            \\
        , .{ pinned_zig_version, v, pinned_zig_version });
        std.process.exit(1);
    }
}

/// Describes all the steps. See the top of the file.
pub fn build(b: *std.Build) void {
    assertPinnedZig(b);
    const target = b.standardTargetOptions(.{});

    if (target.result.cpu.arch == .wasm32 or target.result.cpu.arch == .wasm64) {
        @panic("WebAssembly is not a supported target; Ozone compiles to native platforms only");
    }

    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("ozone", .{
        .root_source_file = b.path("src/root.zig"),

        .target = target,
    });

    const llvm_dep = b.dependency("llvm", .{
        .target = target,
        .optimize = optimize,
    });
    const llvm_mod = llvm_dep.module("llvm");

    const static_llvm = b.option(bool, "static-llvm", "Static-link LLVM into ozone (self-contained delivery binary; default: dynamic)") orelse false;
    configureLlvmLink(b, llvm_mod, static_llvm, target.result.os.tag, target.result.cpu.arch);

    const is_cross_build = target.result.os.tag != builtin.target.os.tag or
        target.result.cpu.arch != builtin.target.cpu.arch;
    const inprocess_lld = b.option(bool, "inprocess-lld", "Link LLD into ozone for in-process linking (requires -Dstatic-llvm; defaults ON for a cross static build)") orelse (static_llvm and is_cross_build);
    if (inprocess_lld and !static_llvm) @panic("-Dinprocess-lld requires -Dstatic-llvm");
    const build_opts = b.addOptions();
    build_opts.addOption(bool, "inprocess_lld", inprocess_lld);
    build_opts.addOption([]const u8, "ozone_version", ozone_version);
    build_opts.addOption(u32, "ozone_abi_version", ozone_abi_version);
    const build_opts_mod = build_opts.createModule();

    mod.addAnonymousImport("runtime", .{ .root_source_file = addRuntime(b, target.result) });
    mod.addImport("llvm", llvm_mod);
    mod.addImport("build_options", build_opts_mod);

    const exe = b.addExecutable(.{
        .name = "ozone",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ozone", .module = mod },
            },
        }),
    });
    exe.root_module.addImport("llvm", llvm_mod);
    exe.root_module.addImport("build_options", build_opts_mod);
    if (inprocess_lld) addInprocessLld(b, exe.root_module);

    b.installArtifact(exe);
    // The compiler looks for the library beside its own folder, wherever that is.
    b.installDirectory(.{ .source_dir = b.path("src/lib/std"), .install_dir = .prefix, .install_subdir = "std" });

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    addDocs(b, exe.root_module);

    addSearch(b, exe, "fuzz", "Look for sources that break the compiler: zig build fuzz -- [seconds] [seed]");
    addSearch(b, exe, "differ", "Compare random programs with the same in C: zig build differ -- [seconds] [seed] [functions]");

    addParserCheck(b, mod);
    addProgramCheck(b, exe, "check-programs", "Build and run small programs and the samples of the specification");
    addProgramCheck(b, exe, "check-numbers", "Compare every calculation with numbers with one of the script");
    addProgramCheck(b, exe, "every-value", "Put every kind of value into every place, and look at what arrives there");
    addProgramCheck(b, exe, "compare-with-c", "Compare the speed of Ozone with that of C");

    checkTestDiscovery(b);

    addOzoneInstall(b, exe);
    addOzoneArchive(b, exe, target);
}

/// The object file that `linker.zig` adds to every program. It is made for the oldest system and processor on which a program runs, and always small.
fn addRuntime(b: *std.Build, target: std.Target) std.Build.LazyPath {
    var query: std.Target.Query = .{ .cpu_arch = target.cpu.arch, .os_tag = target.os.tag, .abi = target.abi, .cpu_model = .baseline };
    if (target.os.tag == .macos) query.os_version_min = .{ .semver = .{ .major = 11, .minor = 0, .patch = 0 } };
    const object = b.addObject(.{
        .name = "runtime",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/backend/runtime.zig"), .target = b.resolveTargetQuery(query), .optimize = .ReleaseSmall, .pic = true, .strip = true, .link_libc = true, .stack_check = false, .stack_protector = false, .omit_frame_pointer = false }),
    });
    return object.getEmittedBin();
}

/// `zig build docs`: writes the pages about the compiler itself to `zig-out/docs`, with Zig's
/// own generator; `tools/docs.zig` adds the private functions. Serve the folder to read them, as browsers don't load it from a file:
/// `python3 -m http.server -d zig-out/docs`.
fn addDocs(b: *std.Build, root: *std.Build.Module) void {
    // Not "ozone": the library module has this name, and the viewer crashes on two of them.
    const all = b.addObject(.{ .name = "compiler", .root_module = root });
    const tool = b.addExecutable(.{ .name = "docs", .root_module = b.createModule(.{ .root_source_file = b.path("tools/docs.zig"), .target = b.graph.host }) });
    const run = b.addRunArtifact(tool);
    run.addDirectoryArg(all.getEmittedDocs());
    const install = b.addInstallDirectory(.{ .source_dir = run.addOutputDirectoryArg("docs"), .install_dir = .prefix, .install_subdir = "docs" });
    b.step("docs", "Write the documentation of the compiler to zig-out/docs").dependOn(&install.step);
}

/// `zig build <name>`: runs `tools/<name>.zig` with the compiler of this build.
fn addSearch(b: *std.Build, compiler: *std.Build.Step.Compile, name: []const u8, about: []const u8) void {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    exe.root_module.addAnonymousImport("lexer", .{ .root_source_file = b.path("src/frontend/lexer.zig") });
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addArtifactArg(compiler);
    if (b.args) |args| run.addArgs(args);
    run.has_side_effects = true;
    b.step(name, about).dependOn(&run.step);
}

/// `zig build check-parser -- [changes] [seed]`: runs `tools/check-parser.py`, which compares the parser with the grammar. It gets the
/// parser as a small program of its own, `tools/parse.zig`.
fn addParserCheck(b: *std.Build, compiler: *std.Build.Module) void {
    const exe = b.addExecutable(.{
        .name = "parse",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/parse.zig"), .target = b.graph.host, .optimize = .ReleaseSafe }),
    });
    exe.root_module.addImport("ozone", compiler);
    const run = b.addSystemCommand(&.{"python3"});
    run.addFileArg(b.path("tools/check-parser.py"));
    run.addArtifactArg(exe);
    if (b.args) |args| run.addArgs(args);
    run.has_side_effects = true;
    b.step("check-parser", "Compare the parser with docs/ozone.ebnf: zig build check-parser -- [changes] [seed]").dependOn(&run.step);
}

/// `zig build check-programs` and `zig build check-numbers`: scripts that build small programs with the compiler of this build, start
/// them and compare what they do. The first one also builds every sample of the specification, and the second one tries every
/// calculation at the limits of its types. `zig build every-value` puts each kind of value into each place. `zig build compare-with-c` compares the speed with that of C.
fn addProgramCheck(b: *std.Build, compiler: *std.Build.Step.Compile, comptime name: []const u8, about: []const u8) void {
    const run = b.addSystemCommand(&.{"python3"});
    run.addFileArg(b.path("tools/" ++ name ++ ".py"));
    run.addArtifactArg(compiler);
    if (b.args) |args| run.addArgs(args);
    run.has_side_effects = true;
    b.step(name, about).dependOn(&run.step);
}

const TargetInfo = struct { triple: []const u8, os_name: []const u8, arch_name: []const u8, is_cross: bool };

/// The names of the system and the processor, as they are used in file names.
fn targetInfo(b: *std.Build, target: std.Build.ResolvedTarget) TargetInfo {
    const arch = @tagName(target.result.cpu.arch);
    const os_name = @tagName(target.result.os.tag);
    const os_triple = switch (target.result.os.tag) {
        .linux => "linux-gnu",
        else => os_name,
    };
    const is_cross = target.result.os.tag != builtin.target.os.tag or
        target.result.cpu.arch != builtin.target.cpu.arch;
    return .{
        .triple = b.fmt("{s}-{s}", .{ arch, os_triple }),
        .os_name = os_name,
        .arch_name = arch,
        .is_cross = is_cross,
    };
}

/// Ends the build if a file has tests that `src/root.zig` does not name. Zig would leave them out without a word.
fn checkTestDiscovery(b: *std.Build) void {
    const io = b.graph.io;
    const root_src = b.build_root.handle.readFileAlloc(
        io,
        "src/root.zig",
        b.allocator,
        .limited(4 << 20),
    ) catch return;

    var src_dir = b.build_root.handle.openDir(io, "src", .{ .iterate = true }) catch return;
    defer src_dir.close(io);

    var walker = src_dir.walk(b.allocator) catch return;
    defer walker.deinit();

    var missing: std.ArrayList([]const u8) = .empty;

    while (walker.next(io) catch return) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        // The build runs the tests of these two itself, as they are the beginning of the library and of the program.
        if (std.mem.eql(u8, entry.path, "root.zig") or std.mem.eql(u8, entry.path, "main.zig")) continue;

        const content = src_dir.readFileAlloc(io, entry.path, b.allocator, .limited(8 << 20)) catch continue;
        if (!fileHasTests(content)) continue;

        const owned = b.allocator.dupe(u8, entry.path) catch continue;
        std.mem.replaceScalar(u8, owned, '\\', '/');

        const needle = std.fmt.allocPrint(b.allocator, "@import(\"{s}\")", .{owned}) catch continue;
        if (std.mem.indexOf(u8, root_src, needle) != null) continue;

        missing.append(b.allocator, owned) catch continue;
    }

    if (missing.items.len == 0) return;

    std.debug.print(
        \\
        \\error: {d} file(s) under src/ have tests that NOTHING RUNS.
        \\
        \\Zig only runs a file's tests if something references it, so these
        \\contribute 0 tests while `zig build test` still reports success.
        \\
        \\Add to the test block in src/root.zig:
        \\
    , .{missing.items.len});
    for (missing.items) |p| {
        std.debug.print("    _ = @import(\"{s}\");\n", .{p});
    }
    std.debug.print("\n", .{});
    std.process.exit(1);
}

/// Whether the source has a test.
fn fileHasTests(src: []const u8) bool {
    if (std.mem.startsWith(u8, src, "test \"") or std.mem.startsWith(u8, src, "test {")) return true;
    return std.mem.indexOf(u8, src, "\ntest \"") != null or std.mem.indexOf(u8, src, "\ntest {") != null;
}

/// Makes the install step copy the compiler and the standard library into `~/ozone`.
fn addOzoneInstall(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const home = b.graph.environ_map.get("HOME") orelse
        b.graph.environ_map.get("USERPROFILE") orelse
        std.debug.panic("$HOME not set; cannot run install steps", .{});

    const bin_dest = b.fmt("{s}/ozone/bin", .{home});
    const std_dest = b.fmt("{s}/ozone/std", .{home});

    if (builtin.os.tag == .windows) {
        const ps = b.fmt(
            \\$ErrorActionPreference = "Stop"
            \\New-Item -ItemType Directory -Force -Path "{[bin]s}","{[std]s}","{[home]s}/ozone/deps","{[home]s}/ozone/lib" | Out-Null
            \\Copy-Item -Force zig-out/bin/ozone.exe "{[bin]s}/ozone.exe"
            \\if (Test-Path src/lib/std) {{ Copy-Item -Recurse -Force src/lib/std/* "{[std]s}/" }}
            \\Copy-Item -Recurse -Force deps/* "{[home]s}/ozone/deps/"
            \\Write-Host "Installed compiler to {[bin]s}/ozone.exe"
            \\Write-Host "Synced stdlib/deps to {[home]s}/ozone/"
            \\
        , .{
            .bin = bin_dest,
            .std = std_dest,
            .home = home,
        });
        const install_cmd_ps = b.addSystemCommand(&.{ "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps });
        const install_exe_ps = b.addInstallArtifact(exe, .{});
        install_cmd_ps.step.dependOn(&install_exe_ps.step);
        b.getInstallStep().dependOn(&install_cmd_ps.step);
        return;
    }

    const script = b.fmt(
        \\set -e
        \\mkdir -p "{[bin]s}"
        \\mkdir -p "{[std]s}"
        \\mkdir -p "{[home]s}/ozone/deps"
        \\mkdir -p "{[home]s}/ozone/lib"
        \\cp zig-out/bin/ozone "{[bin]s}/ozone"
        \\if [ -d src/lib/std ]; then rsync -a --exclude=".git" src/lib/std/ "{[std]s}/"; fi
        \\rsync -a --exclude=".git" deps/ "{[home]s}/ozone/deps/"
        \\echo "Installed compiler to {[bin]s}/ozone"
        \\echo "Synced stdlib/deps to {[home]s}/ozone/"
        \\
    , .{
        .bin = bin_dest,
        .std = std_dest,
        .home = home,
    });

    const install_cmd = b.addSystemCommand(&.{ "sh", "-c", script });
    const install_exe = b.addInstallArtifact(exe, .{});
    install_cmd.step.dependOn(&install_exe.step);
    b.getInstallStep().dependOn(&install_cmd.step);
}

/// Adds the step `archive`, which packs the compiler, the language server and the library, with a script that installs them.
fn addOzoneArchive(b: *std.Build, exe: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    const ti = targetInfo(b, target);
    const os_name = ti.os_name;
    const arch_name = ti.arch_name;
    const version = b.graph.environ_map.get("OZONE_VERSION") orelse "dev";
    const bundle = b.fmt("ozone-{s}-{s}-{s}", .{ version, os_name, arch_name });

    const archive_step = b.step("archive", "Package a self-installing, versioned, checksummed toolchain bundle (ozone + kynalyzer + stdlib) for this host");

    const home = b.graph.environ_map.get("HOME") orelse
        b.graph.environ_map.get("USERPROFILE") orelse
        std.debug.panic("$HOME not set; cannot run archive step", .{});

    if (builtin.os.tag == .windows) {
        const ps = b.fmt(
            \\$ErrorActionPreference = "Stop"
            \\$stage = "zig-out/dist/{[bundle]s}"
            \\if (Test-Path $stage) {{ Remove-Item -Recurse -Force $stage }}
            \\New-Item -ItemType Directory -Force -Path "$stage/bin","$stage/lib" | Out-Null
            \\Copy-Item -Force "{[home]s}/ozone/bin/ozone.exe" "$stage/bin/ozone.exe"
            \\# kynalyzer: PURE ZIG (no LLVM link), built from the sibling repo unless OZONE_ARCHIVE_SKIP_KYNALYZER=1,
            \\# matching the Unix path -- skip only when the kynalyzer repo is not checked out.
            \\if ($env:OZONE_ARCHIVE_SKIP_KYNALYZER -eq "1") {{ Write-Host "archive: OZONE_ARCHIVE_SKIP_KYNALYZER=1 -- bundling without kynalyzer" }}
            \\else {{ Push-Location ../kynalyzer; zig build -Dcpu=baseline "-Dozone-src=../lang/src/root.zig"; Pop-Location; Copy-Item -Force "{[home]s}/ozone/bin/kynalyzer.exe" "$stage/bin/kynalyzer.exe" }}
            \\# A -Dstatic-llvm build (the release path) links LLVM into ozone.exe and needs NO DLL -- the
            \\# static prefix has no bin/LLVM-C.dll, so the copy below simply no-ops. It stays only to keep
            \\# a legacy DYNAMIC build (`zig build archive` without -Dstatic-llvm) self-contained, where the
            \\# loader must find LLVM-C.dll in the exe's own directory.
            \\if ($env:OZONE_LLVM_PREFIX) {{ Copy-Item -Force "$env:OZONE_LLVM_PREFIX/bin/LLVM-C.dll" "$stage/bin/" -ErrorAction SilentlyContinue }}
            \\Copy-Item -Recurse -Force "{[home]s}/ozone/std" "$stage/std"
            \\Set-Content "$stage/VERSION" "{[version]s}"
            \\# self-installer: copy the tree into the user's ~/ozone
            \\Set-Content "$stage/install.ps1" '$d="$env:USERPROFILE/ozone"; New-Item -ItemType Directory -Force -Path "$d/bin","$d/lib" | Out-Null; Copy-Item -Recurse -Force ./* "$d/"; Write-Host "Installed Ozone to $d"'
            \\Compress-Archive -Force -Path "$stage/*" -DestinationPath "zig-out/{[bundle]s}.zip"
            \\# SHA256 via .NET types, NOT Get-FileHash: the powershell this build spawns does not
            \\# reliably autoload the Utility module (PSModulePath is not set), so Get-FileHash is
            \\# "not recognized". [System.Security.Cryptography] is always available.
            \\$bytes = [System.IO.File]::ReadAllBytes("zig-out/{[bundle]s}.zip")
            \\$sha = [System.Security.Cryptography.SHA256]::Create().ComputeHash($bytes)
            \\$hex = ($sha | ForEach-Object {{ $_.ToString("x2") }}) -join ""
            \\Set-Content "zig-out/{[bundle]s}.zip.sha256" "$hex  {[bundle]s}.zip"
            \\Write-Host "archive:  zig-out/{[bundle]s}.zip"
            \\Write-Host "checksum: zig-out/{[bundle]s}.zip.sha256"
            \\
        , .{ .bundle = bundle, .home = home, .version = version });
        const cmd = b.addSystemCommand(&.{ "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps });
        cmd.step.dependOn(b.getInstallStep());
        archive_step.dependOn(&cmd.step);
        return;
    }

    const script = b.fmt(
        \\set -e
        \\STAGE="zig-out/dist/{[bundle]s}"
        \\rm -rf "$STAGE"
        \\mkdir -p "$STAGE/bin" "$STAGE/lib"
        \\cp "{[home]s}/ozone/bin/ozone" "$STAGE/bin/ozone"
        \\# kynalyzer: build fresh from the sibling compiler repo (installs to ~/ozone/bin/kynalyzer). It is PURE ZIG
        \\# (no LLVM link -- the LSP only touches the frontend re-exports, not codegen), so it builds on
        \\# any runner with the bundled Zig toolchain alone; pinned to THIS lang checkout via -Dozone-src.
        \\# Set OZONE_ARCHIVE_SKIP_KYNALYZER=1 only to intentionally ship a ozone+stdlib bundle without the LSP
        \\# (e.g. when the kynalyzer repo is not checked out).
        \\if [ "${{OZONE_ARCHIVE_SKIP_KYNALYZER:-0}}" = "1" ]; then
        \\  echo "archive: OZONE_ARCHIVE_SKIP_KYNALYZER=1 -- bundling without kynalyzer (language server)"
        \\else
        \\  ( cd ../kynalyzer && zig build -Dcpu=baseline -Dozone-src=../lang/src/root.zig )
        \\  cp "{[home]s}/ozone/bin/kynalyzer" "$STAGE/bin/kynalyzer"
        \\fi
        \\rsync -a "{[home]s}/ozone/std/" "$STAGE/std/"
        \\printf '%s\n' "{[version]s}" > "$STAGE/VERSION"
        \\# self-installer: copy the tree into the user's ~/ozone
        \\cat > "$STAGE/install.sh" <<'INSTALL'
        \\#!/bin/sh
        \\set -e
        \\D="$HOME/ozone"
        \\mkdir -p "$D/bin" "$D/lib"
        \\cp -R ./bin/* "$D/bin/"
        \\cp -R ./lib/* "$D/lib/"
        \\cp -R ./std "$D/"
        \\[ -d ./deps ] && cp -R ./deps "$D/" || true
        \\echo "Installed Ozone to $D (add $D/bin to PATH)"
        \\INSTALL
        \\chmod +x "$STAGE/install.sh"
        \\tar czf "zig-out/{[bundle]s}.tar.gz" -C zig-out/dist "{[bundle]s}"
        \\# SHA256 checksum next to the archive (sha256sum on Linux, shasum on macOS)
        \\( cd zig-out && {{ command -v sha256sum >/dev/null 2>&1 && sha256sum "{[bundle]s}.tar.gz" || shasum -a 256 "{[bundle]s}.tar.gz"; }} > "{[bundle]s}.tar.gz.sha256" )
        \\echo "archive:  zig-out/{[bundle]s}.tar.gz"
        \\echo "checksum: zig-out/{[bundle]s}.tar.gz.sha256"
        \\
    , .{ .bundle = bundle, .home = home, .version = version });

    const cmd = b.addSystemCommand(&.{ "sh", "-c", script });
    cmd.step.dependOn(b.getInstallStep());
    _ = exe;
    archive_step.dependOn(&cmd.step);
}
