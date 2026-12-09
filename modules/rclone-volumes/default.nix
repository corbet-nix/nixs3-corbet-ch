# nixosModules.rclone-volumes: an S3 bucket (optionally behind an rclone crypt layer) mounted at a path of the host as a permanent read-write
# volume, with a persistent VFS cache, its upload queue as node_exporter textfile series, and its mount handed to running LXC containers.
#
# TWO PLANES, ONE FILE: nixosModules.rclone-volumes (NixOS) and systemManagerModules.rclone-volumes (a distro host managed by system-manager, e.g. a
# laptop on Arch). Nothing here is NixOS-only: the units are plain systemd.services, the start script reads its tools from store paths. On a distro host
# `package` can be a wrapper around the distro's own rclone, `extraPath` adds the directory of the setuid fusermount3, `metrics.journalctl` names the
# host's journalctl and `startTimeout` is raised for a host that may boot without the network.
#
# Per volume <name> (services.rcloneVolumes.<name>):
#   rclone-<name>.service           `rclone mount` (Type=notify: active once the mount is up), at boot, never on demand. A switch never restarts it
#                                   (restartIfChanged = false: a restart would cut a running write and restart every upload from byte 0); a new
#                                   definition applies at the next start. Restart=on-failure: what was not uploaded is uploaded then (rclone keeps
#                                   dirty files in its cache across restarts). Ordered before `before` (the consumers); no wait for network-online:
#                                   the mount comes up without the remote, and rclone retries what fails while the network is not there.
#   rclone-<name>-metrics.service   metrics.sh: the upload queue and the cache as textfile series, refreshed on the mount's own journal lines (events,
#                                   no timer); bound to the mount and upheld by it                                          (metrics.enable)
#   rclone-<name>-<container>.service  attach.py: a running LXC container always holds the host's CURRENT mount: after every start of the mount
#                                   and of the container; a oneshot bound to the mount and upheld by it                    (lxcPassThrough)
#
# SECRETS: the module stores none and reads no secret store itself. `secrets.*` are shell commands that print one value on stdout (a sops
# --extract, a credential file, a vault read); they run inside the mount's start script, and the values go into rclone's configuration file in
# the unit's RuntimeDirectory (/run/rclone-<name>/rclone.conf: tmpfs, directory 0700 and file 0600 root, removed by systemd when the unit stops),
# never into the store, argv, the environment or the journal. The crypt password and salt are taken PLAIN and obscured at every start with
# `rclone obscure -` from stdin: rclone's obscuring is reversible and no protection, so nothing obscured needs to be stored anywhere.
# REMOTE NAMES: <name> lower case (letters and digits) is the mounted remote, <name>s3 the s3 remote below a crypt layer. They come from the file,
# not from RCLONE_CONFIG_<NAME>_* variables: rclone treats a remote set from the environment as overridden and appends a hash of its settings to
# its name, and the VFS cache directory is named after that name. With the crypt password obscured afresh at every start, that name, and so the
# cache directory, changed at every start (up to nixs3 42230bb).
#
# THE CACHE: `cacheDir` holds the only copy of a file until it is uploaded, in cacheDir/vfs/<remote> and cacheDir/vfsMeta/<remote> (<remote> the
# mounted remote's name above, the same at every start). With requireCacheMountPoint (default) the mount refuses to start while
# cacheDir is not a mount point of its own (AssertPathIsMountPoint), so a missing dataset never puts that copy into its parent. Plaintext lives there
# when crypt is on (crypt decrypts above the cache): put it on an encrypted disk.
#
# OWNERSHIP: FUSE over S3 has no per-file owners: every file shows as uid/gid with the mode the umask leaves (default 007: 0660, directories
# 0770). --allow-other lets other users and the host's containers in (as root the mount needs no user_allow_other); --default-permissions makes
# the kernel check those modes.
{ config, lib, pkgs, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.services.rcloneVolumes;
  esc = lib.escapeShellArg;
  # rclone remote names: the volume's letters and digits, lower case (our names are lower case; rclone's own environment form
  # RCLONE_CONFIG_<NAME>_* is upper case by rclone's convention, and this module does not use it)
  alnumLower = s: lib.toLower (lib.concatStrings (lib.filter (c: builtins.match "[A-Za-z0-9]" c != null) (lib.stringToCharacters s)));
  defaultRclone = pkgs.callPackage ../../pkgs/rclone { };
  # NixOS has config.systemd.package; system-manager has none (the host's own systemd runs there)
  systemdPackage = lib.attrByPath [ "systemd" "package" ] pkgs.systemd config;

  containerOpts = { name, ... }: {
    options = {
      container = mkOption { type = types.str; default = name; description = "The LXC container name (lxc-info -n)."; };
      lxcPath = mkOption { type = types.str; description = "The container's lxcpath (lxc-info -P)."; };
      unit = mkOption { type = types.str; description = "The unit that starts the container: the attach runs after each of its starts."; };
      target = mkOption { type = types.nullOr types.str; default = null; description = "The path inside the container; null = the volume's path."; };
    };
  };

  volumeOpts = { name, ... }: {
    options = {
      enable = mkOption { type = types.bool; default = true; description = "Mount this volume."; };
      path = mkOption { type = types.str; description = "The mount point (a plain directory, made by tmpfiles)."; };
      package = mkOption { type = types.package; default = defaultRclone; defaultText = "nixs3's rclone (>= 1.76.0)"; description = "rclone."; };
      remote = {
        provider = mkOption { type = types.str; default = "Other"; description = "rclone's s3 provider (Mega, Cloudflare, AWS, Other, ...)."; };
        endpoint = mkOption { type = types.nullOr types.str; default = null; description = "S3 endpoint URL; null = none (or one set by extraConfig)."; };
        region = mkOption { type = types.nullOr types.str; default = null; description = "S3 region; null = none."; };
        bucket = mkOption { type = types.str; description = "The bucket (optionally bucket/prefix)."; };
        extraConfig = mkOption { type = types.attrsOf types.str; default = { }; description = "More s3 remote options as rclone config keys (e.g. { list_version = \"2\"; })."; };
        noOverwrite = mkOption {
          type = types.bool;
          default = false;
          description = ''
            The s3 remote's `no_overwrite`: every NEW object is written with `If-None-Match: *`, so the store refuses (412) to replace an object that already has the name.
            Several hosts that mount one bucket, each with its own cache and its own, possibly stale, listing, can then never replace each other's new file by writing the
            same name: the later upload is refused, stays in its host's cache and is retried until its name is changed. An update of an object the mount knows to exist and a
            server-side copy (a rename) do not carry the header, so an intended overwrite still works. Needs the rclone of this flake (`package` with
            `supportsNoOverwrite`) and a store that supports conditional writes; rclone's own `--header-upload` is no substitute (it is process-wide and refuses
            every intended overwrite too).
          '';
        };
      };
      crypt = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            filenameEncryption = mkOption { type = types.enum [ "standard" "obfuscate" "off" ]; default = "standard"; description = "rclone crypt filename_encryption."; };
            directoryNameEncryption = mkOption { type = types.bool; default = true; description = "rclone crypt directory_name_encryption."; };
          };
        });
        default = null;
        description = "An rclone crypt layer over the bucket (one encrypted object per file); null = the bucket's objects as they are.";
      };
      secrets = {
        accessKeyId = mkOption { type = types.str; description = "Shell command printing the S3 access key id."; };
        secretAccessKey = mkOption { type = types.str; description = "Shell command printing the S3 secret access key."; };
        cryptPassword = mkOption { type = types.nullOr types.str; default = null; description = "Shell command printing the crypt password (plain)."; };
        cryptSalt = mkOption { type = types.nullOr types.str; default = null; description = "Shell command printing the crypt salt, rclone's password2 (plain)."; };
        path = mkOption { type = types.listOf types.package; default = [ ]; description = "Packages the commands need (e.g. sops)."; };
        environment = mkOption { type = types.attrsOf types.str; default = { }; description = "Environment of the commands (e.g. SOPS_AGE_KEY_FILE)."; };
        requiresMountsFor = mkOption { type = types.listOf types.str; default = [ ]; description = "Paths the commands read."; };
      };
      cacheDir = mkOption { type = types.str; description = "--cache-dir: persistent, one per volume (two rclone processes on one cache corrupt it)."; };
      requireCacheMountPoint = mkOption { type = types.bool; default = true; description = "Refuse to start unless cacheDir is a mount point of its own."; };
      settings = {
        cacheMaxSize = mkOption { type = types.nullOr types.str; default = null; description = "--vfs-cache-max-size (clean data only; dirty data is never evicted)."; };
        cacheMaxAge = mkOption { type = types.nullOr types.str; default = null; description = "--vfs-cache-max-age (rclone's default is 1h)."; };
        cacheMinFreeSpace = mkOption { type = types.nullOr types.str; default = null; description = "--vfs-cache-min-free-space."; };
        writeBack = mkOption { type = types.nullOr types.str; default = null; description = "--vfs-write-back."; };
        transfers = mkOption { type = types.nullOr types.ints.positive; default = null; description = "--transfers."; };
        chunkSize = mkOption { type = types.nullOr types.str; default = null; description = "--s3-chunk-size."; };
        uploadConcurrency = mkOption { type = types.nullOr types.ints.positive; default = null; description = "--s3-upload-concurrency."; };
        readAhead = mkOption { type = types.nullOr types.str; default = null; description = "--vfs-read-ahead."; };
        bufferSize = mkOption { type = types.nullOr types.str; default = null; description = "--buffer-size."; };
      };
      uid = mkOption { type = types.int; description = "Owner of every file."; };
      gid = mkOption { type = types.int; description = "Group of every file."; };
      umask = mkOption { type = types.str; default = "007"; description = "--umask."; };
      extraArgs = mkOption { type = types.listOf types.str; default = [ ]; description = "More rclone mount flags."; };
      extraPath = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "/usr/bin" ];
        description = "Directories appended to the start script's PATH, after the store paths (on a distro host: /usr/bin, where the setuid fusermount3 lives).";
      };
      startTimeout = mkOption {
        type = types.str;
        default = "2min";
        example = "infinity";
        description = ''
          TimeoutStartSec of the mount. rclone's start re-queues every file the cache holds that was not uploaded yet, and looks each one up at the remote first
          (vfs/vfscache/item.go reload): on a host that may boot without a working network (a laptop) that wait has no bound of its own, and a start killed at
          the timeout would begin it again. The mount is a wanted unit, not ordered before anything, so a long start delays no boot target.
        '';
      };
      before = mkOption { type = types.listOf types.str; default = [ ]; description = "Units ordered after the mount (its consumers)."; };
      metrics = {
        enable = mkOption { type = types.bool; default = true; description = "rclone's /metrics on loopback and the textfile series of the upload queue."; };
        port = mkOption { type = types.port; description = "Loopback port of rclone's --metrics-addr."; };
        textfileDir = mkOption { type = types.str; default = "/var/lib/node-exporter-textfile"; description = "node_exporter's textfile collector directory."; };
        journalctl = mkOption { type = types.str; default = "${systemdPackage}/bin/journalctl"; defaultText = "the host's systemd package"; description = "The journalctl that follows the mount's journal (a distro host names its own, e.g. /usr/bin/journalctl: it reads that host's journal files)."; };
      };
      lxcPassThrough = mkOption { type = types.attrsOf (types.submodule containerOpts); default = { }; description = "Running LXC containers that get the current mount after every start of it and of them (their own mount entry, rbind of the path, covers their start)."; };
    };
  };

  render = name: v:
    let
      unit = "rclone-${name}";
      base = "${alnumLower name}s3"; # the s3 remote
      top = if v.crypt == null then base else alnumLower name; # the mounted remote; the VFS cache's directory below cacheDir/vfs and cacheDir/vfsMeta
      rcSocket = "/run/${unit}/rc.sock";
      metricsAddr = "127.0.0.1:${toString v.metrics.port}";
      textfile = "${v.metrics.textfileDir}/${unit}.prom";
      s = v.settings;
      opt = flag: val: lib.optional (val != null) "${flag} ${toString val}";
      flags = [ "--allow-other" "--default-permissions" "--uid ${toString v.uid}" "--gid ${toString v.gid}" "--umask ${v.umask}" "--cache-dir ${v.cacheDir}" "--vfs-cache-mode full" ]
        ++ opt "--vfs-cache-max-size" s.cacheMaxSize ++ opt "--vfs-cache-max-age" s.cacheMaxAge ++ opt "--vfs-cache-min-free-space" s.cacheMinFreeSpace
        ++ opt "--vfs-write-back" s.writeBack ++ opt "--transfers" s.transfers ++ opt "--s3-chunk-size" s.chunkSize
        ++ opt "--s3-upload-concurrency" s.uploadConcurrency ++ opt "--vfs-read-ahead" s.readAhead ++ opt "--buffer-size" s.bufferSize
        # a key limited to one bucket cannot HEAD or create it
        ++ [ "--s3-no-check-bucket" ]
        # the remote control on a root-only unix socket (vfs/stats, vfs/queue; vfs/forget, vfs/refresh by hand)
        ++ [ "--rc" "--rc-addr unix://${rcSocket}" "--rc-no-auth" ]
        ++ lib.optionals v.metrics.enable [ "--metrics-addr ${metricsAddr}" ]
        # INFO: a line per queued, uploaded or failed file and the cache cleaner's line every minute (the metrics refresh on them)
        ++ [ "--log-level INFO" ] ++ v.extraArgs;
      value = var: cmd: what: ''
        ${var}=$( ${cmd} ) && [ -n "''$${var}" ] || fail "no ${what} (the secrets command failed or printed nothing)"
        case "''$${var}" in *$'\n'* | *$'\r'*) fail "the ${what} holds more than one line" ;; esac
      '';
      script = pkgs.writeShellScript unit ''
        set -uo pipefail
        export PATH=${lib.makeBinPath ([ v.package pkgs.coreutils ] ++ v.secrets.path)}${lib.concatMapStrings (d: ":${d}") v.extraPath}
        # a configuration is named for every rclone call: without one (no RCLONE_CONFIG, no --config) rclone searches a home directory, logs
        # three ERROR lines when the unit has none, and would default to a file in the working directory. `rclone obscure` reads none.
        export RCLONE_CONFIG=/dev/null
        ${lib.concatStrings (lib.mapAttrsToList (k: x: "export ${k}=${esc x}\n") v.secrets.environment)}
        fail() { echo "${unit}: ${v.path} NOT mounted: $*" >&2; exit 1; }

        # The remotes go into a configuration file of this run (the RuntimeDirectory: tmpfs, 0700, removed when the unit stops), NOT
        # into the environment: rclone counts a remote's settings from RCLONE_CONFIG_<NAME>_* as overrides and appends a hash of them
        # to the remote's name ("${top}{xxxxx}"). The VFS cache is named after that name, and with the crypt password obscured afresh at
        # every start the cache directory changed at every start: the previous cache, with any file not yet uploaded, was left behind.
        # From the file the name is plain, so the cache is ${v.cacheDir}/vfs/${top} and .../vfsMeta/${top}, the same at every start.
        conf="$RUNTIME_DIRECTORY/rclone.conf"
        umask 077
        ${value "access_key_id" v.secrets.accessKeyId "access key id"}
        ${value "secret_access_key" v.secrets.secretAccessKey "secret access key"}
        ${lib.optionalString (v.crypt != null) ''
        # plain in, obscured for rclone here (stdin; printf is a shell builtin)
        ${value "plain" v.secrets.cryptPassword "crypt password"}
        crypt_password=$(printf '%s\n' "$plain" | rclone obscure -) && [ -n "$crypt_password" ] || fail "rclone obscure failed"
        ${value "plain" v.secrets.cryptSalt "crypt salt"}
        crypt_salt=$(printf '%s\n' "$plain" | rclone obscure -) && [ -n "$crypt_salt" ] || fail "rclone obscure failed"
        unset plain
        ''}
        {
          printf '[%s]\ntype = s3\nprovider = %s\n' ${base} ${esc v.remote.provider}
          ${lib.optionalString (v.remote.endpoint != null) "printf 'endpoint = %s\\n' ${esc v.remote.endpoint}"}
          ${lib.optionalString (v.remote.region != null) "printf 'region = %s\\n' ${esc v.remote.region}"}
          ${lib.concatStrings (lib.mapAttrsToList (k: x: "printf '%s = %s\\n' ${esc k} ${esc x}\n") v.remote.extraConfig)}
          printf 'access_key_id = %s\nsecret_access_key = %s\n' "$access_key_id" "$secret_access_key"
          ${lib.optionalString v.remote.noOverwrite "printf 'no_overwrite = true\\n'"}
          ${lib.optionalString (v.crypt != null) ''
          printf '\n[%s]\ntype = crypt\nremote = %s\n' ${top} ${esc "${base}:${v.remote.bucket}"}
          printf 'filename_encryption = %s\ndirectory_name_encryption = %s\n' ${v.crypt.filenameEncryption} ${lib.boolToString v.crypt.directoryNameEncryption}
          printf 'password = %s\npassword2 = %s\n' "$crypt_password" "$crypt_salt"
          ''}
        } > "$conf" || fail "cannot write the rclone configuration"
        unset access_key_id secret_access_key ${lib.optionalString (v.crypt != null) "crypt_password crypt_salt"}
        export RCLONE_CONFIG="$conf"
        exec rclone mount ${esc (if v.crypt == null then "${top}:${v.remote.bucket}" else "${top}:")} ${esc v.path} ${lib.concatStringsSep " " flags}
      '';
      metrics = pkgs.writeShellApplication {
        name = "${unit}-metrics";
        runtimeInputs = [ pkgs.jq pkgs.gawk pkgs.curl pkgs.coreutils ];
        text = ''
          export JOURNALCTL=${esc v.metrics.journalctl}
          exec ${pkgs.bash}/bin/bash ${./metrics.sh} "$@"
        '';
      };
      attach = pkgs.writeShellApplication {
        name = "${unit}-attach";
        runtimeInputs = [ pkgs.lxc pkgs.python3 ];
        text = ''
          # $1 container, $2 lxcpath, $3 target: attach the host's current mount in the container when it runs
          pid=$(lxc-info -n "$1" -P "$2" -p -H 2>/dev/null || true)
          if [ -z "$pid" ] || [ "$pid" = -1 ]; then echo "${unit}: container $1 is not running: its mount entry binds ${v.path} at its next start"; exit 0; fi
          exec python3 -I ${./attach.py} ${esc v.path} "$pid" "$3"
        '';
      };
      attachUnit = c: "${unit}-${c}";
    in
    {
      inherit unit script;
      services = {
        ${unit} = {
          description = "${v.path}: rclone ${lib.optionalString (v.crypt != null) "crypt "}mount of ${v.remote.bucket}";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          inherit (v) before;
          restartIfChanged = false;
          stopIfChanged = false;
          unitConfig = {
            RequiresMountsFor = [ v.cacheDir ] ++ v.secrets.requiresMountsFor;
            Upholds = lib.optional v.metrics.enable "${unit}-metrics.service" ++ map (c: "${attachUnit c}.service") (lib.attrNames v.lxcPassThrough);
          } // lib.optionalAttrs v.requireCacheMountPoint { AssertPathIsMountPoint = v.cacheDir; };
          serviceConfig = {
            Type = "notify";
            ExecStart = script;
            # a stale or half-torn mount (killed rclone) is removed so the next start finds a clean mount point; after a clean stop rclone
            # has unmounted it already, and nothing is done (no error in the journal)
            ExecStopPost = "-${pkgs.writeShellScript "${unit}-unmount" ''
              if ${pkgs.util-linux}/bin/mountpoint -q ${esc v.path}; then exec ${pkgs.fuse3}/bin/fusermount3 -uz ${esc v.path}; fi
            ''}";
            # rclone answers SIGTERM (a stop) by unmounting and exiting with 143 (128 + SIGTERM): that is a clean stop, not a failure
            SuccessExitStatus = [ 143 ];
            Restart = "on-failure";
            RestartSec = "10s";
            RuntimeDirectory = unit;
            RuntimeDirectoryMode = "0700";
            TimeoutStartSec = v.startTimeout;
            # rclone stops its uploads and keeps the dirty files for the next start; it does not drain the queue first
            TimeoutStopSec = "2min";
          };
        };
      } // lib.optionalAttrs v.metrics.enable {
        "${unit}-metrics" = {
          description = "${v.path}: upload queue and cache of the rclone mount as textfile series";
          bindsTo = [ "${unit}.service" ];
          after = [ "${unit}.service" ];
          serviceConfig = {
            ExecStart = "${lib.getExe metrics} follow ${name} ${unit}.service ${rcSocket} ${metricsAddr} ${textfile}";
            ExecStopPost = "${lib.getExe metrics} down ${name} ${textfile}";
            Restart = "on-failure";
            RestartSec = "10s";
            ProtectSystem = "strict";
            ReadWritePaths = [ v.metrics.textfileDir ];
            ProtectHome = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
        };
      } // lib.mapAttrs' (c: x: lib.nameValuePair (attachUnit c) {
        description = "${v.path} in ${c}: attach the host's current mount in the running container";
        bindsTo = [ "${unit}.service" ];
        after = [ "${unit}.service" x.unit ];
        wantedBy = [ x.unit ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${lib.getExe attach} ${esc x.container} ${esc x.lxcPath} ${esc (if x.target == null then v.path else x.target)}";
        };
      }) v.lxcPassThrough;
    };

  enabled = lib.filterAttrs (_: v: v.enable) cfg;
  rendered = lib.mapAttrs render enabled;
in
{
  options.services.rcloneVolumes = mkOption {
    type = types.attrsOf (types.submodule volumeOpts);
    default = { };
    description = "S3 buckets (optionally rclone crypt) mounted as permanent read-write volumes with a persistent VFS cache.";
  };

  config = lib.mkIf (enabled != { }) {
    assertions = lib.mapAttrsToList (n: v: {
      assertion = v.crypt == null || (v.secrets.cryptPassword != null && v.secrets.cryptSalt != null);
      message = "services.rcloneVolumes.${n}: crypt needs secrets.cryptPassword and secrets.cryptSalt";
    }) enabled ++ lib.mapAttrsToList (n: v: {
      assertion = !v.remote.noOverwrite || (v.package.supportsNoOverwrite or false);
      message = "services.rcloneVolumes.${n}: remote.noOverwrite needs this flake's rclone as `package` (an rclone without the s3 option no_overwrite would ignore it, and the volume would be unguarded without a word)";
    }) enabled ++ [{
      assertion = lib.length (lib.unique (lib.mapAttrsToList (_: v: v.cacheDir) enabled)) == lib.length (lib.attrNames enabled);
      message = "services.rcloneVolumes: two volumes share a cacheDir (rclone corrupts a cache two processes use)";
    }];
    systemd.tmpfiles.rules = lib.mapAttrsToList (_: v: "d ${v.path} 0755 root root -") enabled;
    systemd.services = lib.foldl' (a: r: a // r.services) { } (lib.attrValues rendered);
  };
}
