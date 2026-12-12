# Builds and fetches VM images and runs the scenarios in them, see test/vm/README.md.

import '../../common.just'

[doc('list recipes (default)')]
@help:
    just --justfile {{ quote(justfile()) }} --list vm --unsorted --no-aliases

[arg('image', help='Image to build, a directory of test/vm')]
[doc('build an image, asks for root itself')]
[no-cd]
build image='void':
    {{ quote(source_directory()) }}/{{ image }}/build.sh

[arg('image', help='Image to download')]
[doc('download the image published by CI')]
[no-cd]
fetch image='void':
    {{ quote(source_directory()) }}/fetch.sh {{ image }}

[arg('image', help='Image to boot')]
[arg('scenarios', help='Scenarios to run, every one when empty')]
[doc('run scenarios in an image')]
[no-cd]
test image='void' *scenarios:
    {{ quote(source_directory()) }}/run.sh {{ image }} {{ scenarios }}

[arg('image', help='Image to boot')]
[doc('boot an image with a display and print the ssh command')]
[no-cd]
shell image='void':
    {{ quote(source_directory()) }}/shell.sh {{ image }}

[doc('remove the images of other recipes and the directories of failed runs')]
[no-cd]
clean:
    {{ quote(source_directory()) }}/clean.sh
