"""Bzlmod extension generating @nix_nixpkgs from nix/nix.lock.json."""

def _safe_target_name(store_name):
    return store_name.replace(".", "_").replace("+", "plus")

def _nix_nixpkgs_repo_impl(rctx):
    lock_data = json.decode(rctx.read(rctx.attr.lock))
    cache_url = lock_data["cacheUrl"]
    trusted_pub_key = lock_data["trustedPubKey"]
    packages = lock_data["packages"]

    # Symlink unix_cc_toolchain_config.bzl from @rules_cc (matches @local_config_cc pattern
    # to avoid Bzlmod visibility restrictions on loading @rules_cc//cc/private/... directly).
    rctx.symlink(
        Label("@rules_cc//cc/private/toolchain:unix_cc_toolchain_config.bzl"),
        "cc_toolchain_config.bzl",
    )

    # Identify key store paths from the lockfile.
    gcc_wrapper_name = ""
    binutils_wrapper_name = ""
    zlib_out_name = ""
    zlib_dev_name = ""
    bash_name = ""
    coreutils_name = ""
    openjdk27_name = ""
    nix_static_name = ""
    for sname in sorted(packages.keys()):
        if "-gcc-wrapper-" in sname:
            gcc_wrapper_name = sname
        elif "-binutils-wrapper-" in sname:
            binutils_wrapper_name = sname
        elif sname.endswith("-zlib-1.3.1"):
            zlib_out_name = sname
        elif sname.endswith("-zlib-1.3.1-dev"):
            zlib_dev_name = sname
        elif "-bash-5.2p37" in sname:
            bash_name = sname
        elif "-coreutils-" in sname:
            coreutils_name = sname
        elif "-openjdk-headless-27" in sname:
            openjdk27_name = sname
        elif "-nix-static-" in sname and not sname.endswith("-dev") and not sname.endswith("-doc") and not sname.endswith("-man"):
            nix_static_name = sname

    if not gcc_wrapper_name or not binutils_wrapper_name:
        fail("nix.lock.json missing gcc-wrapper or binutils-wrapper")
    if not bash_name:
        fail("nix.lock.json missing bash")

    gcc_wrapper_path = packages[gcc_wrapper_name]["storePath"]
    binutils_wrapper_path = packages[binutils_wrapper_name]["storePath"]

    # Compute transitive closure for gcc-wrapper so cc_toolchain only drags its 28 deps.
    gcc_closure = {}
    queue = [gcc_wrapper_name]
    for _ in range(len(packages) * 2 + 1):
        if not queue:
            break
        cur = queue.pop(0)
        if cur in gcc_closure or cur not in packages:
            continue
        gcc_closure[cur] = packages[cur]
        for ref in packages[cur].get("references", []):
            if ref in packages and ref not in gcc_closure:
                queue.append(ref)

    # Generate thin wrapper scripts in bin/ that invoke the Nix store tools.
    # Because these execute after bb_runner hydrates __nix_store__/*.nar into /nix/store,
    # their shebangs and target paths resolve natively with zero namespaces/mounts.
    tool_map = {
        "gcc": "{}/bin/gcc".format(gcc_wrapper_path),
        "gxx": "{}/bin/g++".format(gcc_wrapper_path),
        "cpp": "{}/bin/cpp".format(gcc_wrapper_path),
        "ar": "{}/bin/ar".format(binutils_wrapper_path),
        "ld": "{}/bin/ld".format(binutils_wrapper_path),
        "nm": "{}/bin/nm".format(binutils_wrapper_path),
        "objcopy": "{}/bin/objcopy".format(binutils_wrapper_path),
        "objdump": "{}/bin/objdump".format(binutils_wrapper_path),
        "strip": "{}/bin/strip".format(binutils_wrapper_path),
        "gcov": "{}/bin/gcov".format(gcc_wrapper_path),
    }
    wrapper_files = []
    for name, target in tool_map.items():
        rel = "bin/{}".format(name)
        rctx.file(
            rel,
            "#!/bin/sh\nexec '{}' \"$@\"\n".format(target),
            executable = True,
        )
        wrapper_files.append(rel)

    lines = [
        'load("@nix_bazel_rbe//bazel/nix:rules.bzl", "nix_alias", "nix_cc_library", "nix_substitute", "nix_unresolved_symlink")',
        'load("@nix_bazel_rbe//bazel/nix:java.bzl", "nix_bootclasspath")',
        'load("@rules_cc//cc/toolchains:cc_toolchain.bzl", "cc_toolchain")',
        'load("@rules_java//java/toolchains:java_runtime.bzl", "java_runtime")',
        'load("@rules_java//toolchains:default_java_toolchain.bzl", "PREBUILT_TOOLCHAIN_CONFIGURATION", "VANILLA_TOOLCHAIN_CONFIGURATION", "default_java_toolchain")',
        'load(":cc_toolchain_config.bzl", "cc_toolchain_config")',
        "",
        'package(default_visibility = ["//visibility:public"])',
        "",
    ]

    for sname in sorted(packages.keys()):
        entry = packages[sname]
        tname = _safe_target_name(sname)
        dep_labels = [
            '":%s"' % _safe_target_name(ref)
            for ref in entry.get("references", [])
            if ref in packages and ref != sname
        ]
        lines.append("nix_substitute(")
        lines.append('    name = "{}",'.format(tname))
        lines.append('    cache_url = "{}",'.format(cache_url))
        lines.append('    store_path = "{}",'.format(entry["storePath"]))
        lines.append('    url = "{}",'.format(entry["url"]))
        lines.append('    compression = "{}",'.format(entry.get("compression", "xz")))
        lines.append('    file_hash = "{}",'.format(entry.get("fileHash", "")))
        lines.append('    nar_hash = "{}",'.format(entry["narHash"]))
        lines.append("    nar_size = {},".format(entry.get("narSize", 0)))
        lines.append("    references = {},".format(json.encode(entry.get("references", []))))
        lines.append('    sig = "{}",'.format(entry["sig"]))
        lines.append('    trusted_pub_key = "{}",'.format(trusted_pub_key))
        lines.append("    deps = [{}],".format(", ".join(dep_labels)))
        lines.append(")")
        lines.append("")

    # Convenient aliases preserving NixStoreInfo, runfiles, and friendly TemplateVariableInfo names.
    lines.append('nix_alias(name = "gcc_wrapper", drv = ":{}")'.format(_safe_target_name(gcc_wrapper_name)))
    lines.append('nix_alias(name = "binutils_wrapper", drv = ":{}")'.format(_safe_target_name(binutils_wrapper_name)))
    lines.append('nix_alias(name = "bash", drv = ":{}")'.format(_safe_target_name(bash_name)))
    if coreutils_name:
        lines.append('nix_alias(name = "coreutils", drv = ":{}")'.format(_safe_target_name(coreutils_name)))
    if nix_static_name:
        lines.append('nix_alias(name = "nix_static", drv = ":{}")'.format(_safe_target_name(nix_static_name)))
    if zlib_out_name and zlib_dev_name:
        lines.append('nix_alias(name = "zlib_out_drv", drv = ":{}")'.format(_safe_target_name(zlib_out_name)))
        lines.append('nix_alias(name = "zlib_dev_drv", drv = ":{}")'.format(_safe_target_name(zlib_dev_name)))
        lines.append("")
        lines.append("nix_cc_library(")
        lines.append('    name = "zlib",')
        lines.append('    drv = ":{}",'.format(_safe_target_name(zlib_out_name)))
        lines.append('    dev_drv = ":{}",'.format(_safe_target_name(zlib_dev_name)))
        lines.append('    link_libs = ["z"],')
        lines.append(")")
    lines.append("")

    # Dynamic C++ runtime libraries required when cc_binary / cc_test executables
    # linked against the Nix gcc-14.2.0 toolchain execute on remote RBE pods
    # (especially on a cold pod or under Landlock LSM isolation).
    cxx_runtime_targets = []
    for sname in sorted(packages.keys()):
        if (
            sname.endswith("-glibc-2.40-66") or
            sname.endswith("-gcc-14.2.0-lib") or
            sname.endswith("-gcc-14.2.0-libgcc") or
            sname.endswith("-xgcc-13.3.0-libgcc") or
            "-libidn2-" in sname or
            "-libunistring-" in sname
        ):
            cxx_runtime_targets.append('":%s"' % _safe_target_name(sname))
    lines.append("filegroup(")
    lines.append('    name = "cxx_runtime",')
    lines.append("    srcs = [{}],".format(", ".join(cxx_runtime_targets)))
    lines.append(")")
    lines.append("")

    # Bundle the 28-package gcc-wrapper closure + thin wrapper scripts as cc_toolchain files.
    gcc_closure_targets = [
        '":%s"' % _safe_target_name(k)
        for k in sorted(gcc_closure.keys())
    ]
    wrapper_targets = ['"%s"' % w for w in wrapper_files]
    lines.append("filegroup(")
    lines.append('    name = "cc_all_files",')
    lines.append("    srcs = [{}],".format(", ".join(wrapper_targets + gcc_closure_targets)))
    lines.append(")")
    lines.append("")

    lines.append("cc_toolchain_config(")
    lines.append('    name = "nix_cc_toolchain_config",')
    lines.append('    cpu = "k8",')
    lines.append('    compiler = "gcc",')
    lines.append('    toolchain_identifier = "nix-gcc-14.2.0",')
    lines.append('    host_system_name = "x86_64-unknown-linux-gnu",')
    lines.append('    target_system_name = "x86_64-unknown-linux-gnu",')
    lines.append('    target_libc = "glibc-2.40",')
    lines.append('    abi_version = "gcc-14",')
    lines.append('    abi_libc_version = "glibc-2.40",')
    lines.append('    cxx_builtin_include_directories = ["/nix/store"],')
    lines.append("    tool_paths = {")
    for k, rel in [
        ("ar", "bin/ar"),
        ("ld", "bin/ld"),
        ("cpp", "bin/cpp"),
        ("gcc", "bin/gcc"),
        ("gcov", "bin/gcov"),
        ("nm", "bin/nm"),
        ("objcopy", "bin/objcopy"),
        ("objdump", "bin/objdump"),
        ("strip", "bin/strip"),
    ]:
        lines.append('        "{}": "{}",'.format(k, rel))
    lines.append("    },")
    lines.append('    compile_flags = ["-no-canonical-prefixes", "-fno-canonical-system-headers", "-fno-omit-frame-pointer"],')
    lines.append('    cxx_flags = ["-std=c++17"],')
    lines.append('    link_flags = ["-no-canonical-prefixes", "-Wl,-no-as-needed", "-pass-exit-codes"],')
    lines.append('    link_libs = ["-Wl,--push-state,-as-needed", "-lstdc++", "-Wl,--pop-state", "-Wl,--push-state,-as-needed", "-lm", "-Wl,--pop-state"],')
    lines.append("    opt_compile_flags = [\"-g0\", \"-O2\", \"-DNDEBUG\"],")
    lines.append("    dbg_compile_flags = [\"-g\"],")
    lines.append("    fastbuild_compile_flags = [],")
    lines.append("    conly_flags = [],")
    lines.append("    all_compile_flags = [],")
    lines.append("    opt_link_flags = [\"-Wl,--gc-sections\"],")
    lines.append("    supports_start_end_lib = True,")
    lines.append(")")
    lines.append("")

    lines.append("cc_toolchain(")
    lines.append('    name = "nix_cc_compiler_k8",')
    lines.append('    all_files = ":cc_all_files",')
    lines.append('    ar_files = ":cc_all_files",')
    lines.append('    as_files = ":cc_all_files",')
    lines.append('    compiler_files = ":cc_all_files",')
    lines.append('    dwp_files = ":cc_all_files",')
    lines.append('    linker_files = ":cc_all_files",')
    lines.append('    objcopy_files = ":cc_all_files",')
    lines.append('    strip_files = ":cc_all_files",')
    lines.append("    supports_param_files = 1,")
    lines.append('    toolchain_config = ":nix_cc_toolchain_config",')
    lines.append('    toolchain_identifier = "nix-gcc-14.2.0",')
    lines.append(")")
    lines.append("")

    lines.append("toolchain(")
    lines.append('    name = "cc_toolchain",')
    lines.append("    exec_compatible_with = [")
    lines.append('        "@platforms//os:linux",')
    lines.append('        "@platforms//cpu:x86_64",')
    lines.append("    ],")
    lines.append("    target_compatible_with = [")
    lines.append('        "@platforms//os:linux",')
    lines.append('        "@platforms//cpu:x86_64",')
    lines.append('        "@nix_bazel_rbe//bazel/nix:glibc_2_40_nix",')
    lines.append("    ],")
    lines.append('    toolchain = ":nix_cc_compiler_k8",')
    lines.append('    toolchain_type = "@bazel_tools//tools/cpp:toolchain_type",')
    lines.append(")")
    lines.append("")

    if openjdk27_name:
        jdk_store_path = packages[openjdk27_name]["storePath"]
        jdk_closure = {}
        jqueue = [openjdk27_name]
        for _ in range(len(packages) * 2 + 1):
            if not jqueue:
                break
            cur = jqueue.pop(0)
            if cur in jdk_closure or cur not in packages:
                continue
            jdk_closure[cur] = packages[cur]
            for ref in packages[cur].get("references", []):
                if ref in packages and ref not in jdk_closure:
                    jqueue.append(ref)

        for tool in ["java", "javac", "jar"]:
            rctx.file(
                "jdk27_home/bin/{}".format(tool),
                "#!/bin/sh\nexec '{}/lib/openjdk/bin/{}' \"$@\"\n".format(jdk_store_path, tool),
                executable = True,
            )

        lines.append('nix_alias(name = "jdk27", drv = ":{}")'.format(_safe_target_name(openjdk27_name)))
        lines.append('nix_alias(name = "jdk", drv = ":jdk27")')
        lines.append("")
        for sym_name in ["release", "lib", "conf"]:
            lines.append("nix_unresolved_symlink(")
            lines.append('    name = "jdk27_{}_sym",'.format(sym_name))
            lines.append('    out_name = "jdk27_home/{}",'.format(sym_name))
            lines.append('    target_path = "{}/lib/openjdk/{}",'.format(jdk_store_path, sym_name))
            lines.append(")")
            lines.append("")

        jdk_closure_targets = [
            '":%s"' % _safe_target_name(k)
            for k in sorted(jdk_closure.keys())
        ]
        jdk_srcs = [
            '"jdk27_home/bin/java"',
            '"jdk27_home/bin/javac"',
            '"jdk27_home/bin/jar"',
            '":jdk27_release_sym"',
            '":jdk27_lib_sym"',
            '":jdk27_conf_sym"',
        ] + jdk_closure_targets

        lines.append("java_runtime(")
        lines.append('    name = "nix_jdk27_runtime",')
        lines.append('    java = "jdk27_home/bin/java",')
        lines.append("    srcs = [{}],".format(", ".join(jdk_srcs)))
        lines.append("    version = 27,")
        lines.append(")")
        lines.append("")

        lines.append("config_setting(")
        lines.append('    name = "nix_jdk_27_runtime_setting",')
        lines.append('    values = {"java_runtime_version": "nix_jdk_27"},')
        lines.append(")")
        lines.append("")

        lines.append("toolchain(")
        lines.append('    name = "nix_jdk27_runtime_toolchain",')
        lines.append("    target_compatible_with = [")
        lines.append('        "@platforms//os:linux",')
        lines.append('        "@platforms//cpu:x86_64",')
        lines.append("    ],")
        lines.append('    target_settings = [":nix_jdk_27_runtime_setting"],')
        lines.append('    toolchain = ":nix_jdk27_runtime",')
        lines.append('    toolchain_type = "@bazel_tools//tools/jdk:runtime_toolchain_type",')
        lines.append(")")
        lines.append("")

        lines.append("toolchain(")
        lines.append('    name = "nix_jdk27_bootstrap_toolchain",')
        lines.append("    exec_compatible_with = [")
        lines.append('        "@platforms//os:linux",')
        lines.append('        "@platforms//cpu:x86_64",')
        lines.append("    ],")
        lines.append('    target_settings = [":nix_jdk_27_runtime_setting"],')
        lines.append('    toolchain = ":nix_jdk27_runtime",')
        lines.append('    toolchain_type = "@bazel_tools//tools/jdk:bootstrap_runtime_toolchain_type",')
        lines.append(")")
        lines.append("")

        lines.append("nix_bootclasspath(")
        lines.append('    name = "nix_jdk27_bootclasspath",')
        lines.append('    jdk_drv = ":jdk27",')
        lines.append(")")
        lines.append("")

        lines.append("default_java_toolchain(")
        lines.append('    name = "nix_java27_toolchain",')
        lines.append("    configuration = VANILLA_TOOLCHAIN_CONFIGURATION | PREBUILT_TOOLCHAIN_CONFIGURATION,")
        lines.append('    java_runtime = ":nix_jdk27_runtime",')
        lines.append('    bootclasspath = [":nix_jdk27_bootclasspath"],')
        lines.append('    source_version = "27",')
        lines.append('    target_version = "27",')
        lines.append("    forcibly_disable_header_compilation = True,")
        lines.append('    misc = ["-g", "-parameters"],')
        lines.append("    exec_compatible_with = [")
        lines.append('        "@platforms//os:linux",')
        lines.append('        "@platforms//cpu:x86_64",')
        lines.append("    ],")
        lines.append(")")
        lines.append("")

    rctx.file("BUILD.bazel", "\n".join(lines))

_nix_nixpkgs_repo = repository_rule(
    implementation = _nix_nixpkgs_repo_impl,
    attrs = {
        "lock": attr.label(mandatory = True, allow_single_file = True),
    },
)

_from_lock = tag_class(
    attrs = {
        "name": attr.string(default = "nix_nixpkgs"),
        "lock": attr.label(mandatory = True, allow_single_file = True),
    },
)

def _nix_extension_impl(mctx):
    for mod in mctx.modules:
        for tag in mod.tags.from_lock:
            _nix_nixpkgs_repo(name = tag.name, lock = tag.lock)

nix = module_extension(
    implementation = _nix_extension_impl,
    tag_classes = {"from_lock": _from_lock},
)
