#!/bin/bash
# Sourced; the messages of the VM harness and of the justfile, all on stderr so that output piped elsewhere stays
# clean. Set tag, before or after sourcing, to name the sender; it defaults to the name of the script.

if [ -t 2 ]; then
  _log_bold=$(tput bold 2>/dev/null || :) _log_red=$(tput setaf 1 2>/dev/null || :)
  _log_green=$(tput setaf 2 2>/dev/null || :) _log_yellow=$(tput setaf 3 2>/dev/null || :)
  _log_blue=$(tput setaf 4 2>/dev/null || :) _log_magenta=$(tput setaf 5 2>/dev/null || :)
  _log_reset=$(tput sgr0 2>/dev/null || :)
else
  _log_bold='' _log_red='' _log_green='' _log_yellow='' _log_blue='' _log_magenta='' _log_reset=''
fi

# CI runners timestamp every line of their log themselves.
_log_prefix() {
  case ${CI:-} in
    '' | false) printf -v _log_prefix_text '[%s][%(%T)T]' "${tag:-${0##*/}}" -1 ;;
    *) printf -v _log_prefix_text '[%s]' "${tag:-${0##*/}}" ;;
  esac
}

info() {
  _log_prefix
  printf '%s\n' "$_log_bold$_log_blue$_log_prefix_text$_log_reset $*" >&2
}

success() {
  _log_prefix
  printf '%s\n' "$_log_bold$_log_green$_log_prefix_text$_log_reset $*" >&2
}

header() {
  _log_prefix
  printf '%s\n' "$_log_bold$_log_magenta$_log_prefix_text$_log_reset $*" >&2
}

warning() {
  _log_prefix
  printf '%s\n' "$_log_yellow$_log_prefix_text $*$_log_reset" >&2
}

# For failures the run survives, such as an assertion or a failing scenario.
fail() {
  _log_prefix
  printf '%s\n' "$_log_red$_log_prefix_text $*$_log_reset" >&2
  return 1
}

error() {
  fail "$@" || exit 1
}
