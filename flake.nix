{
  description = "NixOS machines that install themselves on Proxmox";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    impermanence = {
      url = "github:nix-community/impermanence";
      inputs.nixpkgs.follows = "nixpkgs";
      # Only its home-manager module uses this; the NixOS module here does not.
      inputs.home-manager.follows = "";
    };
  };

  outputs =
    {
      nixpkgs,
      disko,
      impermanence,
      ...
    }:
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
            impermanence.nixosModules.impermanence
            ./modules/erase-your-darlings.nix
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
