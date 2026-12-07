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
