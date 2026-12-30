"""Bazel rules for native Nix substitution, derivation builds, and bidirectional interop.

All Nix store outputs travel through Bazel's action graph as regular `.nar`
File artifacts under `__nix_store__/<hash>-<name>.nar`. This avoids Bazel's
TreeArtifact restriction against cross-derivation / dangling symlinks while
letting Buildbarn's patched bb_runner unpack each immutable store path once per
pod into `/nix/store` without namespaces or bind mounts.
"""

load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load(
    ":hash.bzl",
    "compute_nix_store_path",
    "expand_nix_store_paths",
    "make_var_name",
)
load(":providers.bzl", "NixStoreInfo")

def _store_name(store_path):
    return store_path.rsplit("/", 1)[-1]

def _nix_substitute_impl(ctx):
    sname = _store_name(ctx.attr.store_path)
    out_nar = ctx.actions.declare_file("__nix_store__/{}.nar".format(sname))
    out_refs = ctx.actions.declare_file("__nix_store__/{}.refs.json".format(sname))

    args = ctx.actions.args()
    args.add("--cache-url", ctx.attr.cache_url)
    args.add("--store-path", ctx.attr.store_path)
    args.add("--url", ctx.attr.url)
    args.add("--compression", ctx.attr.compression)
    args.add("--file-hash", ctx.attr.file_hash)
    args.add("--nar-hash", ctx.attr.nar_hash)
    args.add("--nar-size", str(ctx.attr.nar_size))
    args.add("--references", ",".join(ctx.attr.references))
    args.add("--sig", ctx.attr.sig)
    args.add("--trusted-pub-key", ctx.attr.trusted_pub_key)
    args.add("--out-nar", out_nar.path)
    args.add("--out-refs", out_refs.path)

    ctx.actions.run(
        outputs = [out_nar, out_refs],
        executable = ctx.executable._substituter,
        arguments = [args],
        mnemonic = "NixSubstitute",
        progress_message = "Substituting Nix store path {}".format(sname),
        # Allow network egress on dedicated RBE queue or local fallback for cache.nixos.org.
        execution_requirements = {"requires-network": "1"},
    )

    transitive_deps = [d[NixStoreInfo].transitive_nars for d in ctx.attr.deps]
    transitive_nars = depset([out_nar], transitive = transitive_deps)

    return [
        DefaultInfo(
            files = depset([out_nar, out_refs]),
            runfiles = ctx.runfiles(transitive_files = transitive_nars),
        ),
        NixStoreInfo(
            store_path = ctx.attr.store_path,
            store_name = sname,
            nar = out_nar,
            refs = out_refs,
            transitive_nars = transitive_nars,
            outputs = {"out": None},
        ),
        platform_common.TemplateVariableInfo({
            make_var_name(ctx.label.name): ctx.attr.store_path,
        }),
    ]

nix_substitute = rule(
    implementation = _nix_substitute_impl,
    doc = "Substitutes an immutable Nix store path from a binary cache (e.g. cache.nixos.org) directly into Buildbarn CAS as a .nar File.",
    attrs = {
        "cache_url": attr.string(default = "https://cache.nixos.org"),
        "store_path": attr.string(mandatory = True),
        "url": attr.string(mandatory = True),
        "compression": attr.string(default = "xz"),
        "file_hash": attr.string(default = ""),
        "nar_hash": attr.string(mandatory = True),
        "nar_size": attr.int(default = 0),
        "references": attr.string_list(default = []),
        "sig": attr.string(mandatory = True),
        "trusted_pub_key": attr.string(
            default = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=",
        ),
        "deps": attr.label_list(providers = [NixStoreInfo], default = []),
        "_substituter": attr.label(
            default = Label("//cmd/nix_substituter"),
            executable = True,
            cfg = "exec",
        ),
    },
    provides = [NixStoreInfo],
)

def _nix_alias_impl(ctx):
    info = ctx.attr.drv[NixStoreInfo]
    return [
        DefaultInfo(
            files = ctx.attr.drv[DefaultInfo].files,
            runfiles = ctx.runfiles(transitive_files = info.transitive_nars),
        ),
        info,
        platform_common.TemplateVariableInfo({
            make_var_name(ctx.label.name): info.store_path,
        }),
    ]

nix_alias = rule(
    implementation = _nix_alias_impl,
    doc = "Friendly-named alias preserving NixStoreInfo, runfiles, and emitting NIX_STORE_PATH_<NAME>.",
    attrs = {
        "drv": attr.label(mandatory = True, providers = [NixStoreInfo]),
    },
    provides = [NixStoreInfo],
)

def _nix_derivation_impl(ctx):
    dep_targets = list(ctx.attr.input_drvs)
    all_deps = list(dep_targets)
    if not ctx.attr.builder:
        default_bash = ctx.attr._default_bash
        builder = "{}/bin/bash".format(default_bash[NixStoreInfo].store_path)
        all_deps.append(default_bash)
    else:
        builder = expand_nix_store_paths(ctx, ctx.attr.builder, dep_targets, NixStoreInfo)

    expanded_args = [
        expand_nix_store_paths(ctx, a, dep_targets, NixStoreInfo)
        for a in ctx.attr.builder_args
    ]
    expanded_env = {
        k: expand_nix_store_paths(ctx, v, dep_targets, NixStoreInfo)
        for k, v in ctx.attr.env.items()
    }

    store_path = ctx.attr.store_path
    if not store_path:
        parts = [
            "builder=" + builder,
        ]
        for a in expanded_args:
            parts.append("arg=" + a)
        for k in sorted(expanded_env.keys()):
            parts.append("env={}={}".format(k, expanded_env[k]))
        for k in sorted(ctx.attr.src_env_files.keys()):
            parts.append("src_env={}={}".format(k, ctx.attr.src_env_files[k]))
        for f in sorted([f.path for f in ctx.files.input_srcs]):
            parts.append("src=" + f)
        for sp in sorted([d[NixStoreInfo].store_path for d in all_deps]):
            parts.append("drv=" + sp)
        store_path = compute_nix_store_path(
            "nix_derivation",
            ctx.label,
            ctx.attr.store_name or ctx.label.name,
            parts,
        )

    sname = _store_name(store_path)
    out_nar = ctx.actions.declare_file("__nix_store__/{}.nar".format(sname))
    out_refs = ctx.actions.declare_file("__nix_store__/{}.refs.json".format(sname))

    # Gather transitive .nar inputs from input_drvs (+ default bash if used) and optional source files.
    nar_depsets = [d[NixStoreInfo].transitive_nars for d in all_deps]
    transitive_inputs = depset(
        direct = ctx.files.input_srcs,
        transitive = nar_depsets,
    )

    # BAZEL_NIX_DRV_OUTPUTS tells bb_runner's NixStoreResolvingRunner which
    # /nix/store/<hash>-<name> directories to provision and capture back to .nar.
    drv_outputs_spec = "out={}:{}:{}".format(
        store_path,
        out_nar.path,
        out_refs.path,
    )

    env = dict(expanded_env)
    env["NIX_STORE"] = "/nix/store"
    env["BAZEL_NIX_DRV_OUTPUTS"] = drv_outputs_spec
    env["NIX_BUILD_TOP"] = "."

    # Build a small helper script in execroot so `ctx.actions.run` invokes a
    # valid action executable and bb_runner hydrates __nix_store__/*.nar before
    # executing the Nix builder (which typically lives at /nix/store/...-bash).
    script = ctx.actions.declare_file("{}_drv_entry.sh".format(ctx.label.name))
    quoted_args = " ".join(["'{}'".format(a.replace("'", "'\"'\"'")) for a in expanded_args])
    src_exports = "\n".join([
        "export {}=\"$PWD/{}\"".format(k, v.replace("'", "'\"'\"'"))
        for k, v in ctx.attr.src_env_files.items()
    ])
    ctx.actions.write(
        output = script,
        content = (
            "#!/bin/sh\n" +
            "set -eu\n" +
            src_exports + "\n" +
            "exec '{}' {}\n".format(builder.replace("'", "'\"'\"'"), quoted_args)
        ),
        is_executable = True,
    )

    ctx.actions.run(
        inputs = transitive_inputs,
        outputs = [out_nar, out_refs],
        executable = script,
        env = env,
        mnemonic = "NixBuild",
        progress_message = "Realizing Nix derivation {}".format(sname),
    )

    transitive_nars = depset([out_nar], transitive = nar_depsets)

    return [
        DefaultInfo(
            files = depset([out_nar, out_refs]),
            runfiles = ctx.runfiles(transitive_files = transitive_nars),
        ),
        NixStoreInfo(
            store_path = store_path,
            store_name = sname,
            nar = out_nar,
            refs = out_refs,
            transitive_nars = transitive_nars,
            outputs = {"out": None},
        ),
        platform_common.TemplateVariableInfo({
            make_var_name(ctx.label.name): store_path,
        }),
    ]

nix_derivation = rule(
    implementation = _nix_derivation_impl,
    doc = "Realizes a Nix derivation on Buildbarn RBE, exporting its output as a canonical .nar File.",
    attrs = {
        "store_path": attr.string(
            default = "",
            doc = "Optional explicit /nix/store/<hash>-<name>; auto-computed deterministically when omitted.",
        ),
        "store_name": attr.string(
            default = "",
            doc = "Store path name suffix used when computing store_path (defaults to target name).",
        ),
        "builder": attr.string(
            default = "",
            doc = "Builder executable (supports $(nix_store_path ...)). Defaults to @nix_nixpkgs//:bash/bin/bash.",
        ),
        "builder_args": attr.string_list(default = []),
        "env": attr.string_dict(default = {}),
        "src_env_files": attr.string_dict(
            default = {},
            doc = "Map of env var name -> execroot-relative path to export as $PWD/<path>.",
        ),
        "input_drvs": attr.label_list(providers = [NixStoreInfo], default = []),
        "input_srcs": attr.label_list(allow_files = True, default = []),
        "_default_bash": attr.label(
            default = Label("@nix_nixpkgs//:bash"),
            providers = [NixStoreInfo],
        ),
    },
    provides = [NixStoreInfo],
)

def _bazel_to_nix_store_impl(ctx):
    expanded_symlinks = {
        rel: expand_nix_store_paths(ctx, target, ctx.attr.deps, NixStoreInfo)
        for rel, target in ctx.attr.symlinks.items()
    }

    store_path = ctx.attr.store_path
    if not store_path:
        parts = [
            "dest_prefix=" + ctx.attr.dest_prefix,
            "executable=" + str(ctx.attr.executable),
        ]
        for p in sorted([f.path for f in ctx.files.srcs]):
            parts.append("src=" + p)
        for tgt in sorted(ctx.attr.file_map.keys(), key = lambda t: str(t.label)):
            parts.append("file_map={}={}".format(tgt.label, ctx.attr.file_map[tgt]))
        for rel in sorted(expanded_symlinks.keys()):
            parts.append("sym={}={}".format(rel, expanded_symlinks[rel]))
        for sp in sorted([d[NixStoreInfo].store_path for d in ctx.attr.deps]):
            parts.append("dep=" + sp)
        store_path = compute_nix_store_path(
            "bazel_to_nix_store",
            ctx.label,
            ctx.attr.store_name or ctx.label.name,
            parts,
        )

    sname = _store_name(store_path)
    out_nar = ctx.actions.declare_file("__nix_store__/{}.nar".format(sname))
    out_refs = ctx.actions.declare_file("__nix_store__/{}.refs.json".format(sname))

    args = ctx.actions.args()
    args.add("--store-path", store_path)
    args.add("--out-nar", out_nar.path)
    args.add("--out-refs", out_refs.path)

    prefix = ctx.attr.dest_prefix.strip("/")
    inputs = list(ctx.files.srcs)
    for f in ctx.files.srcs:
        rel = f.basename if not prefix else "{}/{}".format(prefix, f.basename)
        spec = "{}:{}".format(f.path, rel)
        if ctx.attr.executable or rel.startswith("bin/"):
            spec += ":exec"
        args.add("--file", spec)

    for tgt, rel in ctx.attr.file_map.items():
        tgt_files = tgt.files.to_list()
        if len(tgt_files) != 1:
            fail("file_map entry {} must produce exactly 1 file, got {}".format(tgt.label, len(tgt_files)))
        f = tgt_files[0]
        inputs.append(f)
        spec = "{}:{}".format(f.path, rel)
        if ctx.attr.executable or rel.startswith("bin/"):
            spec += ":exec"
        args.add("--file", spec)

    for rel, target in expanded_symlinks.items():
        args.add("--symlink", "{}:{}".format(target, rel))

    ctx.actions.run(
        inputs = inputs,
        outputs = [out_nar, out_refs],
        executable = ctx.executable._packer,
        arguments = [args],
        mnemonic = "BazelToNix",
        progress_message = "Packing Bazel outputs into Nix store path {}".format(sname),
    )

    dep_nars = [d[NixStoreInfo].transitive_nars for d in ctx.attr.deps]
    transitive_nars = depset([out_nar], transitive = dep_nars)
    return [
        DefaultInfo(
            files = depset([out_nar, out_refs]),
            runfiles = ctx.runfiles(transitive_files = transitive_nars),
        ),
        NixStoreInfo(
            store_path = store_path,
            store_name = sname,
            nar = out_nar,
            refs = out_refs,
            transitive_nars = transitive_nars,
            outputs = {"out": None},
        ),
        platform_common.TemplateVariableInfo({
            make_var_name(ctx.label.name): store_path,
        }),
    ]

bazel_to_nix_store = rule(
    implementation = _bazel_to_nix_store_impl,
    doc = "Packages Bazel target outputs (and optional cross-store symlinks) into a Nix .nar artifact for consumption by nix_derivation.",
    attrs = {
        "store_path": attr.string(
            default = "",
            doc = "Optional explicit /nix/store/<hash>-<name>; auto-computed deterministically when omitted.",
        ),
        "store_name": attr.string(
            default = "",
            doc = "Store path name suffix used when computing store_path (defaults to target name).",
        ),
        "srcs": attr.label_list(allow_files = True, default = []),
        "file_map": attr.label_keyed_string_dict(
            allow_files = True,
            default = {},
            doc = "Map of single-file label -> destination path inside the store output (e.g. bin/codegen-tool).",
        ),
        "deps": attr.label_list(
            providers = [NixStoreInfo],
            default = [],
            doc = "Additional Nix store dependencies (e.g. runtime JDK/bash) merged into transitive_nars.",
        ),
        "dest_prefix": attr.string(default = ""),
        "executable": attr.bool(default = False),
        "symlinks": attr.string_dict(
            default = {},
            doc = "Map of destination relative path -> symlink target (supports $(nix_store_path ...)).",
        ),
        "_packer": attr.label(
            default = Label("//cmd/nix_packer"),
            executable = True,
            cfg = "exec",
        ),
    },
    provides = [NixStoreInfo],
)

def _nix_expr_impl(ctx):
    nix_static_info = ctx.attr._nix_static[NixStoreInfo]
    store_path = ctx.attr.store_path
    if not store_path:
        parts = [
            "expr=" + ctx.file.expr.path,
            "nix_static=" + nix_static_info.store_path,
        ]
        for pair in sorted(["{}={}".format(param_name, tgt[NixStoreInfo].store_path) for tgt, param_name in ctx.attr.drvs.items()]):
            parts.append("drv=" + pair)
        for k in sorted(ctx.attr.string_args.keys()):
            parts.append("arg={}={}".format(k, ctx.attr.string_args[k]))
        for o in sorted(ctx.attr.outs):
            parts.append("out=" + o)
        store_path = compute_nix_store_path(
            "nix_expr",
            ctx.label,
            ctx.attr.store_name or ctx.label.name,
            parts,
        )

    sname = _store_name(store_path)
    out_nar = ctx.actions.declare_file("__nix_store__/{}.nar".format(sname))
    out_refs = ctx.actions.declare_file("__nix_store__/{}.refs.json".format(sname))

    nar_depsets = [tgt[NixStoreInfo].transitive_nars for tgt in ctx.attr.drvs.keys()] + [nix_static_info.transitive_nars]
    transitive_inputs = depset([ctx.file.expr], transitive = nar_depsets)

    args = ctx.actions.args()
    args.add("--nix-instantiate", "{}/bin/nix-instantiate".format(nix_static_info.store_path))
    args.add("--expr", ctx.file.expr.path)
    args.add("--store-path", store_path)
    for tgt, param_name in ctx.attr.drvs.items():
        args.add("--arg", "{}={}".format(param_name, tgt[NixStoreInfo].store_path))
    for k, v in ctx.attr.string_args.items():
        args.add("--arg", "{}={}".format(k, v))

    env = {
        "NIX_STORE": "/nix/store",
        "NIX_BUILD_TOP": ".",
        "BAZEL_NIX_DRV_OUTPUTS": "out={}:{}:{}".format(
            store_path,
            out_nar.path,
            out_refs.path,
        ),
    }

    ctx.actions.run(
        inputs = transitive_inputs,
        outputs = [out_nar, out_refs],
        executable = ctx.executable._runner,
        arguments = [args],
        env = env,
        mnemonic = "NixExprBuild",
        progress_message = "Evaluating & realizing Nix expression {} -> {}".format(ctx.file.expr.basename, sname),
    )

    default_files = [out_nar, out_refs]
    if ctx.attr.outs:
        extracted_files = []
        extract_args = ctx.actions.args()
        extract_args.add("--nar", out_nar.path)
        for rel in ctx.attr.outs:
            out_file = ctx.actions.declare_file("{}_outs/{}".format(ctx.label.name, rel))
            extract_args.add("--extract", "{}:{}".format(rel, out_file.path))
            extracted_files.append(out_file)
        ctx.actions.run(
            inputs = [out_nar],
            outputs = extracted_files,
            executable = ctx.executable._extractor,
            arguments = [extract_args],
            mnemonic = "NixExtract",
            progress_message = "Extracting {} outputs from {}".format(len(extracted_files), sname),
        )
        default_files = extracted_files

    transitive_nars = depset([out_nar], transitive = nar_depsets)
    return [
        DefaultInfo(
            files = depset(default_files),
            runfiles = ctx.runfiles(transitive_files = transitive_nars),
        ),
        NixStoreInfo(
            store_path = store_path,
            store_name = sname,
            nar = out_nar,
            refs = out_refs,
            transitive_nars = transitive_nars,
            outputs = {"out": None},
        ),
        platform_common.TemplateVariableInfo({
            make_var_name(ctx.label.name): store_path,
        }),
    ]

nix_expr = rule(
    implementation = _nix_expr_impl,
    doc = "Evaluates a real `.nix` derivation expression on Buildbarn RBE, captures $out as a .nar, and optionally extracts declared output files for native Bazel rules.",
    attrs = {
        "expr": attr.label(mandatory = True, allow_single_file = [".nix"]),
        "store_path": attr.string(
            default = "",
            doc = "Optional explicit /nix/store/<hash>-<name>; auto-computed deterministically when omitted.",
        ),
        "store_name": attr.string(
            default = "",
            doc = "Store path name suffix used when computing store_path (defaults to target name).",
        ),
        "drvs": attr.label_keyed_string_dict(
            providers = [NixStoreInfo],
            default = {},
            doc = "Map of NixStoreInfo target label -> lambda parameter name in the .nix expression.",
        ),
        "string_args": attr.string_dict(default = {}),
        "outs": attr.string_list(
            default = [],
            doc = "Relative paths inside $out to extract into Bazel File artifacts under <name>_outs/.",
        ),
        "_nix_static": attr.label(
            default = Label("@nix_nixpkgs//:nix_static"),
            providers = [NixStoreInfo],
        ),
        "_runner": attr.label(
            default = Label("//cmd/nix_expr_runner"),
            executable = True,
            cfg = "exec",
        ),
        "_extractor": attr.label(
            default = Label("//cmd/nix_extractor"),
            executable = True,
            cfg = "exec",
        ),
    },
    provides = [NixStoreInfo],
)

def _nix_unresolved_symlink_impl(ctx):
    out_name = ctx.attr.out_name or ctx.label.name
    sym = ctx.actions.declare_symlink(out_name)
    ctx.actions.symlink(output = sym, target_path = ctx.attr.target_path)
    return [DefaultInfo(files = depset([sym]))]

nix_unresolved_symlink = rule(
    implementation = _nix_unresolved_symlink_impl,
    doc = "Declares a standalone unresolved symlink pointing to an immutable /nix/store/... path (REAPI SymlinkNode).",
    attrs = {
        "target_path": attr.string(mandatory = True),
        "out_name": attr.string(default = ""),
    },
)

def _nix_binary_impl(ctx):
    info = ctx.attr.drv[NixStoreInfo]
    wrapper = ctx.actions.declare_file(ctx.label.name)
    target_bin = "{}/{}".format(info.store_path, ctx.attr.bin_path.lstrip("/"))
    ctx.actions.write(
        output = wrapper,
        content = "#!/bin/sh\nexec '{}' \"$@\"\n".format(target_bin.replace("'", "'\"'\"'")),
        is_executable = True,
    )
    runfiles = ctx.runfiles(transitive_files = info.transitive_nars)
    return [
        DefaultInfo(
            executable = wrapper,
            files = depset([wrapper], transitive = [info.transitive_nars]),
            runfiles = runfiles,
        ),
        info,
    ]

nix_binary = rule(
    implementation = _nix_binary_impl,
    executable = True,
    doc = "Generic non-language-specific wrapper exposing any binary inside a Nix store path to Bazel genrules/tests/actions.",
    attrs = {
        "drv": attr.label(mandatory = True, providers = [NixStoreInfo]),
        "bin_path": attr.string(mandatory = True, doc = "Path relative to store root, e.g. bin/coreutils or bin/ls."),
    },
    provides = [NixStoreInfo],
)

def _nix_cc_library_impl(ctx):
    out_info = ctx.attr.drv[NixStoreInfo]
    dev_info = ctx.attr.dev_drv[NixStoreInfo] if ctx.attr.dev_drv else out_info

    cxx_runtime_nars = [f for f in ctx.files._cxx_runtime if f.path.endswith(".nar")]
    nar_depsets = [out_info.transitive_nars]
    if ctx.attr.dev_drv:
        nar_depsets.append(dev_info.transitive_nars)
    for d in ctx.attr.deps:
        if NixStoreInfo in d:
            nar_depsets.append(d[NixStoreInfo].transitive_nars)
    transitive_nars = depset(direct = cxx_runtime_nars, transitive = nar_depsets)

    # Pass the immutable /nix/store/<hash>-<name>/include path directly as an
    # absolute system_include (matches cxx_builtin_include_directories = ["/nix/store"]).
    # Transitive .nar files are carried in headers/additional_inputs/runfiles so
    # bb_runner hydrates /nix/store before compile, link, and test actions.
    compilation_context = cc_common.create_compilation_context(
        headers = transitive_nars,
        system_includes = depset(["{}/include".format(dev_info.store_path)]),
    )

    user_link_flags = [
        "-L{}/lib".format(out_info.store_path),
        "-Wl,-rpath,{}/lib".format(out_info.store_path),
    ]
    for lib in ctx.attr.link_libs:
        user_link_flags.append("-l{}".format(lib))

    linker_input = cc_common.create_linker_input(
        owner = ctx.label,
        user_link_flags = user_link_flags,
        additional_inputs = transitive_nars,
    )
    linking_context = cc_common.create_linking_context(
        linker_inputs = depset([linker_input]),
    )

    cc_info = cc_common.merge_cc_infos(
        direct_cc_infos = [
            CcInfo(
                compilation_context = compilation_context,
                linking_context = linking_context,
            ),
        ],
        cc_infos = [d[CcInfo] for d in ctx.attr.deps if CcInfo in d],
    )

    return [
        DefaultInfo(
            files = transitive_nars,
            runfiles = ctx.runfiles(transitive_files = transitive_nars),
        ),
        cc_info,
        out_info,
    ]

nix_cc_library = rule(
    implementation = _nix_cc_library_impl,
    doc = "Exposes a Nix C/C++ derivation (and optional split dev output) as a native rules_cc CcInfo provider.",
    attrs = {
        "drv": attr.label(mandatory = True, providers = [NixStoreInfo]),
        "dev_drv": attr.label(providers = [NixStoreInfo]),
        "link_libs": attr.string_list(default = []),
        "deps": attr.label_list(default = []),
        "_cxx_runtime": attr.label(
            default = Label("@nix_nixpkgs//:cxx_runtime"),
            allow_files = True,
        ),
    },
    provides = [CcInfo, NixStoreInfo],
)
