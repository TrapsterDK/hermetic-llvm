load("@bazel_skylib//lib:shell.bzl", "shell")

# How many actions build the import libraries of one directory. Each library
# takes only milliseconds, so an action per library costs more to schedule and
# to look up in a cache than to run. This keeps a small machine's cores busy.
_BATCHES = 4

# Other targets add objects to these libraries in their own configuration. Each
# has an action of its own, so that they don't build a whole batch again there.
_MERGED_LIBRARIES = [
    "api-ms-win-core-synch-l1-2-0",
    "kernel32",
    "ucrtbase",
    "ucrtbased",
    "ws2_32",
]

# All of these go into libucrt.a, so they share an action.
_UCRT_API_SET_PREFIX = "api-ms-win-crt-"

def _generate_def_impl(ctx):
    # The templates have `@N` decorations which are only relevant to i386
    # and cause "symbol not found" on 64-bit, so we convert them to comments.
    # Ideally `llvm-dlltool --kill-at` would work, but it is ignored on non-i386.
    # TODO(zbarsky): Fix llvm-dlltool upstream.
    undecorated = ctx.actions.declare_file(ctx.file.src.path + "_undecorated")
    ctx.actions.expand_template(
        template = ctx.file.src,
        output = undecorated,
        substitutions = {
            "@": ";",
        },
    )

    args = ctx.actions.args()
    args.add_all(["-E", "-P", "-xc"])
    if ctx.attr.target_triple:
        args.add("-target", ctx.attr.target_triple)
    args.add("-D{}=1".format(ctx.attr.arch_macro))

    include_dirs = [
        # TODO(zbarsky): See if we can remove include_anchor...
        ctx.file.include_anchor.dirname,
        ctx.file.src.dirname,
    ]
    args.add_all(include_dirs, before_each = "-I")

    # ucrtbase-common.def.in:1800:28: warning: missing terminating ' character [-Winvalid-pp-token]
    # 1800 | F_LD64(_o_remainderl) ; Can't use long double functions from the CRT on x86
    args.add("-Wno-invalid-pp-token")

    args.add("-o", ctx.outputs.out)
    args.add(undecorated)

    inputs = [undecorated, ctx.file.include_anchor] + ctx.files.additional_includes

    ctx.actions.run(
        outputs = [ctx.outputs.out],
        inputs = inputs,
        executable = ctx.executable.tool,
        arguments = [args],
        mnemonic = "MingwGenerateDef",
        execution_requirements = {"supports-path-mapping": "1"},
    )

_generate_def = rule(
    implementation = _generate_def_impl,
    attrs = {
        "src": attr.label(
            allow_single_file = True,
            mandatory = True,
        ),
        "include_anchor": attr.label(
            allow_single_file = True,
            mandatory = True,
        ),
        "additional_includes": attr.label_list(
            allow_files = True,
        ),
        "arch_macro": attr.string(mandatory = True),
        "target_triple": attr.string(),
        "tool": attr.label(
            executable = True,
            allow_files = True,
            cfg = "exec",
            mandatory = True,
        ),
        "out": attr.output(mandatory = True),
    },
)

def _collect_definitions(directory):
    mappings = {}

    for path in sorted(native.glob([directory + "/*.def"])):
        name = path[path.rfind("/") + 1:-len(".def")]
        mappings[name] = path

    def_ins = native.glob([directory + "/*.def.in"], allow_empty = True)
    additional_includes = ["mingw-w64-crt/def-include/crt-aliases.def.in"] + def_ins

    for path in def_ins:
        base = path[path.rfind("/") + 1:-len(".def.in")]

        if "-common" in base:
            continue

        out = base + ".def"

        _generate_def(
            name = "generate_def_{}".format(base),
            src = path,
            include_anchor = "mingw-w64-crt/def-include/func.def.in",
            additional_includes = additional_includes,
            tool = "@llvm//tools:clang",
            arch_macro = select({
                "@platforms//cpu:x86_64": "__x86_64__",
                "@platforms//cpu:aarch64": "__aarch64__",
            }),
            target_triple = select({
                "@platforms//cpu:x86_64": "x86_64-w64-windows-gnu",
                "@platforms//cpu:aarch64": "aarch64-w64-windows-gnu",
            }),
            out = out,
        )

        mappings[base] = out

    return mappings

def _import_libraries_impl(ctx):
    tool = ctx.executable._tool
    windows = tool.extension == "exe"

    # llvm-dlltool makes one library per call, so a script calls it for each.
    commands = []
    for src, out in zip(ctx.files.srcs, ctx.outputs.outs):
        # The def.in files are still decorated with stdcall @N suffixes. `--kill-at`
        # should strip them, but it doesn't work for 64-bit libraries.
        # TODO(zbarsky): Fix llvm-dlltool upstream.
        args = ["-m", ctx.attr.machine, "-d", src.path, "-l", out.path]
        if windows:
            words = [tool.path.replace("/", "\\")] + args
            commands.append(" ".join(["\"{}\"".format(word) for word in words]) + " || exit /b 1")
        else:
            commands.append(" ".join([shell.quote(word) for word in [tool.path] + args]))

    if windows:
        script = ctx.actions.declare_file(ctx.label.name + ".bat")
        content = "\r\n".join(["@echo off"] + commands + [""])
    else:
        script = ctx.actions.declare_file(ctx.label.name + ".sh")
        content = "\n".join(["#!/bin/sh", "set -e"] + commands + [""])
    ctx.actions.write(script, content, is_executable = True)

    ctx.actions.run(
        outputs = ctx.outputs.outs,
        inputs = ctx.files.srcs,
        executable = script,
        tools = [ctx.attr._tool[DefaultInfo].files_to_run],
        mnemonic = "MingwImportLibraries",
        use_default_shell_env = True,
        progress_message = "Generating {} MinGW import libraries %{{label}}".format(len(ctx.outputs.outs)),
    )

_import_libraries = rule(
    doc = "Builds one import library for each module definition file, all in one action.",
    implementation = _import_libraries_impl,
    attrs = {
        "machine": attr.string(mandatory = True),
        "outs": attr.output_list(mandatory = True),
        "srcs": attr.label_list(
            allow_files = [".def"],
            mandatory = True,
        ),
        "_tool": attr.label(
            allow_files = True,
            cfg = "exec",
            default = "@llvm//tools:llvm-dlltool",
            executable = True,
        ),
    },
)

def mingw_import_libraries(name, directory):
    """Declares `import_lib_<name>` for each module definition in a directory.

    Args:
      name: the name of a filegroup with all import libraries that no other
        target adds objects to.
      directory: the directory with the `.def` and `.def.in` files.
    """
    defs = _collect_definitions(directory)

    # From the name of the target to the names of its libraries.
    groups = {}
    batched = 0
    for lib_name in defs:
        if lib_name in _MERGED_LIBRARIES:
            group = lib_name
        elif lib_name.startswith(_UCRT_API_SET_PREFIX):
            group = "ucrt"
        else:
            group = str(batched % _BATCHES)
            batched += 1
        groups.setdefault(group, []).append(lib_name)

    for group, lib_names in groups.items():
        _import_libraries(
            name = "{}_{}".format(name, group),
            srcs = [defs[lib_name] for lib_name in lib_names],
            outs = ["lib{}.a".format(lib_name) for lib_name in lib_names],
            machine = select({
                "@platforms//cpu:x86_64": "i386:x86-64",
                "@platforms//cpu:aarch64": "arm64",
            }),
        )

    for lib_name in defs:
        native.filegroup(
            name = "import_lib_" + lib_name,
            srcs = ["lib{}.a".format(lib_name)],
        )

    native.filegroup(
        name = name,
        # ucrtbase / ucrtbased are merged with extra objects elsewhere; keep
        # the generated targets available for direct deps, but do not expose
        # them via the directory filegroup to avoid shadowing the merged libs.
        # libws2_32 is merged with additional objects similarly.
        srcs = [
            "lib{}.a".format(lib_name)
            for lib_name in defs
            if lib_name not in ["ucrtbase", "ucrtbased", "ws2_32", "kernel32"]
        ],
    )
