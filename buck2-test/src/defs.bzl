"""Synthetic build actions that exercise the remote-execution data path."""

def _remote_gen_impl(ctx: AnalysisContext) -> list[Provider]:
    out = ctx.actions.declare_output(ctx.attrs.out)

    ctx.actions.run(
        cmd_args(["/bin/sh", "-c", ctx.attrs.script, "--", out.as_output()]),
        category = ctx.attrs.category,
        identifier = ctx.label.name,
        # Buck2 OSS exposes no per-action timeout: ctx.actions.run has no
        # `timeout` argument and CommandExecutorConfig has no timeout field, so
        # REAPI's optional Action.timeout goes on the wire unset. NativeLink
        # reads an unset/zero timeout as "use the server default" and applies
        # workers.maxActionTimeout, which is therefore the only cap that
        # actually governs anything here.
        local_only = False,
        prefer_local = False,
    )

    return [DefaultInfo(default_output = out)]

remote_gen = rule(
    impl = _remote_gen_impl,
    attrs = {
        "category": attrs.string(default = "remote_gen"),
        "deps": attrs.list(attrs.dep(), default = []),
        "out": attrs.string(),
        "script": attrs.string(),
    },
)

def _remote_chain_impl(ctx: AnalysisContext) -> list[Provider]:
    out = ctx.actions.declare_output(ctx.attrs.out)
    inputs = cmd_args([d[DefaultInfo].default_outputs[0] for d in ctx.attrs.deps])

    ctx.actions.run(
        cmd_args(["/bin/sh", "-c", ctx.attrs.script, "--", out.as_output(), inputs]),
        category = ctx.attrs.category,
        identifier = ctx.label.name,
        local_only = False,
        prefer_local = False,
    )

    return [DefaultInfo(default_output = out)]

remote_chain = rule(
    impl = _remote_chain_impl,
    attrs = {
        "category": attrs.string(default = "remote_chain"),
        "deps": attrs.list(attrs.dep()),
        "out": attrs.string(),
        "script": attrs.string(),
    },
)
