# swfs-tool: the outcome check of an S3 gateway (`swfs-tool verify-s3`) and the gate and rolling apply of a SeaweedFS
# cluster, built from the cswd collection (tools/swfs-tool, its own Cargo.lock). `cargo test` runs in the check phase with
# a fake S3 and a fake runner (no network, no cluster).
{ lib, rustPlatform, makeWrapper, git, sops, coreutils, cswd }:
rustPlatform.buildRustPackage {
  pname = "swfs-tool";
  version = (lib.importTOML "${cswd}/tools/swfs-tool/Cargo.toml").package.version;

  src = "${cswd}/tools/swfs-tool";
  cargoLock.lockFile = "${cswd}/tools/swfs-tool/Cargo.lock";
  cargoBuildFlags = [ "--locked" ];
  cargoTestFlags = [ "--locked" ];

  nativeBuildInputs = [ makeWrapper ];
  doCheck = true;

  # The tool spawns sops, git, date and ./run (which needs `nix` from the caller's PATH, so the PATH is extended, not replaced).
  postInstall = ''
    wrapProgram $out/bin/swfs-tool --suffix PATH : ${lib.makeBinPath [ git sops coreutils ]}
  '';

  meta.mainProgram = "swfs-tool";
}
