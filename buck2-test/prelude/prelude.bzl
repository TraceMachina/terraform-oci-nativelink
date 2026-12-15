# Intentionally minimal. This repo defines its own rules rather than vendoring
# the upstream prelude as a submodule: the point of the exercise is to prove the
# NativeLink remote-execution path works, and a self-contained repo keeps the
# failure surface to the client config and the server rather than to whatever
# the prelude's toolchain detection happens to do on the machine running it.
