#!/bin/bash
# Install Claude Desktop and Claude Code on the phone over the network
# (scripts/lib/remote.sh): copies duo2-claude-setup to /usr/local/sbin and runs
# it there (Anthropic's apt repositories, both packages).
#
#   ./install.sh            install, or update to the newest versions
#   ./install.sh --remove   remove both packages and the repositories
#
# Not in a built image: it is Anthropic's software from Anthropic's
# repositories, added by the owner's choice.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../../scripts/lib/remote.sh"

action=install
case "${1:-}" in
"") ;;
--remove) action=remove ;;
*)
    echo "usage: $0 [--remove]" >&2
    exit 2
    ;;
esac

stage=$(duo2_stage claude)
duo2_ssh "rm -rf $stage && mkdir -p $stage"
duo2_scp "$here/duo2-claude-setup" "$DUO2_HOST:$stage/"
duo2_ssh "set -eu
sudo install -m 0755 $stage/duo2-claude-setup /usr/local/sbin/duo2-claude-setup
rm -rf $stage
sudo duo2-claude-setup $action"
