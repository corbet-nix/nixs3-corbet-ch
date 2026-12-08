# The checks of nixs3 (`nix flake check`, or one: `nix build .#checks.x86_64-linux.<name>`). None builds rclone: the module check mounts a stub.
{ pkgs, lib, nixpkgs, self }:
let
  src = ../modules/rclone-volumes;

  # a host with one crypt volume and one LXC container, evaluated only; rclone is a stub so the start script builds in a second
  host = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      self.nixosModules.rclone-volumes
      {
        boot.isContainer = true;
        system.stateVersion = "26.05";
        services.rcloneVolumes.media = {
          path = "/media-volume";
          package = pkgs.writeShellScriptBin "rclone" "exit 0";
          remote = { provider = "Mega"; endpoint = "https://s3.example.invalid"; region = "eu"; bucket = "media"; };
          crypt = { };
          secrets = { accessKeyId = "cat /run/k/id"; secretAccessKey = "cat /run/k/secret"; cryptPassword = "cat /run/k/pw"; cryptSalt = "cat /run/k/salt"; };
          cacheDir = "/cache/media";
          settings = { cacheMaxSize = "128G"; cacheMaxAge = "168h"; cacheMinFreeSpace = "24G"; writeBack = "10s"; transfers = 4; chunkSize = "64M"; uploadConcurrency = 4; readAhead = "256M"; bufferSize = "64M"; };
          uid = 1000;
          gid = 100;
          before = [ "lxc-desk.service" ];
          metrics.port = 9573;
          lxcPassThrough.desk = { lxcPath = "/var/lib/lxc"; unit = "lxc-desk.service"; };
        };
      }
    ];
  };
  svc = host.config.systemd.services;
  expect = cond: msg: if cond then null else throw "rclone-volumes check: ${msg}";
  facts = [
    (expect (svc ? rclone-media && svc ? rclone-media-metrics && svc ? rclone-media-desk) "the three units")
    (expect (svc.rclone-media.unitConfig.AssertPathIsMountPoint == "/cache/media") "the cache must be a mount point")
    (expect (lib.sort lib.lessThan svc.rclone-media.unitConfig.Upholds == [ "rclone-media-desk.service" "rclone-media-metrics.service" ]) "the mount upholds the writer and the attach")
    (expect (!svc.rclone-media.restartIfChanged) "a switch never restarts the mount")
    (expect (svc.rclone-media.before == [ "lxc-desk.service" ]) "ordered before its consumers")
    (expect (svc.rclone-media-desk.wantedBy == [ "lxc-desk.service" ] && svc.rclone-media-desk.bindsTo == [ "rclone-media.service" ]) "the attach follows the container and the mount")
    (expect (lib.elem "d /media-volume 0755 root root -" host.config.systemd.tmpfiles.rules) "the mount point")
  ];
in
{
  rclone-volumes-module = pkgs.runCommand "rclone-volumes-module" { script = svc.rclone-media.serviceConfig.ExecStart; facts = builtins.toJSON facts; } ''
    f=$script
    for want in 'exec rclone mount MEDIA: /media-volume' '--vfs-cache-mode full' '--vfs-cache-max-size 128G' '--vfs-cache-max-age 168h' \
                '--vfs-cache-min-free-space 24G' '--vfs-write-back 10s' '--transfers 4' '--s3-chunk-size 64M' '--s3-upload-concurrency 4' \
                '--vfs-read-ahead 256M' '--buffer-size 64M' '--allow-other' '--uid 1000 --gid 100 --umask 007' '--metrics-addr 127.0.0.1:9573' \
                'RCLONE_CONFIG_MEDIA_REMOTE=MEDIAS3:media' 'RCLONE_CONFIG_MEDIAS3_PROVIDER=Mega' 'RCLONE_CONFIG_MEDIA_FILENAME_ENCRYPTION=standard' \
                'RCLONE_CONFIG_MEDIA_DIRECTORY_NAME_ENCRYPTION=true' 'rclone obscure -'; do
      grep -qF -- "$want" "$f" || { echo "missing in the start script: $want" >&2; exit 1; }
    done
    # no secret value or command output ever on rclone's command line
    if grep -q 'exec rclone mount.*\$' "$f"; then echo "a variable on rclone's command line" >&2; exit 1; fi
    ${pkgs.bash}/bin/bash -n "$f"
    touch $out
  '';

  rclone-version = let r = self.packages.x86_64-linux.rclone; in
    assert lib.versionAtLeast r.version "1.76.0";
    pkgs.runCommand "rclone-version" { } "echo ${r.version} > $out";

  rclone-volume-metrics = pkgs.runCommand "rclone-volume-metrics" { nativeBuildInputs = [ pkgs.jq pkgs.gawk pkgs.coreutils ]; } ''
    cp ${src}/metrics.sh ${src}/metrics.test.sh .
    bash ./metrics.test.sh
    touch $out
  '';

  # attach.py against two generations of a mount, in an unprivileged user + mount namespace inside the build sandbox
  rclone-volume-attach = pkgs.runCommand "rclone-volume-attach" { nativeBuildInputs = [ pkgs.util-linux pkgs.python3 pkgs.coreutils pkgs.gnused pkgs.procps ]; } ''
    cp ${src}/attach.py ${src}/attach.test.sh .
    bash ./attach.test.sh
    touch $out
  '';
}
