{
  description = "nixs3-corbet-ch: Nix deployment of S3 (nixstorage family)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # The cswd collection supplies the two SeaweedFS patches (patches/); flake.lock pins the commit that carries them.
    cswd = {
      url = "git+https://git.corbet.ch/corbet-infra/cswd.git";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, cswd }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      lib = nixpkgs.lib;
    in
    {
      packages.${system} = {
        seaweedfs-cw = pkgs.callPackage ./pkgs/seaweedfs-cw { inherit cswd; };
        # the outcome check of an S3 gateway (verify-s3) and the SeaweedFS roll gate: the released binary of the cswd repository
        swfs-tool = pkgs.callPackage ./pkgs/swfs-tool { };
        # rclone >= 1.76.0 (nixpkgs' own once it ships that), the floor of the rclone volumes
        rclone = pkgs.callPackage ./pkgs/rclone { };
      };

      # S3 buckets (optionally rclone crypt) mounted as permanent read-write volumes: modules/rclone-volumes/default.nix
      nixosModules.rclone-volumes = ./modules/rclone-volumes;
      # the same file for a distro host managed by system-manager (it needs nothing NixOS-only; see the module's header)
      systemManagerModules.rclone-volumes = ./modules/rclone-volumes;

      checks.${system} = import ./checks { inherit pkgs lib nixpkgs self; };
    };
}
