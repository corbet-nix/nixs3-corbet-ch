# nixs3-corbet-ch

This repository is the S3 part of the `nixstorage` family of `nix*` NixOS
repositories. It provides:

- a NixOS module that mounts S3 buckets, optionally through an rclone crypt
  layer, as permanent read-write volumes with a persistent VFS cache;
- a build of SeaweedFS carrying two patches supplied by the
  [cswd](https://git.corbet.ch/corbet-infra/cswd) repository, together with the
  reproducible release archive that the cswd role downloads;
- an rclone package guaranteed to be at least 1.76.0, the floor of the module.

All outputs target `x86_64-linux`.

## Flake outputs

| Output | Content |
|---|---|
| `packages.x86_64-linux.seaweedfs-cw` | SeaweedFS 4.51 (`4.51-cw2`) built from upstream source with the two cswd patches, plus `linux_amd64.tar.gz` and its `.sha256`. |
| `packages.x86_64-linux.rclone` | rclone, at least 1.76.0 (see below). |
| `nixosModules.rclone-volumes` | The volumes module described in this document. |
| `systemManagerModules.rclone-volumes` | The same module file for a distro host managed by [system-manager](https://github.com/numtide/system-manager); see [Other planes](#other-planes). |
| `checks.x86_64-linux.*` | The checks described under [Checks and tests](#checks-and-tests). |

## Packages

### `seaweedfs-cw`

`pkgs/seaweedfs-cw/default.nix` builds SeaweedFS 4.51 (upstream commit
`153ab668c99731a6d29492bf6c61d0b4fa701101`) with CGO disabled and applies
`patches/upload-slot-wait-bound.patch` and
`patches/volume-heartbeat-liveness.patch` from the `cswd` flake input. `weed
version` reports the upstream commit with the `cw2` patch level.

The derivation also writes `$out/linux_amd64.tar.gz` (containing `weed`,
`LICENSE` and the two patches, with fixed mtime and owner and gzip without a
timestamp, so repeated builds have the same digest) and
`$out/linux_amd64.tar.gz.sha256`. This is the asset the cswd role downloads.
The binary is stripped of store references to `iana-etc`, `mailcap` and
`tzdata`.

```sh
nix build .#packages.x86_64-linux.seaweedfs-cw
```

### `rclone`

`pkgs/rclone/default.nix` returns the nixpkgs rclone unchanged when that
derivation is already at version 1.76.0 or later. Otherwise it overrides
nixpkgs' derivation with the 1.76.0 source, `vendorHash` and version stamp;
the remaining build flags stay nixpkgs' own. 1.76.0 is the module's floor
because it fixed uploads never starting while a dirty file keeps being read.

Either way the build carries `pkgs/rclone/s3-no-overwrite.patch` (20 lines of
`backend/s3/s3.go`) and the attribute `supportsNoOverwrite`. The patch adds the
s3 remote option `no_overwrite`: a request that creates a NEW object (rclone's
`Put`: the destination was not known to exist) carries `If-None-Match: *`; an
update of an object that exists and a server-side copy do not. rclone's own
`--header-upload 'If-None-Match: *'` cannot give that: it is process-wide and
rides on every upload and every server-side copy, so it also refuses an
editor's save in place (the old content stays, the new one is retried for ever)
and a rename over an existing name (an I/O error). The patch is a candidate for
upstream.

```sh
nix build .#packages.x86_64-linux.rclone
```

## `nixosModules.rclone-volumes`

`modules/rclone-volumes/default.nix` defines
`services.rcloneVolumes.<name>`: one S3 bucket per attribute name, mounted at
a path as a permanent read-write volume with `--vfs-cache-mode full` and a
persistent cache. With `crypt` set, an rclone crypt remote sits above the
bucket (one encrypted object per file, file and directory names encrypted);
the cache holds plaintext because crypt decrypts above it.

For each enabled volume `<name>` the module generates:

| Unit | Behaviour |
|---|---|
| `rclone-<name>.service` | `rclone mount`, `Type=notify`, wanted by `multi-user.target`. `restartIfChanged` and `stopIfChanged` are `false`, so a system switch never restarts it and a new definition takes effect at the next start. `Restart=on-failure`, `RestartSec=10s`, ordered before the units in `before` and after `network.target`. `SuccessExitStatus=143`: rclone exits with 143 when a stop sends SIGTERM, and that ends the unit clean. On stop, `fusermount3 -uz` removes a mount that is still there (a killed rclone); after a clean stop rclone has unmounted already and nothing is run. Every rclone call has a configuration named (`RCLONE_CONFIG`), so rclone does not look for a home directory. The unit requires the mounts of `cacheDir` and of `secrets.requiresMountsFor`, and upholds the metrics and attach units. |
| `rclone-<name>-metrics.service` | Present when `metrics.enable` is true. Runs `metrics.sh follow`, is bound to the mount unit, and on every journal line of the mount that contains `vfs cache` refreshes the textfile `<textfileDir>/rclone-<name>.prom`. Its `ExecStopPost` writes `rclone_volume_up 0`. |
| `rclone-<name>-<container>.service` | One per `lxcPassThrough` entry. A oneshot, `RemainAfterExit`, bound to and ordered after the mount, wanted by and ordered after the container's unit. It runs `attach.py`, which gives a running container the host's current mount. |

The start script of the mount writes rclone's configuration into
`/run/rclone-<name>/rclone.conf`. That is the unit's `RuntimeDirectory`: tmpfs,
mode 0700, removed when the unit stops. The commands in `secrets.*` run in the
start script, and their output goes into that file only, never into the Nix
store, the environment or the unit's command line. The crypt password and salt
are read plain and passed through `rclone obscure -` at every start. No secret
value is stored by the module.

The remote names are the volume name in lower case (letters and digits): the
mounted remote, plus `<name>s3` for the S3 remote below a crypt layer. The VFS
cache of a volume therefore lives in `<cacheDir>/vfs/<name>` and
`<cacheDir>/vfsMeta/<name>`, the same at every start. rclone re-uploads dirty
files it finds there after a restart. Before nixs3 used a configuration file,
the remotes came from `RCLONE_CONFIG_<NAME>_*` environment variables. rclone
treats such a remote as overridden and adds a hash of its settings to the name
(`<NAME>{xxxxx}`). Because the crypt password is obscured with a fresh nonce
at every start, the cache directory changed at every start, and files that
were not yet uploaded stayed behind in the old directory.

`attach.py` clones the host's mount tree at the volume path, enters the
container's mount namespace, detaches stale FUSE mounts at the target
(lazily) and attaches the clone. It refuses to detach anything that is not a
FUSE mount, does nothing for a stopped container, and creates a missing
target directory inside the container. With `requireCacheMountPoint` enabled
(the default), the mount unit asserts that `cacheDir` is a mount point of its
own.

The module also asserts that a volume with `crypt` sets both
`secrets.cryptPassword` and `secrets.cryptSalt`, and that no two volumes
share a `cacheDir`. It creates each mount point with a tmpfiles rule
(`d <path> 0755 root root -`).

### Metrics series

The textfile contains, per volume:

| Series | Meaning |
|---|---|
| `rclone_volume_up` | 1 when the remote control answered, 0 otherwise or after the mount stopped. |
| `rclone_volume_upload_queue_bytes` | Bytes not yet uploaded (queued and uploading). |
| `rclone_volume_uploads_queued` | Files waiting for an upload. |
| `rclone_volume_uploads_in_progress` | Files being uploaded. |
| `rclone_volume_upload_max_tries` | Highest try count of any queued file. |
| `rclone_volume_cache_bytes` | Bytes held by the VFS cache. |
| `rclone_volume_cache_files` | Files held by the VFS cache. |
| `rclone_volume_cache_errored_files` | Files rclone could not write back. |
| `rclone_volume_cache_out_of_space` | 1 while rclone finds the cache disk full. |
| `rclone_volume_cache_free_bytes` | Free bytes of the file system that holds the cache. rclone reports far more free space to a writer than a disk has, so a recording cannot see its disk fill: this series is how a rule can. |
| `rclone_volume_upload_oldest_modified_timestamp_seconds` | When the queued file that has waited longest was last written (a recording is last written when it stops); `0` when nothing waits. Absent when the cache record of a queued file cannot be read: an unknown age is not reported as no age. `time()` minus this is the age of the oldest finished file that is still not in the bucket, whatever the uplink. |
| `rclone_volume_stats_timestamp_seconds` | When the series were written. |

rclone's own `rclone_*` counters from its `/metrics` page are included with a
`volume` label; its `go_*` and `process_*` families are not, to avoid
colliding with node_exporter.

## Options

The module declares one top-level option and the per-volume options below.
Type names are NixOS types without the `types.` prefix. "required" means the
option has no default and must be set.

### Top level

| Option | Type | Default | Purpose |
|---|---|---|---|
| `services.rcloneVolumes` | attrs of submodule | `{ }` | One entry per volume, keyed by volume name. |

### Per volume

Prefix every path below with `services.rcloneVolumes.<name>.`.

### Core

| Option | Type | Default | Purpose |
|---|---|---|---|
| `enable` | bool | `true` | Mount this volume. |
| `path` | str | required | The mount point; a plain directory created by tmpfiles. |
| `package` | package | the built-in rclone (>= 1.76.0) | The rclone executable. |
| `uid` | int | required | Owner of every file. |
| `gid` | int | required | Group of every file. |
| `umask` | str | `"007"` | `--umask`; with the default, files are 0660 and directories 0770. |
| `extraArgs` | list of str | `[ ]` | More `rclone mount` flags. |
| `extraPath` | list of str | `[ ]` | Directories appended to the start script's `PATH` after the store paths (on a distro host: the directory of the setuid `fusermount3`). |
| `startTimeout` | str | `"2min"` | `TimeoutStartSec` of the mount. rclone's start re-queues every file the cache holds that was not uploaded yet and looks each one up at the remote first, so on a host that may boot without a working network the start has no bound of its own: such a host sets `"infinity"`. The mount is wanted, not ordered before anything, so a long start delays no boot target. |
| `before` | list of str | `[ ]` | Units ordered after the mount (its consumers). |

### `remote`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `remote.provider` | str | `"Other"` | rclone S3 provider name. |
| `remote.endpoint` | null or str | `null` | S3 endpoint URL; `null` leaves it unset. |
| `remote.region` | null or str | `null` | S3 region; `null` leaves it unset. |
| `remote.bucket` | str | required | The bucket, optionally `bucket/prefix`. |
| `remote.extraConfig` | attrs of str | `{ }` | Additional S3 remote options as rclone config keys. |
| `remote.noOverwrite` | bool | `false` | The s3 remote's `no_overwrite`: every new object is written with `If-None-Match: *`, so the store refuses to replace an object that has the name; an intended overwrite and a rename are not affected. Needs this flake's rclone as `package` (asserted) and a store with conditional writes. |

### `crypt`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `crypt` | null or submodule | `null` | An rclone crypt layer over the bucket; `null` mounts the objects as they are. |
| `crypt.filenameEncryption` | enum (`standard`, `obfuscate`, `off`) | `"standard"` | rclone crypt `filename_encryption`. |
| `crypt.directoryNameEncryption` | bool | `true` | rclone crypt `directory_name_encryption`. |

### `secrets`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `secrets.accessKeyId` | str | required | Shell command printing the S3 access key id. |
| `secrets.secretAccessKey` | str | required | Shell command printing the S3 secret access key. |
| `secrets.cryptPassword` | null or str | `null` | Shell command printing the crypt password (plain); required when `crypt` is set. |
| `secrets.cryptSalt` | null or str | `null` | Shell command printing the crypt salt (plain, rclone's `password2`); required when `crypt` is set. |
| `secrets.path` | list of packages | `[ ]` | Packages the commands need (for example sops). |
| `secrets.environment` | attrs of str | `{ }` | Environment for the commands. |
| `secrets.requiresMountsFor` | list of str | `[ ]` | Paths the commands read. |

### Cache and VFS settings

| Option | Type | Default | Purpose |
|---|---|---|---|
| `cacheDir` | str | required | `--cache-dir`; unique per volume. |
| `requireCacheMountPoint` | bool | `true` | Refuse to start unless `cacheDir` is a mount point of its own. |
| `settings.cacheMaxSize` | null or str | `null` | `--vfs-cache-max-size` (clean data only). |
| `settings.cacheMaxAge` | null or str | `null` | `--vfs-cache-max-age` (rclone's default is 1h). |
| `settings.cacheMinFreeSpace` | null or str | `null` | `--vfs-cache-min-free-space`. |
| `settings.writeBack` | null or str | `null` | `--vfs-write-back`. |
| `settings.transfers` | null or positive int | `null` | `--transfers`. |
| `settings.chunkSize` | null or str | `null` | `--s3-chunk-size`. |
| `settings.uploadConcurrency` | null or positive int | `null` | `--s3-upload-concurrency`. |
| `settings.readAhead` | null or str | `null` | `--vfs-read-ahead`. |
| `settings.bufferSize` | null or str | `null` | `--buffer-size`. |

### `metrics`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `metrics.enable` | bool | `true` | Enable rclone's loopback `/metrics` and the textfile series of the upload queue and cache. |
| `metrics.port` | port | required | Loopback port for `--metrics-addr`. |
| `metrics.textfileDir` | str | `"/var/lib/node-exporter-textfile"` | node_exporter's textfile collector directory. |
| `metrics.journalctl` | str | the host's systemd package | The `journalctl` that follows the mount's journal. A distro host names its own: it reads that host's journal files. |

### `lxcPassThrough`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `lxcPassThrough` | attrs of submodule | `{ }` | Running LXC containers that receive the current mount after each start of it and of them. |
| `lxcPassThrough.<container>.container` | str | the attribute name | LXC container name (`lxc-info -n`). |
| `lxcPassThrough.<container>.lxcPath` | str | required | The container's lxcpath (`lxc-info -P`). |
| `lxcPassThrough.<container>.unit` | str | required | The unit that starts the container; the attach is ordered after and wanted by it. |
| `lxcPassThrough.<container>.target` | null or str | `null` | Path inside the container; `null` uses the volume's `path`. |

## Other planes

`systemManagerModules.rclone-volumes` is the same file as the NixOS module. It needs only what system-manager also has
(`assertions`, `systemd.services`, `systemd.tmpfiles.rules`) and nothing NixOS-only, so a distro host (for example a laptop on Arch) can
declare a volume the same way. Four options exist for such a host:

| Option | Use on a distro host |
|---|---|
| `package` | This flake's rclone from the store (the one `remote.noOverwrite` needs; the host's `fusermount3` comes through `extraPath`), or, for a volume without `remote.noOverwrite`, a wrapper around the distro's own rclone (`pkgs.writeShellScriptBin "rclone" ''exec /usr/bin/rclone "$@"''`) when that is at least 1.76.0. |
| `extraPath` | `[ "/usr/bin" ]`: `fusermount3` is setuid only there. |
| `metrics.journalctl` | `"/usr/bin/journalctl"`. |
| `startTimeout` | `"infinity"` on a host that may boot offline (see the option). |

What a recording made without a network does, in rclone's own code (v1.76.0): a file written to the mount lands in the VFS cache directory and is
marked dirty in its cache record (`vfs/vfscache/item.go`, `_dirty`); it is queued for upload when it is closed and not before; a failed upload is retried
for ever, the delay doubling up to five minutes (`vfs/vfscache/writeback/writeback.go`, `maxUploadDelay`, and its own FIXME that there is no maximum
number of attempts); dirty files are never evicted (`vfs/vfscache/cache.go`); after a restart or a reboot the cache is walked and every dirty file is
queued again (`item.go`, `reload`), also when the remote cannot be reached. Creating a *new* file while offline needs its directory's listing in the
VFS directory cache: a listing older than `--dir-cache-time` is read again and the error returned (`vfs/dir.go`, `_readDir`), so a host that records
offline sets `--dir-cache-time` long (`extraArgs`) and lists the directory once while online.

## Usage

Add this flake as an input and import the module.

```nix
# flake.nix of the consuming configuration
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.nixs3.url = "git+https://git.corbet.ch/corbet-nix/nixs3-corbet-ch.git?allRefs=1";

  outputs = { self, nixpkgs, nixs3 }: {
    nixosConfigurations.host-a = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        nixs3.nixosModules.rclone-volumes
        ./configuration.nix
      ];
    };
  };
}
```

```nix
# configuration.nix
{
  services.rcloneVolumes.media = {
    path = "/media";
    remote = {
      provider = "Other";
      endpoint = "https://s3.example.org";
      region = "eu-central-1";
      bucket = "media";
    };
    secrets = {
      accessKeyId = "cat /run/secrets/s3-access-key-id";
      secretAccessKey = "cat /run/secrets/s3-secret-access-key";
    };
    cacheDir = "/var/cache/rclone/media";
    # The default requires cacheDir to be a mount point of its own.
    requireCacheMountPoint = false;
    metrics.port = 9573;
    uid = 1000;
    gid = 100;
  };
}
```

A crypt volume adds the crypt layer and its two secrets:

```nix
{
  services.rcloneVolumes.media = {
    # ... the options above ...
    crypt = {
      filenameEncryption = "standard";
      directoryNameEncryption = true;
    };
    secrets.cryptPassword = "cat /run/secrets/rclone-crypt-password";
    secrets.cryptSalt = "cat /run/secrets/rclone-crypt-salt";
  };
}
```

## Integration with other nix* repositories

- Flake inputs: `cswd` (`git+https://git.corbet.ch/corbet-infra/cswd.git`,
  `flake = false`), which supplies the SeaweedFS patches, and `nixpkgs`
  (`nixos-unstable`).
- No other `nix*` repository in the family lists this repository as a flake
  input.

## Checks and tests

`checks.${system}` is defined in `checks/default.nix`. None of the checks
builds rclone. The module check evaluates a host with a stub rclone, and the
cache-name check uses nixpkgs' rclone.

| Check | What it verifies |
|---|---|
| `rclone-volumes-module` | Evaluates a NixOS host with one crypt volume and one LXC pass-through entry. Asserts that the three units exist, that the cache mount-point assertion and `Upholds` are set, that `restartIfChanged` is false, that exit status 143 counts as success, that `before` is honoured, that the attach unit is wanted by the container unit and bound to the mount, and that the mount-point tmpfiles rule is present. It then checks the generated start script for the expected flags, rclone configuration and `rclone obscure -` call, and fails on any shell variable on rclone's command line. |
| `rclone-no-overwrite` | Builds this flake's rclone and runs it against rclone's own S3 server on loopback with `--dump headers`: with `no_overwrite` a new object is sent with `If-None-Match: *`; an update of an existing object, and a server-side move, are not; a remote without the option never sends it. (That the store then answers 412 is a property of the store, tested by hand against the real one, not here.) |
| `rclone-volumes-distro-host` | Evaluates the module with only the options a system-manager host has (no `systemd.package`, no users, no wrappers) and a wrapper as `package`. The start script's `PATH` must end in the extra directory, the unit must carry `startTimeout`, the mount must still be `Type=notify` and never restarted by a switch, and the metrics writer must name the host's `journalctl`. `remote.noOverwrite` with an rclone that lacks the option must fail an assertion; with this flake's rclone it holds. |
| `rclone-volume-cache-name` | Runs the generated start script twice in an empty environment (no `HOME`), with a stub standing in for `rclone mount` that records what it receives. Neither start may log an rclone `ERROR`. Each start must write a 0600 configuration file with the lower-case remotes `media` and `medias3` and a freshly obscured password, mount `media:`, and pass no remote through the environment. It then serves a crypt bucket on loopback S3 with real rclone from both files, and requires exactly one cache directory, `vfs/media` and `vfsMeta/media`. |
| `rclone-version` | Asserts that `packages.x86_64-linux.rclone` is at least 1.76.0. |
| `rclone-volume-metrics` | Runs `modules/rclone-volumes/metrics.test.sh`, which tests the pure `render` and `oldest` modes of `metrics.sh` against recorded inputs (including an unknown age or free space, which must be left out, not reported as 0). |
| `rclone-volume-attach` | Runs `modules/rclone-volumes/attach.test.sh`, which exercises `attach.py` against two generations of a mount inside an unprivileged user and mount namespace. |

Run all checks:

```sh
nix flake check
```

Run a single check:

```sh
nix build .#checks.x86_64-linux.rclone-volumes-module
```

`.ci/ccid.toml` selects the checks for CI: `native`, `eval` and `list` for the
`verify` job on pushes and pull requests, and `all-systems` for the manual
`heavy` job. `.forgejo/workflows/ci.yml` and `.forgejo/workflows/heavy.yml` are
the generated adapters that run those jobs.
