"""Execution platform wiring for a NativeLink remote-execution backend."""

def _execution_platform_impl(ctx: AnalysisContext) -> list[Provider]:
    constraints = {}
    configuration = ConfigurationInfo(
        constraints = constraints,
        values = {},
    )

    platform = ExecutionPlatformInfo(
        label = ctx.label.raw_target(),
        configuration = configuration,
        executor_config = CommandExecutorConfig(
            local_enabled = ctx.attrs.local_enabled,
            remote_enabled = ctx.attrs.remote_enabled,
            # NativeLink matches these against each worker's advertised
            # platform properties. `container-image` must be byte-identical to
            # the worker's advertised value, which is the chart's
            # workers.specs[*].platformProperties.containerImage (or the
            # provisioner pool's docker_image) UNCHANGED. No "docker://" scheme:
            # the scheduler does not parse or normalise this string, it compares
            # it. Terraform prints the correct value as buck2_container_image.
            remote_execution_properties = {
                "OSFamily": "Linux",
                "ISA": "x86-64",
                "container-image": ctx.attrs.container_image,
            },
            remote_execution_use_case = "buck2-default",
            # Outputs stay on the server until something needs them locally.
            # Pulling every intermediate artifact back to the client is usually
            # the single largest source of "remote execution made it slower".
            remote_output_paths = "output_paths",
            use_limited_hybrid = False,
        ),
    )

    return [
        DefaultInfo(),
        ExecutionPlatformRegistrationInfo(platforms = [platform]),
    ]

nativelink_platforms = rule(
    impl = _execution_platform_impl,
    attrs = {
        "container_image": attrs.string(default = "docker.io/buildpack-deps:bookworm"),
        "local_enabled": attrs.bool(default = False),
        "remote_enabled": attrs.bool(default = True),
    },
)

def _target_platform_impl(ctx: AnalysisContext) -> list[Provider]:
    """A target platform with no constraints.

    Every action in this repo runs in the same Linux container, so there is
    nothing to select on. The platform exists because Buck2 requires targets to
    be configured against one, not because this repo has more than one.
    """
    return [
        DefaultInfo(),
        PlatformInfo(
            label = str(ctx.label.raw_target()),
            configuration = ConfigurationInfo(constraints = {}, values = {}),
        ),
    ]

target_platform = rule(
    impl = _target_platform_impl,
    attrs = {},
)
