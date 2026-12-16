#!/usr/bin/env sh
# Hermetic functional test of the router (tools/router.py): the real
# router against fake providers, a fake nvidia-smi and a fake /proc.
# No GPU, no root, loopback only.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I "$here/router_functional.py"
