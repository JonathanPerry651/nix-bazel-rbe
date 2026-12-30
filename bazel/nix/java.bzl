"""Java <-> Nix rules and toolchain helpers backed by Nixpkgs OpenJDK on Buildbarn RBE."""

load("@rules_java//java/common:java_common.bzl", "java_common")
load(":hash.bzl", "compute_nix_store_path", "make_var_name")
load(":providers.bzl", "NixStoreInfo")

def _store_name(store_path):
    return store_path.rsplit("/", 1)[-1]

def _nix_bootclasspath_impl(ctx):
    jdk_info = ctx.attr.jdk_drv[NixStoreInfo]
    out_jar = ctx.actions.declare_file("{}.jar".format(ctx.label.name))
    java_home = "{}/{}".format(jdk_info.store_path.rstrip("/"), ctx.attr.java_home_subpath.strip("/"))

    script = ctx.actions.declare_file("{}_dump_bcp.sh".format(ctx.label.name))
    ctx.actions.write(
        output = script,
        content = (
            "#!/bin/sh\n" +
            "set -eu\n" +
            "JAVA_HOME='{}'\n".format(java_home) +
            "CLS_DIR=\"$PWD/.bcp_classes_{}\"\n".format(ctx.label.name) +
            "rm -rf \"$CLS_DIR\" && mkdir -p \"$CLS_DIR\"\n" +
            "\"$JAVA_HOME/bin/javac\" -J-XX:-UsePerfData -d \"$CLS_DIR\" \"$1\"\n" +
            "\"$JAVA_HOME/bin/java\" -XX:-UsePerfData -cp \"$CLS_DIR\" DumpPlatformClassPath \"$2\" \"$JAVA_HOME\"\n" +
            "rm -rf \"$CLS_DIR\"\n"
        ),
        is_executable = True,
    )

    ctx.actions.run(
        inputs = depset([ctx.file.dump_src], transitive = [jdk_info.transitive_nars]),
        outputs = [out_jar],
        executable = script,
        arguments = [ctx.file.dump_src.path, out_jar.path],
        mnemonic = "NixJavaBootClassPath",
        progress_message = "Extracting Java platform bootclasspath from {}".format(jdk_info.store_name),
    )

    return [
        DefaultInfo(files = depset([out_jar])),
        java_common.BootClassPathInfo(bootclasspath = [out_jar]),
    ]

nix_bootclasspath = rule(
    implementation = _nix_bootclasspath_impl,
    doc = "Generates a Bazel BootClassPathInfo jar from a Nixpkgs OpenJDK store path on Buildbarn RBE.",
    attrs = {
        "jdk_drv": attr.label(mandatory = True, providers = [NixStoreInfo]),
        "java_home_subpath": attr.string(default = "lib/openjdk"),
        "dump_src": attr.label(
            default = Label("@rules_java//toolchains:DumpPlatformClassPath.java"),
            allow_single_file = True,
        ),
    },
    provides = [java_common.BootClassPathInfo],
)

def _bazel_java_binary_to_nix_impl(ctx):
    jdk_info = ctx.attr.jdk[NixStoreInfo]
    bash_info = ctx.attr.bash[NixStoreInfo]
    bin_name = ctx.attr.bin_name or ctx.label.name

    store_path = ctx.attr.store_path
    if not store_path:
        store_path = compute_nix_store_path(
            "bazel_java_binary_to_nix",
            ctx.label,
            ctx.attr.store_name or ctx.label.name,
            [
                ctx.file.deploy_jar.path,
                bin_name,
                jdk_info.store_path,
                bash_info.store_path,
                ctx.attr.java_home_subpath,
            ],
        )

    sname = _store_name(store_path)
    out_nar = ctx.actions.declare_file("__nix_store__/{}.nar".format(sname))
    out_refs = ctx.actions.declare_file("__nix_store__/{}.refs.json".format(sname))

    launcher = ctx.actions.declare_file("{}_launcher".format(ctx.label.name))
    java_bin = "{}/{}/bin/java".format(jdk_info.store_path.rstrip("/"), ctx.attr.java_home_subpath.strip("/"))
    jar_path = "{}/share/java/app_deploy.jar".format(store_path.rstrip("/"))
    ctx.actions.write(
        output = launcher,
        content = (
            "#!{}/bin/bash\n".format(bash_info.store_path.rstrip("/")) +
            "exec '{}' -XX:-UsePerfData -jar '{}' \"$@\"\n".format(java_bin, jar_path)
        ),
        is_executable = True,
    )

    args = ctx.actions.args()
    args.add("--store-path", store_path)
    args.add("--out-nar", out_nar.path)
    args.add("--out-refs", out_refs.path)
    args.add("--file", "{}:share/java/app_deploy.jar".format(ctx.file.deploy_jar.path))
    args.add("--file", "{}:bin/{}:exec".format(launcher.path, bin_name))

    ctx.actions.run(
        inputs = [ctx.file.deploy_jar, launcher],
        outputs = [out_nar, out_refs],
        executable = ctx.executable._packer,
        arguments = [args],
        mnemonic = "BazelJavaToNix",
        progress_message = "Packing Java binary {} into Nix store path {}".format(bin_name, sname),
    )

    transitive_nars = depset(
        [out_nar],
        transitive = [jdk_info.transitive_nars, bash_info.transitive_nars],
    )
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

bazel_java_binary_to_nix = rule(
    implementation = _bazel_java_binary_to_nix_impl,
    doc = "Packages a Bazel java_binary deploy jar into a self-contained Nix store path executable.",
    attrs = {
        "deploy_jar": attr.label(mandatory = True, allow_single_file = True),
        "store_path": attr.string(
            default = "",
            doc = "Optional explicit /nix/store/<hash>-<name>; auto-computed deterministically when omitted.",
        ),
        "store_name": attr.string(
            default = "",
            doc = "Store path name suffix used when computing store_path (defaults to target name).",
        ),
        "bin_name": attr.string(default = ""),
        "jdk": attr.label(
            default = Label("@nix_nixpkgs//:jdk27"),
            providers = [NixStoreInfo],
        ),
        "bash": attr.label(
            default = Label("@nix_nixpkgs//:bash"),
            providers = [NixStoreInfo],
        ),
        "java_home_subpath": attr.string(default = "lib/openjdk"),
        "_packer": attr.label(
            default = Label("//cmd/nix_packer"),
            executable = True,
            cfg = "exec",
        ),
    },
    provides = [NixStoreInfo],
)
