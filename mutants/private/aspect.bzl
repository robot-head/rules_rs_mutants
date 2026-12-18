"""Aspect recording everything needed to mutation-test a `rust_test` target.

Bazel cannot enumerate mutants during analysis (the count depends on file
contents), so this aspect records two things and leaves the N-mutant loop to
test time:

  1. `<name>.mutants.json` — `cargo-mutants --list --json` over a synthetic,
     dependency-free copy of the crate. Enumeration is all cargo-mutants is
     used for; Bazel keeps doing the building and testing.
  2. The exact `rustc --test` command line rules_rust itself would run, split
     into the same `Args` objects `rustc_compile` passes to `ctx.actions.run`.
     Replaying it verbatim is why the runner mirrors exec paths into runfiles.

The `cargo_mutants_report` output group runs that loop as a build action
instead of a test, writing `<name>.mutants.report.json`, and honours
`//mutants:changed_lines_spec`. It is for a tool that applies this aspect from
the command line and reads the reports back, with no BUILD edits:

    bazel build //pkg:pkg_test \
      --aspects=@rules_rs_mutants//mutants:cargo_mutants_test.bzl%cargo_mutants_aspect \
      --output_groups=+cargo_mutants_report \
      --@rules_rs_mutants//mutants:changed_lines_spec='{"files": {...}}'
"""

load("@bazel_skylib//lib:structs.bzl", "structs")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("@rules_rust//cargo:cargo_toolchain.bzl", "find_cargo")

# Reaching into rules_rust's internals is the whole point: the replayed command
# line has to be the one rules_rust would have run, not an approximation of it.
# buildifier: disable=bzl-visibility
load("@rules_rust//rust/private:providers.bzl", "CrateInfo", "LintsInfo")

# buildifier: disable=bzl-visibility
load("@rules_rust//rust/private:rust.bzl", "get_rust_test_flags")

# buildifier: disable=bzl-visibility
load(
    "@rules_rust//rust/private:rustc.bzl",
    "collect_deps",
    "collect_inputs",
    "construct_arguments",
    "get_cc_toolchain_runtime_libs",
    "resolve_cc_runtime_linkage",
)

# buildifier: disable=bzl-visibility
load("@rules_rust//rust/private:utils.bzl", "find_cc_toolchain")
load(":providers.bzl", "CargoMutantsInfo", "CargoMutantsReplayInfo")

RUST_TOOLCHAIN_TYPE = "@rules_rust//rust:toolchain_type"
CPP_TOOLCHAIN_TYPE = "@bazel_tools//tools/cpp:toolchain_type"
CARGO_TOOLCHAIN_TYPE = "@rules_rust//cargo:toolchain_type"

def _enumerate(ctx, crate, toolchain):
    """Emits the action producing `cargo-mutants --list --json` output."""
    cargo = find_cargo(ctx, toolchain)
    if not cargo.cargo:
        fail("cargo_mutants needs a cargo_toolchain or a Rust toolchain that provides cargo")

    output = ctx.actions.declare_file(ctx.label.name + ".mutants.json")
    args = ctx.actions.args()
    args.add("--cargo-mutants", ctx.executable._cargo_mutants)
    args.add("--cargo", cargo.cargo)
    args.add("--crate-name", crate.name)
    args.add("--edition", crate.edition)
    args.add("--crate-root", crate.root)
    args.add("--output", output)
    args.add_all(crate.srcs, before_each = "--src")
    args.add("--config", ctx.file._config)

    ctx.actions.run(
        executable = ctx.executable._lister,
        arguments = [args],
        inputs = depset([ctx.file._config], transitive = [cargo.files, crate.srcs]),
        tools = [ctx.executable._cargo_mutants],
        outputs = [output],
        mnemonic = "CargoMutantsList",
        progress_message = "Enumerating mutants for %{label}",
    )
    return output

def _replayable_crate_info(crate):
    """Drops the diagnostic side outputs; the replay must only write to scratch."""
    fields = structs.to_dict(crate)
    fields.update({
        "metadata": None,
        "metadata_supports_pipelining": False,
        "rustc_output": None,
        "rustc_rmeta_output": None,
    })
    return CrateInfo(**fields)

def _record_rustc(ctx, crate, toolchain):
    """Rebuilds the rustc invocation rules_rust uses for this test target."""
    attr = ctx.rule.attr
    dep_info, build_info, linkstamps = collect_deps(
        deps = crate.deps.to_list(),
        proc_macro_deps = crate.proc_macro_deps.to_list(),
        aliases = crate.aliases,
    )
    cc_toolchain, feature_configuration = find_cc_toolchain(ctx)
    runtime_libs = get_cc_toolchain_runtime_libs(
        cc_toolchain,
        feature_configuration,
        crate.type,
        resolve_cc_runtime_linkage(ctx),
    )

    # `--test` comes from here, not from crate.is_test -- but only for a test
    # target. Asking for it while recording a library would compile the rlib as
    # a test binary, which then fails to link for want of an unwinder.
    rust_flags = get_rust_test_flags(attr) if crate.is_test else []
    lint_files = []
    if getattr(attr, "lint_config", None):
        rust_flags = rust_flags + attr.lint_config[LintsInfo].rustc_lint_flags
        lint_files = attr.lint_config[LintsInfo].rustc_lint_files

    compile_inputs, out_dir, build_env_files, build_flags_files, linkstamp_outs, ambiguous_libs = collect_inputs(
        ctx = ctx,
        file = ctx.rule.file,
        files = ctx.rule.files,
        linkstamps = linkstamps,
        toolchain = toolchain,
        cc_toolchain = cc_toolchain,
        feature_configuration = feature_configuration,
        crate_info = crate,
        dep_info = dep_info,
        build_info = build_info,
        lint_files = lint_files,
        runtime_libs = runtime_libs,
    )

    args, env = construct_arguments(
        ctx = ctx,
        attr = attr,
        file = ctx.rule.file,
        toolchain = toolchain,
        tool_file = toolchain.rustc,
        cc_toolchain = cc_toolchain,
        feature_configuration = feature_configuration,
        crate_info = crate,
        dep_info = dep_info,
        linkstamp_outs = linkstamp_outs,
        ambiguous_libs = ambiguous_libs,
        output_hash = None,
        rust_flags = rust_flags,
        out_dir = out_dir,
        build_env_files = build_env_files,
        build_flags_files = build_flags_files,
        emit = ["link"],
        add_flags_for_binary = crate.is_test,
        runtime_libs = runtime_libs,
        # rustc_env is already expanded by the rule; re-expanding chokes on the
        # `${pwd}` placeholders process_wrapper resolves at execution time.
        skip_expanding_rustc_env = True,
    )
    return args, env, compile_inputs

def _write_args(ctx, index, arg, needs_format):
    out = ctx.actions.declare_file("{}.mutants.rustc{}.args".format(ctx.label.name, index))
    if needs_format:
        arg.set_param_file_format("multiline")
    ctx.actions.write(out, arg)
    return out

def _write_env(ctx, env):
    out = ctx.actions.declare_file(ctx.label.name + ".mutants.env")
    ctx.actions.write(out, "".join(["{}={}\n".format(key, env[key]) for key in sorted(env)]))
    return out

def _write_manifest(ctx, crate, toolchain, mutants_json, args_files, env_file):
    out = ctx.actions.declare_file(ctx.label.name + ".mutants.manifest")
    args = ctx.actions.args()
    args.set_param_file_format("multiline")
    args.add("--process-wrapper", toolchain.process_wrapper)
    args.add("--mutants", mutants_json)
    args.add_all(args_files, before_each = "--rustc-args")
    args.add("--env", env_file)
    args.add("--crate-root", crate.root)
    args.add("--output", crate.output)
    args.add_all(crate.srcs, before_each = "--src")
    args.add_all(crate.compile_data, before_each = "--compile-data")
    args.add_all(
        [ctx.expand_location(arg, targets = getattr(ctx.rule.attr, "data", [])) for arg in getattr(ctx.rule.attr, "args", [])],
        before_each = "--test-arg",
    )
    ctx.actions.write(out, args)
    return out

def _write_replay_manifest(ctx, crate, toolchain, args_files, env_file):
    out = ctx.actions.declare_file(ctx.label.name + ".mutants.replay")
    args = ctx.actions.args()
    args.set_param_file_format("multiline")
    args.add("--process-wrapper", toolchain.process_wrapper)
    args.add_all(args_files, before_each = "--rustc-args")
    args.add("--env", env_file)
    args.add("--crate-root", crate.root)
    args.add("--output", crate.output)
    args.add_all(crate.srcs, before_each = "--src")
    args.add_all(crate.compile_data, before_each = "--compile-data")
    args.add_all(
        [ctx.expand_location(arg, targets = getattr(ctx.rule.attr, "data", [])) for arg in getattr(ctx.rule.attr, "args", [])],
        before_each = "--test-arg",
    )

    # A suite's own `env`. The runner spawns it as a child of a process holding
    # the *primary* test's environment, so without this a suite that needs a
    # variable runs without it and fails against every mutant -- each of which
    # would then be recorded as caught.
    run_env = target_run_env(ctx)
    args.add_all(
        ["{}={}".format(key, run_env[key]) for key in sorted(run_env)],
        before_each = "--test-env",
    )
    ctx.actions.write(out, args)
    return out

def target_run_env(ctx):
    """The `env` a test rule declares, expanded the way the rule itself does."""
    data = getattr(ctx.rule.attr, "data", [])
    return {
        key: ctx.expand_location(value, targets = data)
        for key, value in getattr(ctx.rule.attr, "env", {}).items()
    }

def _record(ctx, crate, toolchain):
    """The rustc command line for `crate`, split into the files the replay reads."""
    args, env, compile_inputs = _record_rustc(ctx, _replayable_crate_info(crate), toolchain)

    # construct_arguments already formats rustc_flags; setting it twice fails.
    args_files = [
        _write_args(ctx, index, arg, arg != args.rustc_flags)
        for index, arg in enumerate(args.all)
    ]
    return args_files, _write_env(ctx, env), compile_inputs

def _cargo_mutants_aspect_impl(target, ctx):
    if CrateInfo not in target:
        return []
    crate = target[CrateInfo]
    toolchain = ctx.toolchains[RUST_TOOLCHAIN_TYPE]

    # A library reached through a test's `crate`/`deps` is not mutated for its
    # own sake; its build is recorded so an integration test can be relinked
    # against a mutated rlib. Enumerating mutants for it would be wasted work.
    if not crate.is_test:
        args_files, env_file, compile_inputs = _record(ctx, crate, toolchain)
        replay_manifest = _write_replay_manifest(ctx, crate, toolchain, args_files, env_file)
        return [CargoMutantsReplayInfo(
            manifest = replay_manifest,
            inputs = depset(
                [replay_manifest, env_file, toolchain.process_wrapper] + args_files,
                transitive = [compile_inputs, crate.srcs, crate.compile_data],
            ),
        )]

    mutants_json = _enumerate(ctx, crate, toolchain)
    args_files, env_file, compile_inputs = _record(ctx, crate, toolchain)
    manifest = _write_manifest(ctx, crate, toolchain, mutants_json, args_files, env_file)

    replay_manifest = _write_replay_manifest(ctx, crate, toolchain, args_files, env_file)
    inputs = depset(
        [mutants_json, manifest, replay_manifest, env_file, toolchain.process_wrapper] + args_files,
        transitive = [compile_inputs, crate.srcs, crate.compile_data],
    )

    report = _report(ctx, target, crate, manifest, inputs)

    # Both shapes: a test target can be the crate under mutation for one
    # `cargo_mutants_test` and an integration suite rebuilt for another.
    return [
        CargoMutantsInfo(
            mutants_json = mutants_json,
            manifest = manifest,
            inputs = inputs,
        ),
        CargoMutantsReplayInfo(
            manifest = replay_manifest,
            inputs = inputs,
        ),
        OutputGroupInfo(
            cargo_mutants = depset([mutants_json]),
            cargo_mutants_report = depset([report]),
        ),
    ]

def _changed_lines(ctx, crate):
    """The changed lines in this crate's sources, as the runner reads them.

    Narrowed to the crate so that a change elsewhere leaves the action's inputs,
    and so its cached report, alone.
    """
    spec = ctx.attr._changed_lines_spec[BuildSettingInfo].value
    if not spec:
        return ""
    files = json.decode(spec).get("files", {})
    ours = {src.path: files[src.path] for src in crate.srcs.to_list() if src.path in files}
    return json.encode({"files": ours})

def _runfiles_path(file, workspace_name):
    """Where `file` sits below a runfiles root."""
    if file.short_path.startswith("../"):
        return file.short_path[len("../"):]
    return workspace_name + "/" + file.short_path

def _runfiles_listing(ctx, default_info):
    """`<runfiles path> <exec path>` lines rebuilding a test's runfiles tree."""
    runfiles = default_info.default_runfiles
    entries = {_runfiles_path(f, ctx.workspace_name): f.path for f in runfiles.files.to_list()}
    for link in runfiles.symlinks.to_list():
        entries[ctx.workspace_name + "/" + link.path] = link.target_file.path
    for link in runfiles.root_symlinks.to_list():
        entries[link.path] = link.target_file.path
    inputs = [link.target_file for link in runfiles.symlinks.to_list() + runfiles.root_symlinks.to_list()]

    # The runfiles libraries resolve apparent repository names through it. It
    # hangs off the executable, not the runfiles object.
    files_to_run = getattr(default_info, "files_to_run", None)
    repo_mapping = getattr(files_to_run, "repo_mapping_manifest", None) if files_to_run else None
    if repo_mapping:
        entries["_repo_mapping"] = repo_mapping.path
        inputs.append(repo_mapping)
    out = ctx.actions.declare_file(ctx.label.name + ".mutants.runfiles")
    ctx.actions.write(out, "".join(["{} {}\n".format(key, entries[key]) for key in sorted(entries)]))
    return out, depset(inputs, transitive = [runfiles.files])

def _report(ctx, target, crate, manifest, inputs):
    """Runs the mutation loop as a build action and writes every outcome as JSON.

    The action passes whatever survives: Bazel discards a failed action's
    outputs, and the report is the point.
    """
    report = ctx.actions.declare_file(ctx.label.name + ".mutants.report.json")
    listing, runfiles = _runfiles_listing(ctx, target[DefaultInfo])
    changed_lines = ctx.actions.declare_file(ctx.label.name + ".mutants.changed_lines.json")
    ctx.actions.write(changed_lines, _changed_lines(ctx, crate))

    jobs = ctx.attr._jobs[BuildSettingInfo].value
    args = ctx.actions.args()
    args.add("@" + manifest.path)
    args.add("--report", report)
    args.add("--changed-lines", changed_lines)
    args.add("--fail-on-missed", "false")
    args.add("--runfiles", listing)
    args.add("--workspace", ctx.workspace_name)
    args.add("--jobs", str(jobs))
    args.add("--timeout-multiplier", str(ctx.attr._timeout_multiplier[BuildSettingInfo].value))
    args.add("--test-memory-limit-mb", str(ctx.attr._test_memory_limit_mb[BuildSettingInfo].value))
    run_env = target_run_env(ctx)
    args.add_all(
        ["{}={}".format(key, run_env[key]) for key in sorted(run_env)],
        before_each = "--test-env",
    )

    ctx.actions.run(
        executable = ctx.executable._runner,
        arguments = [args],
        inputs = depset([listing, changed_lines], transitive = [inputs, runfiles]),
        outputs = [report],
        mnemonic = "CargoMutants",
        progress_message = "Mutation testing %{label}",
        # Each job is a rustc plus a test binary at a time.
        execution_requirements = {"cpu:" + str(jobs): ""} if jobs > 1 else {},
        # PATH and HOME, which the replayed rustc and the tests are handed on.
        use_default_shell_env = True,
    )
    return report

cargo_mutants_aspect = aspect(
    implementation = _cargo_mutants_aspect_impl,
    doc = "Records mutation-testing inputs for every `rust_test` target it visits.",
    attr_aspects = ["crate", "deps"],
    fragments = ["cpp"],
    attrs = {
        "_cargo_mutants": attr.label(
            default = Label("//mutants:cargo_mutants_binary"),
            executable = True,
            cfg = "exec",
        ),
        "_config": attr.label(
            default = Label("//mutants:config"),
            allow_single_file = True,
        ),
        "_lister": attr.label(
            default = Label("//mutants/private:mutants_list"),
            executable = True,
            cfg = "exec",
        ),
        "_changed_lines_spec": attr.label(default = Label("//mutants:changed_lines_spec")),
        "_jobs": attr.label(default = Label("//mutants:jobs")),
        "_timeout_multiplier": attr.label(default = Label("//mutants:timeout_multiplier")),
        "_test_memory_limit_mb": attr.label(default = Label("//mutants:test_memory_limit_mb")),
        "_runner": attr.label(
            default = Label("//mutants/private:cargo_mutants_runner"),
            executable = True,
            cfg = "exec",
        ),
    },
    toolchains = [
        RUST_TOOLCHAIN_TYPE,
        CPP_TOOLCHAIN_TYPE,
        config_common.toolchain_type(CARGO_TOOLCHAIN_TYPE, mandatory = False),
    ],
)
