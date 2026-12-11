# seaweedfs-cw: the SeaweedFS release the cswd boxes run, built here from the upstream tag with two patches,
# because the release binary cannot be fixed by a flag:
#   upload-slot-wait-bound.patch  the S3 gateway's upload-slot wait (CircuitBreaker.Limit) waits on a sync.Cond with no timeout
#                                 and no context, so each aborted client PUT pins one handler and its socket while a volume
#                                 stalls (seaweedfs/seaweedfs#12496; seen in production on a cold tier). The patch
#                                 answers 503 after 10 s and returns at once when the client is gone.
#   volume-heartbeat-liveness.patch  a volume server keeps ONE heartbeat stream to ONE master and nothing bounds its
#                                 silence: gRPC keepalive is answered by the transport of a master whose handlers are stuck behind their
#                                 raft-state lock, and Send only blocks once a flow-control window is full. Such a
#                                 follower pins every volume server that heartbeats to it, for as long as it stays stuck, while the real leader
#                                 sees no data node.
#                                 The patch probes the heartbeat peer with GetMasterConfiguration (the same raft lookup as the heartbeat
#                                 handler and /cluster/status); six unanswered probes in a row (10 s each) drop the stream, and the loop
#                                 moves on to the next master and, through a follower's reply, to the leader.
# rig/master-hang-hook.patch is NOT part of this build: a test hook that makes a master alive-but-silent, applied only to the
# non-production rig builds (see rig/README.md).
# Same build as upstream's linux_amd64 release asset (.github/workflows/binaries_release*.yml): CGO off, no build tags, a static
# binary that runs on the boxes without Nix. `$out/linux_amd64.tar.gz` is the asset the cswd role downloads (`weed` at the top
# plus LICENSE and the patch; fixed mtime/owner, gzip without a timestamp), so the same source gives the same sha256 on every
# build (`nix build --rebuild` checks it).
# Publish the asset once per version as an immutable generic package; its URL and sha256 then go into the cswd role variables.
# One difference to upstream's binary, from nixpkgs' Go: its stdlib names iana-etc, mailcap and tzdata store paths. They are
# stripped (remove-references-to); mime types and zoneinfo then fall back to the system paths as upstream's do, while
# /etc/services and /etc/protocols are replaced (not prepended) by nixpkgs, so the binary uses Go's built-in port/protocol
# tables. That only matters for named ports; every cswd unit passes numeric ports.
# When upstream ships the bound, this collapses to the release URL + sha256 in the inventory again.
{ lib
, cswd
, buildGoModule
, fetchFromGitHub
, gnutar
, gzip
, removeReferencesTo
, iana-etc
, mailcap
, tzdata
}:

let
  upstreamVersion = "4.51";
  rev = "153ab668c99731a6d29492bf6c61d0b4fa701101"; # tag 4.51
  patchLevel = "cw2";
in
buildGoModule (finalAttrs: {
  pname = "seaweedfs-cw";
  version = "${upstreamVersion}-${patchLevel}";

  src = fetchFromGitHub {
    owner = "seaweedfs";
    repo = "seaweedfs";
    inherit rev;
    hash = "sha256-LyBKd/tOwziQsGLfMRCDFqueoS+7PX9W/3vlCrIGLu4=";
  };

  patches = [ "${cswd}/patches/upload-slot-wait-bound.patch" "${cswd}/patches/volume-heartbeat-liveness.patch" ];

  vendorHash = "sha256-R4lScTEEEBMnpVp41bw0vnVQimCYieisxpumTXeJWh0=";

  subPackages = [ "weed" ];

  env.CGO_ENABLED = 0;

  # `weed version` shows the upstream commit with the patch level, so a box tells which build it runs.
  ldflags = [
    "-s"
    "-w"
    "-X github.com/seaweedfs/seaweedfs/weed/util/version.COMMIT=${builtins.substring 0 12 rev}-${patchLevel}"
  ];

  # The patched package's own tests (the bound, the cancelled client, a slot freed in time; the heartbeat liveness watcher) plus the
  # breaker's existing ones; the full upstream suite needs running servers.
  checkPhase = ''
    runHook preCheck
    go test ./weed/s3api/ -run 'TestUploadSlotWaitBound|TestLimit' -count=1
    go test ./weed/server/ -run 'TestWatchMasterLiveness|TestVolumeServerStartsPastAHungSeedMaster|TestSilentMasterReleasesItsHeartbeatStream' -count=1
    runHook postCheck
  '';

  nativeBuildInputs = [ removeReferencesTo ];

  postInstall = ''
    remove-references-to -t ${iana-etc} -t ${mailcap} -t ${tzdata} "$out/bin/weed"
  '';

  # After the fixup's strip, so the asset carries exactly $out/bin/weed.
  postFixup = ''
    mkdir -p "$TMPDIR/asset"
    cp "$out/bin/weed" "$TMPDIR/asset/weed"
    chmod 0755 "$TMPDIR/asset/weed"
    # Apache-2.0: the licence and the change travel with the binary.
    install -m 0644 "$NIX_BUILD_TOP/$sourceRoot/LICENSE" "$TMPDIR/asset/LICENSE"
    install -m 0644 ${cswd}/patches/upload-slot-wait-bound.patch "$TMPDIR/asset/upload-slot-wait-bound.patch"
    install -m 0644 ${cswd}/patches/volume-heartbeat-liveness.patch "$TMPDIR/asset/volume-heartbeat-liveness.patch"
    ${gnutar}/bin/tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --format=gnu \
      -C "$TMPDIR/asset" -cf - LICENSE upload-slot-wait-bound.patch volume-heartbeat-liveness.patch weed | ${gzip}/bin/gzip -9 -n > "$out/linux_amd64.tar.gz"
    sha256sum "$out/linux_amd64.tar.gz" | cut -d' ' -f1 > "$out/linux_amd64.tar.gz.sha256"
  '';

  # A static binary: it must not reference the store.
  allowedReferences = [ ];

  meta = {
    description = "SeaweedFS ${upstreamVersion} with a bounded S3 upload-slot wait (seaweedfs#12496) and a heartbeat liveness probe, the cswd build";
    homepage = "https://github.com/seaweedfs/seaweedfs";
    license = lib.licenses.asl20;
    mainProgram = "weed";
    platforms = [ "x86_64-linux" ];
  };
})
