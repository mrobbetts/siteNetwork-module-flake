# site-network

A NixOS module for running a small multi-VLAN site (home/lab) router, generated from a single declarative topology description.

Given one `networkDefs` attrset describing your physical interfaces, VLANs and WireGuard networks, the module produces:

- **systemd-networkd** links, netdevs and networks (interface renaming by MAC, VLAN netdevs, addressing, static ARP neighbors),
- an **nftables** ruleset implementing the inter-VLAN `mayInitiateWith` policy, per-interface open ports (`openTCPPorts` / `openUDPPorts`, chiefly for the WAN uplink), opt-in per-network router hardening (`restrictRouterAccess = true` limits a network to DHCP/DNS/NTP/ICMP on the router plus its declared open ports) and NAT masquerading,
- **Kea DHCPv4** subnets per VLAN, with static reservations and DDNS,
- **BIND** forward zones per VLAN plus a single reverse (`in-addr.arpa`) zone covering the whole site, updated by Kea's DDNS.

## Usage

```nix
{
  inputs.site-network.url = "github:<you>/site-network";

  outputs = { nixpkgs, site-network, ... }: {
    nixosConfigurations.gateway = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        site-network.nixosModules.default
        {
          networking.siteNetwork = {
            enable = true;
            siteName = "home.arpa";
            networkDefs = { /* see example/configuration.nix */ };
          };
        }
      ];
    };
  };
}
```

See [`example/configuration.nix`](example/configuration.nix) for a complete topology. To inspect what the module generates for it:

```console
$ nix eval .#nixosConfigurations.example.config.networking.nftables.ruleset --raw
$ nix eval .#nixosConfigurations.example.config.services.kea.dhcp4.settings --json | jq
$ nix eval .#nixosConfigurations.example.config.systemd.network.networks --json | jq 'keys'
```

## Addressing model

`networkDefs.ipSpace` is the subnet occupied by network index 0 (e.g. `"10.83.0.0/24"`). A network defined with `ip = i` occupies that subnet shifted up by `i` whole subnets, so `ip = 40` means `10.83.40.0/24`. The router takes the first host address (`.1`) on every VLAN. The reverse DNS zone is derived automatically as the smallest octet-aligned `in-addr.arpa` zone enclosing all defined subnets.

Note: the base address of `ipSpace` should be aligned such that the indexed subnets don't carry past an octet boundary above it (a base of `x.y.0.0/24` always is).

## Notes

- The module disables `networking.firewall` and `networking.nat` (nftables replaces both) and enables `networking.useNetworkd`, all via `mkDefault`.
- WireGuard private keys are referenced by path (`privateKeyFile`), never embedded in the store. Keep real MAC addresses, static leases and peer endpoints in a private flake input if you don't want them public.
- `lib.ip` (a function over nixpkgs `lib`) exposes the IPv4 arithmetic helpers, courtesy of [infinisil](https://discourse.nixos.org/t/manipulate-ip-addresses-in-nix-lang/33363/2).
