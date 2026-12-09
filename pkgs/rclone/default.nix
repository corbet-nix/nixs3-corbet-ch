# rclone >= 1.76.0, the floor of nixosModules.rclone-volumes. 1.76.0 fixed uploads never starting while a dirty file keeps being read (an editor
# scrubbing a fresh recording held its upload back; rclone changelog). A BRIDGE: when the consumer's nixpkgs ships 1.76.0 or later this returns it
# unchanged; before that, nixpkgs' own derivation with version, source hash and vendorHash of nixpkgs' bump (NixOS/nixpkgs 795e2ce42742,
# "rclone: 1.75.2 -> 1.76.0"); tags, cmount, the cgofuse patch and the other ldflags stay the consumer's. Remove once no consumer's lock is older.
{ lib, rclone, fetchFromGitHub }:
let
  version = "1.76.0";
in
if lib.versionAtLeast rclone.version version then rclone
else
  rclone.overrideAttrs (prev: {
    inherit version;
    src = fetchFromGitHub {
      owner = "rclone";
      repo = "rclone";
      tag = "v${version}";
      hash = "sha256-QHmiqASFr4ZJQE+QsSXEbIlgNfsw8iOVvBLdl57bbDQ=";
    };
    vendorHash = "sha256-+08M76VSLYFZjblRMFXg925k0qOzW25By0YyeIOLNo4=";
    # the version stamp of `rclone version`; the other flags stay nixpkgs' own
    ldflags = map (f: if lib.hasPrefix "-X github.com/rclone/rclone/fs.Version=" f then "-X github.com/rclone/rclone/fs.Version=v${version}" else f) prev.ldflags;
  })
