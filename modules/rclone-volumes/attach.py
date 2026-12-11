# attach.py: give a RUNNING LXC container the host's CURRENT mount of a volume (nixosModules.rclone-volumes, lxcPassThrough).
#
# Why: a container's lxc.mount.entry binds the volume when the container STARTS. A bind of a FUSE mount is a copy of that one mount: when rclone
# restarts on the host (a crash, a restart), the host gets a new mount and the container keeps the old one, whose FUSE connection is gone (every
# access: "Transport endpoint is not connected") until the container restarts. Mount propagation cannot carry it when the volume IS the mount point
# (it would, for mounts made BELOW a bound directory). attach.test.sh shows it with two generations of a mount.
#
# What it does, as root on the host: clones the host's mount tree at SOURCE (open_tree OPEN_TREE_CLONE|AT_RECURSIVE), enters the container's mount
# namespace, and if TARGET there is not already the same file system (st_dev), detaches the stale FUSE mounts at TARGET (lazily, MNT_DETACH: an open
# file of a dead mount cannot block it) and attaches the clone (move_mount). Nothing but FUSE mounts at TARGET is ever detached; anything else is
# refused. A stopped container is left alone (its mount entry binds the current mount at its next start). A running container that has no TARGET
# yet (it started before the volume existed) gets the directory, as its mount entry's create=dir would make it at a start.
#
# Usage: attach.py SOURCE PID TARGET        PID = the container's init process (lxc-info -p), TARGET = the path inside the container
import ctypes
import os
import sys

SYS_OPEN_TREE, SYS_MOVE_MOUNT = 428, 429  # x86_64 and aarch64 share the new mount API numbers
OPEN_TREE_CLONE, OPEN_TREE_CLOEXEC, AT_RECURSIVE, AT_FDCWD = 1, 0o2000000, 0x8000, -100
MOVE_MOUNT_F_EMPTY_PATH, MNT_DETACH = 0x4, 2

libc = ctypes.CDLL(None, use_errno=True)
libc.syscall.restype = ctypes.c_long


def die(msg, code=1):
    print(f"attach: {msg}", file=sys.stderr)
    sys.exit(code)


def mounts_at(target, mountinfo="/proc/self/mountinfo", dir_fd=None):
    """the file system types mounted at target, bottom first, in the mount namespace that MOUNTINFO describes (default: this process')"""
    found = []
    with open(os.open(mountinfo, os.O_RDONLY | os.O_CLOEXEC, dir_fd=dir_fd)) as f:
        for line in f:
            p = line.split()
            if p[4] == target:
                found.append(p[p.index("-") + 1])
    return found


def main(argv):
    if len(argv) != 4:
        die("usage: attach.py SOURCE PID TARGET", 64)
    source, pid, target = argv[1], int(argv[2]), argv[3]
    if not (os.path.isabs(source) and os.path.isabs(target)):
        die("SOURCE and TARGET must be absolute paths", 64)
    want = os.stat(source).st_dev  # the volume's root: rclone answers it from memory
    if "fuse" not in (mounts_at(source) or [""])[-1]:
        die(f"{source} is not a FUSE mount on this host: nothing to attach", 2)
    fd = libc.syscall(SYS_OPEN_TREE, AT_FDCWD, source.encode(), OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC | AT_RECURSIVE)
    if fd < 0:
        die(f"open_tree {source}: {os.strerror(ctypes.get_errno())}")
    # The host's /proc, kept open across setns: the container's own /proc belongs to its PID namespace, in which this process has no entry, so
    # /proc/self does not exist there (opening /proc/self/mountinfo fails with FileNotFoundError). The container's mount table is read as
    # /proc/<its init>/mountinfo of the host's /proc instead, which shows the init's (= the container's) mount namespace.
    host_proc = os.open("/proc", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    os.setns(os.open(f"/proc/{pid}/ns/mnt", os.O_RDONLY | os.O_CLOEXEC), os.CLONE_NEWNS)
    os.chdir("/")
    try:
        have = os.stat(target).st_dev
    except OSError:
        have = None  # ENOTCONN: the stale mount of a dead rclone
    if have == want:
        print(f"attach: {target} in pid {pid}'s namespace is already the current mount")
        return
    stack = mounts_at(target, f"{pid}/mountinfo", dir_fd=host_proc)
    if any(not t.startswith("fuse") for t in stack):
        die(f"{target} in the container holds a non-FUSE mount ({', '.join(stack)}): refusing to touch it")
    for _ in stack:
        if libc.umount2(target.encode(), MNT_DETACH) != 0:
            die(f"umount2 {target}: {os.strerror(ctypes.get_errno())}")
    if not os.path.lexists(target):
        os.mkdir(target, 0o755)  # a container that ran before the volume existed: what create=dir does at a start
        print(f"attach: made the mount point {target} in the container")
    if not os.path.isdir(target) or os.path.islink(target):
        die(f"{target} is not a directory in the container")
    if libc.syscall(SYS_MOVE_MOUNT, fd, b"", AT_FDCWD, target.encode(), MOVE_MOUNT_F_EMPTY_PATH) != 0:
        die(f"move_mount to {target}: {os.strerror(ctypes.get_errno())}")
    print(f"attach: {source} attached at {target} in pid {pid}'s namespace (detached {len(stack)} stale mount(s))")


if __name__ == "__main__":
    main(sys.argv)
