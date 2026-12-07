{
  description = "nixs3-corbet-ch: Nix deployment of S3 (nixstorage family)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # PLACEHOLDER: the cswd collection supplies the patches; pin a commit once cswd carries patches/.
    cswd = {
      url = "git+https://git.corbet.ch/corbet-infra/cswd.git";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, cswd }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
    in
    {
      packages.${system}.seaweedfs-cw = pkgs.callPackage ./pkgs/seaweedfs-cw { inherit cswd; };
    };
}
