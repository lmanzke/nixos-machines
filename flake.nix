{
  description = "NixOS machines that install themselves on Proxmox";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { nixpkgs, disko, ... }:
    let
      system = "x86_64-linux";

      # One entry per machine. The name must equal the Proxmox VM's name: that is how the
      # installer knows which of these to install.
      mkMachine =
        name:
        nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            disko.nixosModules.disko
            ./hosts/common.nix
            ./hosts/${name}
            { networking.hostName = name; }
          ];
        };

      installer = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [ ./installer ];
      };
    in
    {
      nixosConfigurations = {
        autoinstall-test = mkMachine "autoinstall-test";

        inherit installer;
      };

      # nix build .#installer-iso
      packages.${system}.installer-iso = installer.config.system.build.isoImage;

      formatter.${system} = nixpkgs.legacyPackages.${system}.nixfmt-tree;
    };
}
