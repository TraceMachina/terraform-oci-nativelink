# Buck2 client setup for NativeLink

What an engineer needs to point Buck2 at the NativeLink cluster. Four things:
the binary, `.buckconfig`, an execution platform, and matching worker
properties.

Verified 2026-09-21 against NativeLink v1.7.1 on OKE: 22 actions remote, 0
cache hits, plus a 180s action with no stream interruption.

---

## 1. The binary

Use the patched build from https://github.com/TraceMachina/buck2 (branch
`nativelink`). A stock buck2 will connect and build, but three things break:

- Long actions die if anything in front of the CAS cuts idle streams. Stock
  buck2 has no `WaitExecution`, so it cannot reattach.
- `CasArtifactNotFound` under concurrency when actions share input digests.
- Target and rule attribution never reaches the dashboard: stock buck2 sends
  `target_id`, `action_mnemonic` and `configuration_id` as empty strings.

Check what you are running:

```
buck2 --version
```

A patched binary appends `(nativelink: 1273+clamp,sink,reapi-meta,user,waitexec)`.
No suffix means stock, whatever the tag says.

---

## 2. `.buckconfig`

```ini
[cells]
root = .
prelude = prelude
toolchains = toolchains
platforms = platforms

[cell_aliases]
config = prelude
fbcode = prelude
fbsource = prelude
buck = prelude

[parser]
target_platform_detector_spec = target:root//...->platforms//:linux_x86_64

[build]
execution_platforms = platforms//:all

[buck2]
# Remote-only. A local fallback lets an action "succeed" without ever reaching
# a worker, which for a toolchain that only exists on the workers means a green
# build that proved nothing.
materializations = deferred
# Local results are uploaded only when this is set. It defaults off.
default_allow_cache_upload = true

[action_cache]
default_allow_upload = true

[buck2_re_client]
engine_address           = grpc://<CAS_HOST>:50051
action_cache_address     = grpc://<CAS_HOST>:50051
cas_address              = grpc://<CAS_HOST>:50051
instance_name            =
tls                      = false

# Only honoured by the patched binary. Stock buck2 hardcodes ttl: 0 and
# discards this. Set it to match the server's AC retention.
cas_ttl_secs = 604800
```

All three addresses are the same NativeLink endpoint on **50051**, which serves
CAS, ActionCache and Execution together. `instance_name` is empty.

`tls = false` matches a plaintext gRPC endpoint. When the deployment
terminates TLS, write the address as `host:port` (or `grpc://host:port`) and
set `tls = true`. Buck2 rejects a `grpcs://` or `https://` scheme in these
three addresses and fails before any RPC with `Invalid URI scheme: grpcs`.
It applies TLS from the flag and rewrites the scheme itself. `buck2-report`'s
`NL_BES_BACKEND` is a different client and still takes `grpcs://`.

### The trap that costs an afternoon

**`[buck2_re_client]` ignores `--config` and `--config-file`.** Silently. And
`buck2 audit config` will happily report the override as applied, so the usual
way of checking tells you the opposite of the truth. Anything in this section
has to be edited in `.buckconfig` itself.

Symptom when you get this wrong: the build connects to whatever endpoint the
file names, not the one you passed, and if the platform properties happen not
to match any worker the action queues forever with no error at all.

---

## 3. Execution platform

`platforms/BUCK`:

```python
load(":defs.bzl", "nativelink_platforms", "target_platform")

nativelink_platforms(name = "all", visibility = ["PUBLIC"])
target_platform(name = "linux_x86_64", visibility = ["PUBLIC"])
```

The part that matters is in `platforms/defs.bzl`:

```python
remote_execution_properties = {
    "OSFamily": "Linux",
    "ISA": "x86-64",
    "container-image": ctx.attrs.container_image,
},
remote_execution_use_case = "buck2-default",
remote_output_paths = "output_paths",
use_limited_hybrid = False,
```

`remote_output_paths = "output_paths"` keeps intermediate artifacts on the
server. Pulling every one back to the client is the most common reason remote
execution ends up slower than building locally.

---

## 4. Properties must match the workers exactly

This is the single biggest source of "the build hangs and says nothing".

NativeLink's scheduler **string-compares** these against what each worker
advertises. It does not parse, normalise or canonicalise them.

| Property          | Must equal                                |
| ----------------- | ----------------------------------------- |
| `OSFamily`        | worker's advertised `OSFamily`            |
| `ISA`             | worker's advertised `ISA`                 |
| `container-image` | the worker pool's image string, unchanged |

For `container-image` specifically:

- No `docker://` prefix. The string is compared, not parsed.
- A different tag is a different string, so `:bookworm` and
  `:bookworm-20260901` never match each other.
- It must equal the chart's `workers.specs[*].platformProperties.containerImage`
  byte for byte. Under the provisioner, the pool takes the image each action
  names (`imageFromDemand`).

When it does not match, no worker is ever selected and the action sits in the
queue. There is no error, no timeout on the client, and nothing in the build
output. Check the scheduler's queued count if a build appears to hang at the
first action.

---

## 5. Optional: build telemetry

Two separate mechanisms, often confused.

**Action-level data works with no extra setup.** Once the patched binary is in
use, REAPI request metadata flows and the dashboard shows each action with
timing, placement and peak memory, reachable from the build's page.

**Build-level results need a wrapper.** Exit code, pass/fail, live logs and
artifact downloads come from BEP, which Buck2 does not speak. That needs
`buck2-report`:

```
buck2-report --bes-backend grpcs://<BES_HOST>:<port> -- build //...
```

with `NL_API_KEY` set. Against a plaintext BEP endpoint, which is what the
chart serves by default, use `grpc://<BES_HOST>:50081` instead and the key
becomes optional.

`grpcs://` verifies the chain against the machine's own trust store. A
deployment using `ingress_acme_email` gets a Let's Encrypt certificate, which
every machine already trusts, and this just works. A self-signed or internal-CA
certificate needs that CA installed on each build machine, or
`SSL_CERT_FILE=/path/to/ca.crt` in the environment.

Until the reporter is in use a Buck2 build is reachable in the UI only by
direct link, not in the build list.

Note that the fork's `[buck2] event_sink_command` is a _different_ mechanism
and is not how you wire this up.

---

## 6. For anyone consuming the metadata

`configuration_id` is **not hex**. Buck2 sends values like:

```
platforms//:linux_x86_64#44f31f701e7ed8dd
```

Decoding it as hex truncates it to zero bytes with no error. That was a real
bug in our own ETL and is a realistic trap for anything else reading this
field.
