# seaweedfs-cw: the SeaweedFS release the cswd boxes run, the upstream tag 4.51 with two patches (the patch level is cw2), because the release binary of
# upstream cannot be fixed by a flag:
#   upload-slot-wait-bound.patch     the S3 gateway's upload-slot wait waits with no timeout and no context, so each aborted client PUT pins one handler
#                                    and its socket while a volume stalls (seaweedfs/seaweedfs#12496); the patch answers 503 after 10 s.
#   volume-heartbeat-liveness.patch  a volume server keeps ONE heartbeat stream to ONE master and nothing bounds its silence; the patch probes the heartbeat
#                                    peer and drops the stream after six unanswered probes.
# The archive is the release of the cswd repository (a static Go binary, CGO off, built from the pinned upstream tag with the patches applied, when it was
# shipped), fetched by version and checksum. Nothing is compiled here. The archive holds `weed` beside LICENSE and the two patches. To move to a new
# release, change `version` and the hash together: the hash is the release's SHA256SUMS line for the archive, as SRI
# (`nix hash convert --hash-algo sha256 --to sri <hex>`).
{ lib, stdenvNoCC, fetchurl }:
let
  release = "0.2.0";
  upstreamVersion = "4.51";
  patchLevel = "cw2";
in
stdenvNoCC.mkDerivation {
  pname = "seaweedfs-cw";
  version = "${upstreamVersion}-${patchLevel}";
  src = fetchurl {
    url = "https://git.corbet.ch/corbet-infra/cswd/releases/download/v${release}/seaweedfs-cw-${upstreamVersion}-${patchLevel}-linux-amd64.tar.gz";
    hash = "sha256-o1XLTUcg4rsZphBwVln+dQOHepHcB1VQv1RSjDnhU/Y=";
  };
  sourceRoot = ".";
  dontBuild = true;
  # the binary stays byte-identical to the release (static: nothing to patch)
  dontFixup = true;
  installPhase = ''
    runHook preInstall
    install -Dm755 weed "$out/bin/weed"
    install -Dm644 -t "$out/share/seaweedfs-cw" LICENSE upload-slot-wait-bound.patch volume-heartbeat-liveness.patch
    runHook postInstall
  '';
  meta = {
    description = "SeaweedFS ${upstreamVersion} with a bounded S3 upload-slot wait (seaweedfs#12496) and a heartbeat liveness probe, the cswd release";
    homepage = "https://github.com/seaweedfs/seaweedfs";
    license = lib.licenses.asl20;
    mainProgram = "weed";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
