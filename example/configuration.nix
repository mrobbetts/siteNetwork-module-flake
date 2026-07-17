# An example router using networking.siteNetwork.
#
# Topology: a WAN uplink, a LAN trunk carrying four VLANs, and a road-warrior
# WireGuard network. All MAC addresses are locally-administered placeholders;
# the WireGuard peer key is a dummy.
{ ... }:

{
  networking.hostName = "gateway";
  networking.useDHCP = false;

  networking.siteNetwork = {
    enable = true;
    siteName = "home.arpa";
    lanIF = "lan";
    wanIF = "wan";

    networkDefs = {
      # The subnet occupied by network index 0. The vlan with `ip = i`
      # occupies this subnet shifted up by `i` subnets, e.g. `ip = 40`
      # -> 10.83.40.0/24.
      ipSpace = "10.83.0.0/24";

      networks = {
        wan = {
          kind = "eth";
          macAddress = "02:00:00:83:00:01";
          description = "ISP uplink";

          # Services reachable from the internet.
          openTCPPorts = [ "ssh" "https" 22000 ];
          openUDPPorts = [ 51820 ];

          networkdNetworkExtras = {
            networkConfig.DHCP = "ipv4";
          };
        };

        lan = {
          kind = "eth";
          macAddress = "02:00:00:83:00:02";
          description = "LAN trunk";
          vlans = rec {
            infra = {
              kind = "vlan";
              vid = 5;
              ip  = 5;
              description = "Network infrastructure (switches, APs)";
              mayInitiateWith = { inherit iot trusted guest; };
            };

            trusted = {
              kind = "vlan";
              vid = 40;
              ip  = 40;
              description = "Trusted personal devices";
              mayInitiateWith = { inherit infra iot; };
              staticDHCPEntries = [
                { mac = "02:00:00:83:40:10"; ip = "10.83.40.10"; }
              ];
            };

            iot = {
              kind = "vlan";
              vid = 30;
              ip  = 30;
              description = "IoT devices; may not initiate with anything";
              mayInitiateWith = { };
              staticARPEntries = [
                { mac = "02:00:00:83:30:07"; ip = "10.83.30.7"; }
              ];
            };

            guest = {
              kind = "vlan";
              vid = 60;
              ip  = 60;
              description = "Guest wifi";
              mayInitiateWith = { };

              # Guests get DHCP/DNS/NTP/ICMP from the router and nothing
              # else (no ssh, no Kea sockets, ...).
              restrictRouterAccess = true;
            };
          };
        };

        roam = {
          kind = "wireguard";
          description = "Road-warrior WireGuard";
          listenPort = 51820;
          privateKeyFile = "/var/lib/wireguard/roam.key";
          address = [ "10.83.99.1/24" ];
          peers = [
            {
              PublicKey = "gEUu2rVXF4B2iOfNBKt1jyLSSTJ3+psryDsFEmQcHhc=";
              AllowedIPs = [ "10.83.99.10/32" ];
            }
          ];
        };
      };
    };
  };

  # Boilerplate so the example evaluates as a complete system.
  fileSystems."/" = { device = "/dev/disk/by-label/nixos"; fsType = "ext4"; };
  boot.loader.grub.enable = false;
  system.stateVersion = "25.11";
}
