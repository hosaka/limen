# Shared by the justfile and its modules, each imports it.

# the module's name, or the repository's at the top level, messages start with it
tag := if module_file() == justfile() { file_name(justfile_directory()) } else { file_stem(module_file()) }

# message functions of test/vm/log.sh, use `{{ logger }}` defines them in a recipe
logger := 'tag=' + quote(tag) + "\n" + '. ' + quote(source_directory() / 'test/vm/log.sh')

[private]
@onpath tool:
    echo 'using {{ require(tool) }}' > /dev/null
