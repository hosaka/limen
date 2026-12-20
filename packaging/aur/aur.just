# Builds and checks the AUR packages, see packaging/aur.

import '../../common.just'

[doc('list recipes (default)')]
@help:
    just --justfile {{ quote(justfile()) }} --list aur --unsorted --no-aliases

[doc('build and check the AUR packages from the checkout, in a Podman container')]
[no-cd]
test:
    {{ quote(source_directory()) }}/container.sh test.sh

[arg('clone', help='The clone of the AUR repository limen.git')]
[doc('prepare the AUR commit of the release in build.zig.zon, never pushes')]
[no-cd]
update clone:
    {{ quote(source_directory()) }}/update.sh {{ quote(clone) }}
