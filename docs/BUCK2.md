# Buck2 against NativeLink

This is the client half of the deployment. Terraform captures everything on the
server side; what follows is what has to be true on a developer machine or CI
runner, and which of the problems commonly reported for Buck2 against older
NativeLink releases still apply to chart 1.2.1 / NativeLink v1.6.7.

The working client lives in [`buck2-test/`](../buck2-test). It is deliberately
prelude-free and self-contained: the point is to prove the NativeLink path
works, and vendoring the upstream prelude would add a large surface of toolchain
detection that can fail for reasons that have nothing to do with the cache.

## Verified against v1.6.7

The findings below come from a host-based NativeLink deployment of the v1.0.0
lineage (a worker whose entrypoint spawned rootless Podman). Each was re-checked
against chart 1.2.1 / NativeLink v1.6.7 rather than carried forward. The module
now deploys chart 1.10.2 / NativeLink v1.10.2, and they have not been re-checked
against it.

| #   | Finding                                         | Status on v1.6.7                                                                                                                                                                                                       |
| --- | ----------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | SELinux `:Z` races hardlink-staged inputs       | **Not applicable.** Specific to a host worker whose `entrypoint` spawns rootless Podman. Chart workers run the action in the pod itself; there is no second container runtime relabelling a shared inode.              |
| 2   | `timeout_handled_externally: true` is mandatory | **Does not reproduce in the code.** See below.                                                                                                                                                                         |
| 3   | AC entries referencing evicted CAS blobs        | **Already fixed by the chart.** It wraps the AC in a `completeness_checking` store whose `cas_store` is the live CAS, which is exactly the workaround that deployment arrived at. Verified in the rendered `cas.json`. |
| 4   | Patched Buck2 needed for CAS TTL                | **Still open upstream.** See below.                                                                                                                                                                                    |
| 5   | No weighted remote scheduling                   | **Still open,** and the chart makes it worse. See below.                                                                                                                                                               |
| 6   | No cancellation on client disconnect            | **Still open.** No mitigation available from configuration.                                                                                                                                                            |

### Finding 2 — the stated root cause does not hold

That deployment reported that every action fails with _"timed out after 0 seconds"_
unless `timeout_handled_externally: true` is set, and attributes it to
NativeLink computing `min(client_timeout, max_action_timeout)` = `min(0, N)`.

The worker does not do that. `nativelink-worker/src/running_actions_manager.rs`:

```rust
let timeout = if action_info.timeout.is_zero() || self.timeout_handled_externally {
    self.max_action_timeout
} else {
    action_info.timeout
};
```

An unset or zero client timeout already falls back to `max_action_timeout` —
which is precisely the change that write-up asks for. That guard landed
in **April 2024 (v0.3.0)**, well before the version they were running, so it
cannot be the mechanism behind what they saw.

This matters practically because **the chart exposes no
`timeout_handled_externally` knob at all**, so if the failure did reproduce we
would have no values-level fix. Treat it as an open question to settle by
observation on the first real build, not as a configured workaround.

What is true regardless: Buck2 OSS has no per-action timeout. `ctx.actions.run`
takes no `timeout` argument and `CommandExecutorConfig` has no timeout field, so
REAPI's optional `Action.timeout` goes on the wire unset. **`workers.maxActionTimeout`
is therefore the only cap that governs anything**, and it must be set
deliberately rather than left at a default.

### Finding 4 — still open, and the PR was never merged

Stock buck2's OSS RE client hardcodes `ttl: 0` and `ttl_seconds: 0` and never
reads the configured `cas_ttl_secs`. The fix that deployment runs is
[facebook/buck2#1273](https://github.com/facebook/buck2/pull/1273), commit
`786b939`.

That PR is **closed without being merged**, and the commit is not an ancestor of
`main` — comparing it against `main` reports `diverged, ahead_by: 1`, i.e. it
exists only as an unmerged branch head. Confirmed against a buck2 built
2026-09-08.

So the constraint stands: `cas_ttl_secs` in `.buckconfig` is read and
discarded by any official buck2 release. Whether that actually breaks builds
against v1.6.7 is a separate question and is what the first test run is for —
the symptom is intermittent `remote_upload_error ... with ttl = 0 seconds`, not
a clean failure at startup.

`buck2-test/.buckconfig` sets `cas_ttl_secs = 604800` anyway, so that a patched
binary agrees with the server's retention and so the intent is recorded.

### Finding 5 — the chart narrows the workaround

That deployment works around unweighted scheduling by partitioning into an
`interactive` pool (16 slots, 2 h cap) and a `long` pool (2 slots, 5 d cap).

**The chart cannot express that.** It renders exactly one worker ConfigMap and
reads `.Values.workers.maxActionTimeout` for every worker it creates, so the
per-pool timeout half of their partitioning has no values-level equivalent. Pools
can still differ in `maxInflightTasks` and in resources; they cannot differ in
their action timeout.

Two pools with genuinely different timeout caps need either a chart change or a
second release in its own namespace.

## Client configuration

### Remote-only, and provably so

`local_enabled = False` on the execution platform. This is a policy choice worth
being deliberate about: with a toolchain that exists only on the workers, a
local fallback turns "the tool never ran" into a green build. The scaffold has
been checked to fail rather than fall back — a build against an unreachable
endpoint reports `local: 0` and fails, instead of quietly succeeding.

### `container-image` must match exactly

NativeLink matches the action's `container-image` platform property against the
worker's advertised value **byte for byte**. A mismatch does not error: the
action queues forever and no worker is ever selected, with nothing logged on
either side to say why.

The worker advertises the chart's `workers.specs[*].platformProperties.containerImage`
(or, under the provisioner, the pool's `container-image` from `provides`, which
with `imageFromDemand` is whatever each action named) **unchanged**. The
property name is `container-image`, from `workers.workerProvisioner.propertyNames`.

So the value is the image reference on its own — **no `docker://` scheme**.
NativeLink does not parse or normalise this string, so a Bazel-style
`docker://` prefix is simply a different string and matches nothing. Terraform
prints the correct value as the `buck2_container_image` output.

On a cri-o platform it must also be registry-qualified (`docker.io/...`),
because the provisioner creates the worker pod with this exact string and cri-o
refuses short names.

### Instance name

The chart registers every CAS service twice, once under `instance_name: "main"`
and once under `""`. Leaving `instance_name` empty — what Buck2 sends by default
— is therefore correct, and so is setting it to `main`.

## Running the tests

```sh
cd buck2-test
# Set the CAS address from Terraform's cas_endpoint_command output.
sed -i '' "s/CAS_HOST/$CAS_IP/g" .buckconfig

buck2 build //src:hello          # anything executes remotely at all
buck2 build //src:small_blob     # sub-4M blob -> Redis
buck2 build //src:large_blob     # 32M blob -> OCI Object Storage
buck2 build //src:chained        # outputs fetched back as inputs
buck2 build //src:fanin          # 16 actions in flight at once
buck2 build //src:all            # everything
```

Each target isolates one thing that can fail on its own:

- **`large_blob`** is the one that proves the bucket credentials, the DigiCert
  CA bundle and the chart's native `oci` provider all work. It is also the first
  to fail if the CA bundle is wrong, because that surfaces on a multipart upload
  rather than at startup — a cache with a bad bundle looks healthy until it is
  actually used.
- **`small_blob`** crosses `cas.lowerStoreSizeThresholdBytes` in the other
  direction. `size_partitioning` **routes**, it does not tier: a blob below the
  threshold lives only in Redis, so Redis eviction loses it permanently rather
  than falling through to the bucket.
- **`fanin`** puts sixteen actions in flight simultaneously. Concurrency is
  where the interesting failures live — Finding 1 did not reproduce
  at `max_inflight_tasks: 1` at all.

To confirm a second build is served from cache rather than re-executed, compare
the `Commands:` line: `cached: N, remote: 0` is a cache hit; `remote: N` means it
re-executed and the AC is not doing its job.
