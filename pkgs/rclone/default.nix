# rclone 1.76.0, the floor of nixosModules.rclone-volumes (1.76.0 fixed uploads never starting while a dirty file keeps being read: an editor scrubbing a fresh
# recording held its upload back; rclone changelog): the upstream release, fetched by version and checksum; nothing is compiled here. Upstream builds one static
# executable (no build tag; `rclone mount` on Linux is the pure Go FUSE mount, which is the one the module runs), so nothing is patched and the binary stays
# byte-identical to the release. `fusermount3` comes from the host, as the module's `extraPath` provides.
#
# TO MOVE TO A NEW RELEASE: change `version` and `hash` together. The hash is the zip's line in the release's SHA256SUMS
# (https://downloads.rclone.org/v<version>/SHA256SUMS) as SRI: `nix hash convert --hash-algo sha256 --to sri <hex>`.
{ lib, stdenvNoCC, fetchurl, unzip }:
let
  version = "1.76.0";
  dir = "rclone-v${version}-linux-amd64";
in
stdenvNoCC.mkDerivation {
  pname = "rclone";
  inherit version;

  src = fetchurl {
    url = "https://downloads.rclone.org/v${version}/${dir}.zip";
    hash = "sha256-sA8AsyZsN2RBOv5ZnT7DFvb0Oz4OqKC8HRhtITPkbfc=";
  };

  nativeBuildInputs = [ unzip ];
  sourceRoot = dir;
  dontBuild = true;
  # the binary stays byte-identical to the release (static: nothing to patch)
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 rclone $out/bin/rclone
    install -Dm644 rclone.1 $out/share/man/man1/rclone.1
    runHook postInstall
  '';

  meta = {
    description = "Command line program to sync files and directories to and from cloud storage";
    homepage = "https://rclone.org";
    license = lib.licenses.mit;
    mainProgram = "rclone";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
