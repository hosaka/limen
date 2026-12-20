# Development

This page covers running limen's tests and linters. Setup of each distribution is in the [README](../README.md#setup).

`zig build test` runs the unit and golden tests, and `just test` adds the self-test of the shell harness. `just fuzz run [limit]` fuzzes the readers of limen with Zig's built-in fuzzer, see [test/fuzz/README.md](../test/fuzz/README.md). The acceptance tests boot a virtual machine under QEMU and run limen in it, they are described in [test/vm/README.md](../test/vm/README.md). `just aur test` builds the AUR packages from the checkout in an Arch container with Podman and checks them, as CI's `aur` job does. `just clean` removes Zig's cache, the images of other VM recipes, the directories of failed VM runs, and the fuzz cache (with the fuzzer's own corpus and coverage data) and run logs. It keeps the current VM image, the fuzz crash inputs and anything a running VM or fuzz run uses. Run it when nothing is building, since a build loses the cache under it.

The linters are pinned in `mise.toml`. Run `just init` once to install them and the git hook, which runs every check on commit, `just lint` runs the same checks on the whole tree. Zig is not managed by mise: use the one on your `PATH` or set `ZIG`.

Every feature has scenarios in Void and Arch virtual machines. They boot through UEFI and Limine the way a real install does, drive limen over SSH and catch regressions. Fuzz tests on Zig's built-in fuzzer cover the readers of limen that take text it does not control. The two READMEs describe how to run them.
