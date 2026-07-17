{
  description = "A NixOS module for a declarative multi-VLAN home/site router: systemd-networkd, nftables, Kea DHCPv4 (+DDNS) and BIND, generated from a single topology description.";

  # nixpkgs is only needed for the example configuration below; the module
  # itself has no inputs of its own.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";

  outputs = { self, nixpkgs }: {

    nixosModules = {
      siteNetwork = import ./modules/site-network.nix;
      default = self.nixosModules.siteNetwork;
    };

    # IPv4 arithmetic helpers, exposed for reuse. A function expecting
    # nixpkgs' `lib`.
    lib.ip = import ./lib/ip.nix;

    # A complete example router built against the module, exercising the
    # example topology. Useful as documentation, and for smoke-testing:
    #   nix eval .#nixosConfigurations.example.config.networking.nftables.ruleset --raw
    nixosConfigurations.example = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        self.nixosModules.default
        ./example/configuration.nix
      ];
    };
  };
}
