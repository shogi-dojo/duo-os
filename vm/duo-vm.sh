#!/bin/sh
# Compatibility entry point for make targets and existing scripts.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
exec ruby "$here/duo-vm.rb" "$@"
