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
    (expect (svc.rclone-media.serviceConfig.SuccessExitStatus == [ 143 ]) "a stop (rclone exits 143 on SIGTERM) ends clean")
    (expect (svc.rclone-media.before == [ "lxc-desk.service" ]) "ordered before its consumers")
    (expect (svc.rclone-media-desk.wantedBy == [ "lxc-desk.service" ] && svc.rclone-media-desk.bindsTo == [ "rclone-media.service" ]) "the attach follows the container and the mount")
    (expect (lib.elem "d /media-volume 0755 root root -" host.config.systemd.tmpfiles.rules) "the mount point")
  ];
in
{
  rclone-volumes-module = pkgs.runCommand "rclone-volumes-module" { script = svc.rclone-media.serviceConfig.ExecStart; facts = builtins.toJSON facts; } ''
    f=$script
    for want in 'exec rclone mount media: /media-volume' '--vfs-cache-mode full' '--vfs-cache-max-size 128G' '--vfs-cache-max-age 168h' \
                '--vfs-cache-min-free-space 24G' '--vfs-write-back 10s' '--transfers 4' '--s3-chunk-size 64M' '--s3-upload-concurrency 4' \
                '--vfs-read-ahead 256M' '--buffer-size 64M' '--allow-other' '--uid 1000 --gid 100 --umask 007' '--metrics-addr 127.0.0.1:9573' \
                'export RCLONE_CONFIG="$conf"' 'rclone obscure -'; do
      grep -qF -- "$want" "$f" || { echo "missing in the start script: $want" >&2; exit 1; }
    done
    # no secret value or command output ever on rclone's command line
    if grep -q 'exec rclone mount.*\$' "$f"; then echo "a variable on rclone's command line" >&2; exit 1; fi
    # no remote from the environment (it would rename the remote, and so the VFS cache, at every start)
    if grep -q 'RCLONE_CONFIG_[A-Z0-9]*_' "$f"; then echo "a remote set from RCLONE_CONFIG_<NAME>_* variables" >&2; exit 1; fi
    ${pkgs.bash}/bin/bash -n "$f"
    touch $out
  '';

  # The start script, run for real twice (a stub stands in for `rclone mount` only and records what it was given), must give rclone a
  # configuration file with the lower-case remotes and no remote in the environment; served with REAL rclone from both files (two starts,
  # each with a freshly obscured password), the volume must use ONE cache directory named after the remote: cacheDir/vfsMeta/media.
  rclone-volume-cache-name =
    let
      rclone = pkgs.rclone;
      stub = pkgs.writeShellScriptBin "rclone" ''
        if [ "$1" = mount ]; then
          cp "$RCLONE_CONFIG" "$OUT_CONF"; stat -c %a "$RCLONE_CONFIG" > "$OUT_CONF.mode"; printf '%s\n' "$@" > "$OUT_ARGS"; env > "$OUT_ENV"; exit 0
        fi
        exec ${rclone}/bin/rclone "$@"
      '';
      h = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          self.nixosModules.rclone-volumes
          {
            boot.isContainer = true;
            system.stateVersion = "26.05";
            services.rcloneVolumes.media = {
              path = "/media-volume";
              package = stub;
              remote = { endpoint = "http://127.0.0.1:18095"; bucket = "media"; };
              crypt = { };
              secrets = { accessKeyId = "echo exampleaccesskey"; secretAccessKey = "echo examplesecretkey0123456789"; cryptPassword = "echo pw"; cryptSalt = "echo salt"; };
              cacheDir = "/cache/media";
              uid = 1000;
              gid = 100;
              metrics.enable = false;
            };
          }
        ];
      };
    in
    pkgs.runCommand "rclone-volume-cache-name" { nativeBuildInputs = [ rclone pkgs.coreutils pkgs.gnugrep pkgs.curl ]; script = h.config.systemd.services.rclone-media.serviceConfig.ExecStart; } ''
      export HOME=$PWD
      fail() { echo "FAIL - $*" >&2; exit 1; }
      # two starts of the mount's start script, as systemd runs them (only the RuntimeDirectory and the stub's outputs in the environment)
      for i in 1 2; do
        mkdir run$i
        env -i RUNTIME_DIRECTORY=$PWD/run$i OUT_CONF=$PWD/conf$i OUT_ARGS=$PWD/args$i OUT_ENV=$PWD/env$i ${pkgs.bash}/bin/bash "$script" 2> err$i || { cat err$i >&2; fail "start $i failed"; }
        # no HOME (as in a system unit): every rclone call must still have a configuration named, so nothing is logged as an error
        ! grep -q ERROR err$i || { cat err$i >&2; fail "start $i logged an rclone ERROR"; }
        [ "$(cat conf$i.mode)" = 600 ] || fail "the configuration file is not 0600"
        grep -qx '\[media\]' conf$i && grep -qx '\[medias3\]' conf$i && grep -qx 'remote = medias3:media' conf$i || { cat conf$i >&2; fail "the remotes are not media and medias3"; }
        grep -qx 'media:' args$i && grep -qx /media-volume args$i || { cat args$i >&2; fail "the mount is not of media:"; }
        ! grep -q '^RCLONE_CONFIG_' env$i || fail "a remote reached rclone through the environment"
      done
      cmp -s conf1 conf2 && fail "the two starts wrote the same obscured password (no fresh nonce?)"

      # a crypt bucket on loopback S3, read through each start's configuration with a VFS cache
      mkdir -p plain served/media cache
      echo hello > plain/a.txt
      printf '[seed]\ntype = crypt\nremote = %s/served/media\npassword = %s\npassword2 = %s\n' "$PWD" "$(printf 'pw\n' | rclone obscure -)" "$(printf 'salt\n' | rclone obscure -)" > seed.conf
      rclone --config seed.conf copy plain seed: -q
      rclone serve s3 --config /dev/null --auth-key exampleaccesskey,examplesecretkey0123456789 --addr 127.0.0.1:18095 served > s3.log 2>&1 &
      s3=$!
      for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/18095) 2>/dev/null && break; sleep 0.1; done
      for i in 1 2; do
        rclone --config conf$i serve http media: --addr 127.0.0.1:18096 --vfs-cache-mode full --cache-dir $PWD/cache > http$i.log 2>&1 &
        p=$!
        for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/18096) 2>/dev/null && break; sleep 0.1; done
        [ "$(curl -fsS http://127.0.0.1:18096/a.txt)" = hello ] || { cat http$i.log >&2; fail "start $i does not read the volume"; }
        kill $p; wait $p 2>/dev/null || true
      done
      kill $s3 2>/dev/null || true
      [ "$(ls cache/vfsMeta)" = media ] && [ "$(ls cache/vfs)" = media ] || { ls -la cache/vfsMeta cache/vfs >&2; fail "the cache directory is not media, the same at both starts"; }
      echo "ok   - two starts, one cache directory: cacheDir/vfs/media and cacheDir/vfsMeta/media"
      touch $out
    '';

  # The module on a host that is NOT NixOS (system-manager on a distro): evaluated with only the options such a plane has (assertions, systemd.services,
  # systemd.tmpfiles.rules) and NO systemd.package, no users, no security.wrappers. A distro host's rclone is its own (`package` a wrapper), its
  # fusermount3 is in /usr/bin (extraPath), its journalctl is its own, and its start may wait for the network without a timeout.
  rclone-volumes-distro-host =
    let
      journalctlWrapper = pkgs.writeShellScriptBin "journalctl" ''exec /usr/bin/journalctl "$@"'';
      neutral = lib.evalModules {
        modules = [
          ../modules/rclone-volumes
          ({ lib, ... }: {
            options.assertions = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
            options.systemd.services = lib.mkOption { type = lib.types.attrsOf lib.types.unspecified; default = { }; };
            options.systemd.tmpfiles.rules = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
            config._module.args.pkgs = pkgs;
            config.services.rcloneVolumes.studio = {
              path = "/studio";
              package = pkgs.writeShellScriptBin "rclone" ''exec /usr/bin/rclone "$@"'';
              extraPath = [ "/usr/bin" ];
              startTimeout = "infinity";
              remote = { provider = "Mega"; endpoint = "https://s3.example.invalid"; region = "eu"; bucket = "studio"; };
              crypt = { };
              secrets = { accessKeyId = "cat /run/k/id"; secretAccessKey = "cat /run/k/secret"; cryptPassword = "cat /run/k/pw"; cryptSalt = "cat /run/k/salt"; };
              cacheDir = "/caches/rclone/studio";
              uid = 1000;
              gid = 100;
              metrics = { port = 9573; journalctl = journalctlWrapper; };
            };
          })
        ];
      };
      svc = neutral.config.systemd.services;
      failed = lib.filter (a: !a.assertion) neutral.config.assertions;
      facts = builtins.toJSON [
        (expect (failed == [ ]) "the module's own assertions hold")
        (expect (svc.rclone-studio.serviceConfig.TimeoutStartSec == "infinity") "startTimeout reaches the unit")
        (expect (svc.rclone-studio.serviceConfig.Type == "notify" && !svc.rclone-studio.restartIfChanged) "the mount is notify and never restarted by a switch")
        (expect (svc ? rclone-studio-metrics && !(svc ? rclone-studio-example-container)) "the metrics writer, and no attach without a container")
        (expect (lib.hasInfix "rclone-studio-metrics follow studio rclone-studio.service" svc.rclone-studio-metrics.serviceConfig.ExecStart) "the metrics writer follows the mount's journal")
      ];
    in
    pkgs.runCommand "rclone-volumes-distro-host" { script = svc.rclone-studio.serviceConfig.ExecStart; metrics = svc.rclone-studio-metrics.serviceConfig.ExecStart; inherit facts; } ''
      # the PATH line: the store paths first, the distro's directory last (fusermount3 is setuid in /usr/bin only)
      grep -E '^export PATH=.*:/usr/bin$' "$script" > /dev/null || { grep -n 'export PATH' "$script" >&2; echo "PATH does not end in /usr/bin" >&2; exit 1; }
      grep -qF 'exec rclone mount studio: /studio' "$script" || { echo "not mounting studio: at /studio" >&2; exit 1; }
      # the metrics writer finds the host's journalctl through its PATH
      grep -qF '${journalctlWrapper}/bin' "$(grep -o '/nix/store/[^ "]*' <<<"$metrics" | head -1)" || { echo "the metrics writer does not use the host's journalctl" >&2; exit 1; }
      ${pkgs.bash}/bin/bash -n "$script"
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
