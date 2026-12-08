#!/bin/bash
# Run inside the duo-build VM (once, with sudo): keep the kernel tree and build
# output on the VM's own ext4 disk and bind them over the repository's ignored
# src/ and out/ (the repository itself is the Mac's checkout, shared over
# virtiofs, which is case-insensitive and too slow for a kernel build).
#   limactl shell duo-build sudo vm/lima/setup-work.sh
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
U=${SUDO_USER:-$(id -un)}
for d in src out; do
    install -d -o "$U" -g "$U" "/work/$d" "$R/$d"
    unit=$(systemd-escape -p --suffix=mount "$R/$d")
    cat > "/etc/systemd/system/$unit" <<UNIT
[Unit]
Description=duo-os $d on the VM's ext4 disk
After=local-fs.target
RequiresMountsFor=$R

[Mount]
What=/work/$d
Where=$R/$d
Type=none
Options=bind

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable --now "$unit"
done
for d in src out; do findmnt -no SOURCE,TARGET "$R/$d"; done
