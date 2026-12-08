#!/usr/bin/env bash
# attach.test.sh: attach.py against the failure it exists for, in an unprivileged user + mount namespace (no root, no FUSE: a fuse-typed stand-in is not
# possible without /dev/fuse, so the "volume" is a tmpfs and attach.py's FUSE checks are relaxed by ATTACH_TEST_FSTYPE). Needs util-linux unshare and
# python3 >= 3.12 (os.setns). Usage: bash nix/rclone-volume/attach.test.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
# the test copy accepts tmpfs where the real one wants fuse
sed 's/"fuse" not in/"tmpfs" not in/; s/t.startswith("fuse")/t.startswith("tmpfs")/' "$here/attach.py" > "$t/attach.py"
cat > "$t/run.sh" <<RUN
set -eu
cd "$t"; mkdir -p host/vol ctr/vol ctr/other
mount --make-rshared /
mount -t tmpfs gen1 host/vol; echo gen1 > host/vol/id
unshare -m --propagation slave sh -c 'mount --rbind host/vol ctr/vol && mount --make-rslave ctr/vol && mount -t ramfs other ctr/other && echo \$\$ > ctr.pid && exec sleep 20' &
while [ ! -s ctr.pid ]; do sleep 0.1; done; P=\$(cat ctr.pid)
check() { got=\$(nsenter -t \$P -m cat "$t/ctr/vol/id" 2>&1); [ "\$got" = "\$1" ] || { echo "attach.test: \$2: container sees '\$got', wanted '\$1'" >&2; exit 1; }; }
check gen1 "start"
umount host/vol; mount -t tmpfs gen2 host/vol; echo gen2 > host/vol/id
check gen1 "after the restart (the failure attach.py exists for)"
python3 -I attach.py "$t/host/vol" \$P "$t/ctr/vol" >/dev/null
check gen2 "after attach"
python3 -I attach.py "$t/host/vol" \$P "$t/ctr/vol" | grep -q 'already the current mount' || { echo "attach.test: second run not idempotent" >&2; exit 1; }
if python3 -I attach.py "$t/host/vol" \$P "$t/ctr/other" 2>/dev/null; then echo "attach.test: attached over a foreign mount" >&2; exit 1; fi
python3 -I attach.py "$t/host/vol" \$P "$t/ctr/fresh" >/dev/null
got=\$(nsenter -t \$P -m cat "$t/ctr/fresh/id" 2>&1); [ "\$got" = gen2 ] || { echo "attach.test: no attach into a missing mount point: '\$got'" >&2; exit 1; }
kill %1 2>/dev/null || true
echo "attach.test: ok"
RUN
unshare -rm --propagation unchanged bash "$t/run.sh"
