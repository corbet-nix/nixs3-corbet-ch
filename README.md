# nixs3-corbet-ch

The Nix deployment of S3 in the `nixstorage` family: how S3 gateways and stores are built and run on NixOS. Nix level only; the
code lives in the c-level repositories ([cswd](https://git.corbet.ch/corbet-infra/cswd) SeaweedFS,
[cvgw](https://git.corbet.ch/corbet-infra/cvgw) VersityGW, [cjfs](https://git.corbet.ch/corbet-infra/cjfs) JuiceFS,
crfs RustFS). The private half, the declaration of our own buckets, owners and stores (`s3.nix`), stays in the infrastructure
repository.

## Contents

* `pkgs/seaweedfs-cw/default.nix` - SeaweedFS built from an upstream tag with the two patches of `cswd/patches/` (flake input
  `cswd`, a placeholder to pin once cswd carries them). It also produces the reproducible `linux_amd64.tar.gz` release asset
  the cswd Ansible role downloads.

```
nix build .#seaweedfs-cw
```
* `pkgs/rclone/default.nix` - rclone >= 1.76.0: the consumer's nixpkgs rclone once it ships 1.76.0 (1.76.0 fixed uploads never starting while a
  dirty file keeps being read), before that nixpkgs' own derivation with the 1.76.0 source.
* `modules/rclone-volumes/` - `nixosModules.rclone-volumes`: S3 buckets, optionally behind an rclone crypt layer (one encrypted object per
  file, file and folder names encrypted), mounted as permanent read-write volumes at a path, with a persistent VFS cache and the cache settings
  as options. Per volume `<name>`: `rclone-<name>.service` (the mount, at boot, never restarted by a switch), `rclone-<name>-metrics.service`
  (the upload queue and the cache as node_exporter textfile series `rclone_volume_*`, refreshed on the mount's own journal lines) and
  `rclone-<name>-<container>.service` (a running LXC container gets the host's current mount after every restart of rclone). Secrets are shell
  commands the consumer supplies (a sops extract, a credential file); the values go straight into rclone's environment, and the crypt password
  and salt are taken plain and obscured at every start. The consumer declares which buckets, where, with which keys (`s3.nix`).

```
nix build .#rclone
nix flake check     # rclone-volumes-module (evaluated host, rclone stubbed), rclone-volume-metrics, rclone-volume-attach (user namespace), rclone-version
```
