# networking.siteNetwork: a declarative multi-VLAN router.
#
# From a single site topology description (`networkDefs`), this module
# generates:
#   - systemd-networkd links, netdevs and networks (physical interfaces,
#     VLANs, WireGuard),
#   - an nftables ruleset implementing the inter-VLAN "mayInitiateWith"
#     policy plus WAN input filtering and NAT,
#   - Kea DHCPv4 subnets (with DDNS into local BIND),
#   - BIND forward zones per VLAN and a single reverse zone covering the
#     whole site.
{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.networking.siteNetwork;
  hostname = config.networking.hostName;

  ip = import ../lib/ip.nix lib;

  ethNetworks       = filterAttrs (n: v: v.kind == "eth")       cfg.networkDefs.networks;
  wireguardNetworks = filterAttrs (n: v: v.kind == "wireguard") cfg.networkDefs.networks;

  # All VLANs, gathered from every physical interface's `vlans` attribute.
  allVlans = foldl' mergeAttrs {} (mapAttrsToList (n: v: v.vlans or {}) ethNetworks);

  # The VLANs hanging off the LAN trunk interface. Most per-network machinery
  # (DHCP subnets, DNS zones, firewall policy) is generated from these.
  lanVlans = cfg.networkDefs.networks.${cfg.lanIF}.vlans;

  # The single in-addr.arpa zone covering every generated subnet, derived from
  # ipSpace and the highest network index in use.
  # e.g. ipSpace = "10.83.0.0/24" with indexes up to 60 -> "83.10.in-addr.arpa".
  maxNetworkIndex = foldl' max 0 (mapAttrsToList (n: v: v.ip) lanVlans);
  reverseZoneLabel = ip.reverseZoneNameFor cfg.networkDefs.ipSpace maxNetworkIndex;

  toName = n: v: n;

  # Right-pad `s` with spaces to at least length `n`, always leaving at least
  # one trailing space (so zone-file columns never run together).
  padWithSpacesToLength = n: s:
    if stringLength s >= n then s + " "
    else padWithSpacesToLength n (s + " ");

  # Convert a given network definition into its interface name, taking into
  # account the interface's kind.
  toIfName = n: v:
    if v.kind == "eth"       then n                else
    if v.kind == "wireguard" then "wireguard_${n}" else
    if v.kind == "vlan"      then "vl_${n}"        else
    throw "siteNetwork: unknown interface kind \"${v.kind}\" for network \"${n}\"";

  # Convert a set of network definitions into a list of interface names.
  toIfNameList = networks: mapAttrsToList toIfName networks;

  # The router's ("gateway") address on the subnet of network index `i`.
  routerAddressIn = i: ip.prettyNthAddressIn cfg.networkDefs.ipSpace i 1;

  # The router's addresses on every LAN VLAN.
  vlanRouterAddresses = mapAttrsToList (n: v: routerAddressIn v.ip) lanVlans;

  networkDefToPrettySubnet = n: v: ip.prettySubnet (ip.subnetIn cfg.networkDefs.ipSpace v.ip);
  networkNameToPrettySubnet = networkName: networkDefToPrettySubnet networkName (getAttr networkName lanVlans);

  # Determine whether the network `{fromn, fromv}` is allowed to initiate
  # traffic with the network `n`. (Does `fromv.mayInitiateWith` contain an
  # attribute named `n`?)
  canInitiateTo = n: fromn: fromv: hasAttr n fromv.mayInitiateWith;

  # The names of the networks (within `networks`) which may initiate traffic
  # with the network `n`.
  initiatorListFor = n: networks: attrNames (filterAttrs (canInitiateTo n) networks);

  # Convert a physical interface definition to a systemd-networkd "link".
  physicalToLink = n: v:
    nameValuePair ("09-" + (toIfName n v)) {
      matchConfig.MACAddress = v.macAddress;

      # Needed so that this link definition won't match all the vlans
      # associated with this interface (which all share the same MAC address).
      matchConfig.Type = "!vlan";

      linkConfig.Name = n;
    };

  # Convert a wireguard interface definition to a systemd-networkd "netdev".
  wireguardToNetdev = n: v:
    nameValuePair ("09-" + (toIfName n v)) {
      netdevConfig = {
        Kind = "wireguard";
        Name = toIfName n v;
      };
      wireguardConfig = {
        ListenPort = v.listenPort;
        PrivateKeyFile = v.privateKeyFile;
      };
      wireguardPeers = v.peers;
    };

  # Convert a vlan interface definition to a systemd-networkd "netdev".
  vlanToNetdev = n: v:
    nameValuePair ("09-" + (toIfName n v)) {
      netdevConfig = {
        Name = toIfName n v;
        Kind = "vlan";
      };
      vlanConfig = {
        Id = v.vid;
      };
    };

  staticARPToNeighbor = staticARPEntry: ''
    [Neighbor]
    Address=${staticARPEntry.ip}
    LinkLayerAddress=${staticARPEntry.mac}
  '';

  # Convert a vlan interface definition to a systemd-networkd "network".
  vlanToNetwork = n: v:
    nameValuePair ("11-" + (toIfName n v)) {
      address = [ "${ip.prettySubnet (ip.nthAddressIn cfg.networkDefs.ipSpace v.ip 1)}" ];
      DHCP = "no";
      matchConfig = {
        Name = toIfName n v;
      };
      linkConfig = {
        RequiredForOnline = "yes";
      };
      networkConfig = {
        Domains = [ "${n}.${cfg.siteName}" ];

        # Resolve addresses in this domain/link via localhost. Used when the
        # router wants to look up local addresses managed by BIND/Kea.
        # (Using the VLAN's own router address here instead was racy.)
        DNS = "127.0.0.1";

        Description = v.description;
      };
      extraConfig = concatMapStringsSep "\n" staticARPToNeighbor (v.staticARPEntries or []);
    };

  wireguardToNetwork = n: v:
    nameValuePair ("11-" + (toIfName n v)) {
      matchConfig = {
        Name = toIfName n v;
      };
      address = v.address; # Note, this should be a list of address strings.
    };

  physicalToNetwork = n: v:
    nameValuePair ("10-" + (toIfName n v)) (recursiveUpdate {
      matchConfig = {
        Name = toIfName n v;
      };
      networkConfig = {
        Description = v.description;
      };
      vlan = toIfNameList (v.vlans or {});
    } (v.networkdNetworkExtras or {}));

  # --- DNS zones: declarative bases installed into a mutable home -----------
  # BIND treats a DDNS zone as a live database: it appends a journal beside
  # the master file and dumps the merged zone back into it (shutdown, rndc
  # sync), so the master cannot live in the store. Each zone's declared base
  # is installed into /var/lib/named by bind's preStart, guarded by a pristine
  # stash (.base): only when the DECLARED content changes is the live file
  # replaced and the journal dropped. Dynamic (kea-DDNS) records thus survive
  # restarts and reboots, and zone edits reset them deliberately instead of
  # corrupting the journal ("journal rollforward failed: not exact").
  namedStateDir = "/var/lib/named";

  siteZones =
  let
    # A forward zone for the vlan `{n, v}`.
    forwardZone = n: v:
    let
      router = routerAddressIn v.ip;

      # Declared (static) records for this vlan's zone, rendered one per
      # line. Values follow zone-file semantics: relative to the zone
      # origin unless they end with a dot.
      staticRecords = concatStrings (map (r:
        "${padWithSpacesToLength 14 r.name}IN      ${padWithSpacesToLength 8 r.type}${r.value}\n"
      ) (v.staticRecords or []));
    in
    {
      # Addresses on this subnet may be resolved only by hosts on this
      # network, and hosts on those networks allowed to initiate with us.
      allowQuery = [ "127.0.0.0/24" ] ++ (map networkNameToPrettySubnet ([n] ++ initiatorListFor n lanVlans));
      body = ''
        $TTL 10m   ; 600 secs default TTL: record changes propagate quickly
        $ORIGIN ${n}.${cfg.siteName}.
        @             IN      SOA   ns1.${n}.${cfg.siteName}. hostmaster.${n}.${cfg.siteName}. (
                                2003080801 ; se = serial number
                                12h        ; ref = refresh
                                15m        ; ret = update retry
                                3w         ; ex = expiry
                                5m         ; min = minimum, and negative-answer TTL
                              )
                      IN      NS      ns1.${n}.${cfg.siteName}.
                      IN      A       ${router}
        ns1           IN      A       ${router}
        gateway       IN      A       ${router}
        ${padWithSpacesToLength 14 hostname}IN      A       ${router}
        ${staticRecords}'';
    };

    # A single reverse zone covering the whole site's address space.
    reverseZone = {
      allowQuery = [ "127.0.0.0/24" ];
      body = ''
        $TTL 10m   ; 600 secs default TTL: record changes propagate quickly
        ${reverseZoneLabel}.     IN      SOA   ns1.${cfg.siteName}. hostmaster.${cfg.siteName}. (
                                2003080801 ; se = serial number
                                12h        ; ref = refresh
                                15m        ; ret = update retry
                                3w         ; ex = expiry
                                5m         ; min = minimum, and negative-answer TTL
                              )
                      IN      NS      ns1.${cfg.siteName}.
      '';
    };
  in
    mapAttrs (zname: z: z // { source = pkgs.writeText "${zname}.zone" z.body; })
      (listToAttrs (mapAttrsToList (n: v: nameValuePair "${n}.${cfg.siteName}" (forwardZone n v)) lanVlans)
       // { "${reverseZoneLabel}" = reverseZone; });

in
{

  ###### interface

  options = {
    networking.siteNetwork = {

      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Whether to enable siteNetwork.";
      };

      siteName = mkOption {
        type = types.str;
        default = "lan";
        example = "home.arpa";
        description = "The string to use as the final section of all domains.";
      };

      lanIF = mkOption {
        type = types.str;
        default = "lan";
        description = ''
          The name of the LAN-side (trunk) interface. Must match the name of
          an "eth" entry in `networkDefs.networks` carrying the site's VLANs.
        '';
      };

      wanIF = mkOption {
        type = types.str;
        default = "wan";
        description = "The name of the WAN-side interface.";
      };

      networkDefs = mkOption {
        default = {};
        description = ''
          The desired network topology.

          `ipSpace` is the subnet occupied by network index 0; the network
          with `ip = i` occupies that subnet shifted up by `i` whole subnets
          (so with `ipSpace = "10.83.0.0/24"`, `ip = 40` means 10.83.40.0/24).

          `networks` maps names to interface definitions, keyed by `kind`
          ("eth", "vlan" or "wireguard"). VLANs are defined within the
          `vlans` attribute of the physical interface that carries them.

          Any network may declare `openTCPPorts` / `openUDPPorts` (numbers, or
          service names from /etc/services): traffic to the router on those
          ports is accepted on that interface. This is chiefly useful on the
          WAN interface, since internal networks may reach the router anyway.

          An internal network may additionally set `restrictRouterAccess =
          true`: instead of blanket access to the router, its clients may then
          reach only a baseline of router services (DHCP, DNS, NTP, ICMP
          echo) plus whatever `openTCPPorts` / `openUDPPorts` the network
          declares. Everything else to the router is dropped.

          A VLAN may declare `staticRecords`: a list of
          `{ name; type; value; }` appended to its forward zone as declared
          DNS records — chiefly role names (CNAMEs) that outlive any one
          host. Values follow zone-file semantics: relative to the zone
          origin unless they end with a dot.
        '';
        example = literalExpression ''
          {
            ipSpace = "10.83.0.0/24";

            networks = {
              wan = {
                kind = "eth";
                macAddress = "02:00:00:83:00:01";
                description = "ISP uplink";
                openTCPPorts = [ "ssh" "https" ];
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
                  trusted = {
                    kind = "vlan";
                    vid = 40;
                    ip  = 40;
                    description = "Trusted personal devices";
                    mayInitiateWith = { inherit iot; };
                  };
                  iot = {
                    kind = "vlan";
                    vid = 30;
                    ip  = 30;
                    description = "IoT devices; may not initiate anywhere";
                    mayInitiateWith = { };
                    # Only DHCP/DNS/NTP/ICMP on the router, nothing else:
                    restrictRouterAccess = true;
                  };
                };
              };
            };
          }
        '';
      };
    };
  };

  ###### implementation

  config = mkIf cfg.enable {

    systemd = {
      network = {
        enable = true;
        netdevs = listToAttrs ((mapAttrsToList vlanToNetdev      allVlans)
                            ++ (mapAttrsToList wireguardToNetdev wireguardNetworks));
        networks = listToAttrs ((mapAttrsToList physicalToNetwork  ethNetworks)
                             ++ (mapAttrsToList wireguardToNetwork wireguardNetworks)
                             ++ (mapAttrsToList vlanToNetwork      allVlans));
        links = listToAttrs (mapAttrsToList physicalToLink ethNetworks);
        config = {
          networkConfig = {
            IPv4Forwarding = true; # This replaces the net.ipv4.conf.default.forwarding et al specs.
            SpeedMeter = true;
          };
        };
      };

      # Kea DDNS talks to BIND; make sure BIND is up first.
      services = {
        # systemd creates ${namedStateDir} owned by the unit's user (named)
        # before the sandbox assembles, and makes it writable within it.
        bind.serviceConfig.StateDirectory = "named";

        # Install each zone's declared base into the mutable zone home; see
        # the siteZones comment. Runs before bind starts, as the unit's user.
        bind.preStart = mkAfter ''
          ${concatStrings (mapAttrsToList (zname: z:
          let
            src = z.source;
            dst = "${namedStateDir}/${zname}.zone";
          in ''
            if ! ${pkgs.diffutils}/bin/cmp -s ${src} ${dst}.base 2>/dev/null; then
              echo "siteNetwork: zone ${zname}: declared base changed; installing fresh copy (journal reset)"
              ${pkgs.coreutils}/bin/rm -f ${dst} ${dst}.jnl
              ${pkgs.coreutils}/bin/install -m 0644 ${src} ${dst}
              ${pkgs.coreutils}/bin/install -m 0644 ${src} ${dst}.base
            fi
          '') siteZones)}
        '';

        kea-dhcp4-server.after        = [ "bind.service" ];
        kea-dhcp4-server.requires     = [ "bind.service" ];
        kea-dhcp-ddns-server.after    = [ "bind.service" ];
        kea-dhcp-ddns-server.requires = [ "bind.service" ];
      };
    };

    networking = {
      useNetworkd = mkDefault true;
      firewall.enable = mkDefault false;
      nat.enable = mkDefault false;

      nftables = {
        enable = true;
        ruleset =
        let
          enquote = n: ''"${n}"'';

          wireguardIfNames = toIfNameList wireguardNetworks;

          ifNameSet = names: builtins.concatStringsSep ", " (map enquote names);
          portSet   = ports: builtins.concatStringsSep ", " (map toString ports);

          # Internal networks are either unrestricted (blanket access to the
          # router, the default) or restricted (baseline services + declared
          # open ports only).
          isRestricted = v: v.restrictRouterAccess or false;
          unrestrictedVlanIfNames      = toIfNameList (filterAttrs (n: v: !isRestricted v) allVlans);
          unrestrictedWireguardIfNames = toIfNameList (filterAttrs (n: v: !isRestricted v) wireguardNetworks);
          restrictedNetworks           = filterAttrs (n: v: isRestricted v) (allVlans // wireguardNetworks);

          toRestrictedBaseRules = n: v: ''
            # Baseline router services for restricted network ${n}
            iifname "${toIfName n v}" udp dport { 67, 53, 123 } accept comment "DHCP/DNS/NTP from ${n}"
            iifname "${toIfName n v}" tcp dport { 53 } accept comment "DNS (TCP) from ${n}"
          '';

          # Input-chain accept rules for a network's declared open ports.
          toOpenPortRules = n: v:
            optionalString ((v.openTCPPorts or []) != []) ''
              iifname "${toIfName n v}" tcp dport { ${portSet v.openTCPPorts} } accept comment "Open TCP ports on ${n}"
            ''
            + optionalString ((v.openUDPPorts or []) != []) ''
              iifname "${toIfName n v}" udp dport { ${portSet v.openUDPPorts} } ct state new accept comment "Open UDP ports on ${n}"
            '';

          toInterSubnetFWRule = n: v:
            if v.mayInitiateWith != {} then ''
              # Routing allowances rule for ${n}
              iifname { ${enquote (toIfName n v)} } oifname { ${ifNameSet (mapAttrsToList toIfName v.mayInitiateWith)} } counter accept comment "Allow ${n} to communicate with ${builtins.concatStringsSep ", " (mapAttrsToList toName v.mayInitiateWith)}"
            ''
            else ''
              # No rules for ${n}
            '';
        in ''
          # See https://francis.begyn.be/blog/nixos-home-router
          table ip filter {
            chain output {
              type filter hook output priority 100;
              policy accept;
              counter
            }

            chain input {
              type filter hook input priority 0;
              policy drop;

              # Allow all returning traffic (and drop everything unsolicited
              # that no rule below accepts)
              ct state { established, related } counter accept

              # Allow unrestricted internal networks full access to the router
              iifname { ${ifNameSet ([ "lo" ] ++ unrestrictedVlanIfNames)} } counter accept comment "Allow internal networks to access the router"
              ${optionalString (unrestrictedWireguardIfNames != []) ''
              iifname { ${ifNameSet unrestrictedWireguardIfNames} } counter accept comment "Allow wireguard networks to access the router"
              ''}

              # Restricted internal networks may reach baseline router
              # services only (plus any declared open ports, below).
              ${builtins.concatStringsSep "\n    " (mapAttrsToList toRestrictedBaseRules restrictedNetworks)}

              # icmp
              icmp type echo-request accept

              # Accept traffic on each interface's declared open ports.
              ${builtins.concatStringsSep "\n    " (mapAttrsToList toOpenPortRules (cfg.networkDefs.networks // allVlans))}
            }

            chain forward {
              type filter hook forward priority 0;
              policy drop;

              # Allow all established traffic; including between restricted VLANs.
              ct state { established, related } counter accept comment "Allow all established traffic"

              ${optionalString (wireguardIfNames != []) ''
              iifname { ${ifNameSet wireguardIfNames} } counter accept comment "Forward traffic from the wireguard network"
              oifname { ${ifNameSet wireguardIfNames} } counter accept comment "Forward traffic to the wireguard network"
              ''}

              # Allow trusted inter-subnet routing (note, this includes WAN access)
              ${builtins.concatStringsSep "\n    " (mapAttrsToList toInterSubnetFWRule lanVlans)}

              counter
            }

            # Setup NAT masquerading on the wan interface
            chain postrouting {
              type nat hook postrouting priority 100;
              policy accept;
              oifname "${cfg.wanIF}" masquerade
            }
          }
        '';
      };
    };

    services = {

      kea = {
        dhcp4 = {
          enable = true;
          settings = {

            valid-lifetime = 4000;
            renew-timer = 1000;
            rebind-timer = 2000;

            interfaces-config = {
              # Listen on all of the LAN-side vlan interfaces.
              interfaces = toIfNameList lanVlans;
            };

            dhcp-ddns = {
              enable-updates = true;
              server-ip = "127.0.0.1";
              server-port = 53001;
              ncr-protocol = "UDP";
              ncr-format = "JSON";
            };

            ddns-send-updates = true;
            ddns-update-on-renew = true;

            # Allow ddns to update dns records that already exist.
            ddns-conflict-resolution-mode = "check-exists-with-dhcid";

            lease-database = {
              type = "memfile";
              persist = true;
              name = "/var/lib/kea/dhcp4.leases";
            };

            control-socket = {
              socket-type = "unix";
              socket-name = "/run/kea/kea-dhcp4.socket";
            };

            subnet4 =
            let
              toSubnetSpec = n: v:
              let
                routerAddress    = ip.nthAddressIn cfg.networkDefs.ipSpace v.ip 1;
                broadcastAddress = ip.to (ip.subnetIn cfg.networkDefs.ipSpace v.ip);
                lastHostAddress  = ip.prettyIp (ip.intToIpList ((ip.ipListToInt broadcastAddress) - 1));

                # Start the dynamic pool a quarter of the way into the subnet,
                # leaving room below for the router and static reservations.
                dhcpStartAddress = ip.prettyIp (ip.intToIpList ((ip.ipListToInt routerAddress.addr) + (ip.cidrToNumAddresses routerAddress.cidr) / 4));
              in
              {
                subnet = ip.prettySubnetIn cfg.networkDefs.ipSpace v.ip; # e.g. "10.83.40.0/24"
                id = v.ip + 1;
                ddns-qualifying-suffix = "${n}.${cfg.siteName}";

                reservations = map (e: {
                  "hw-address" = e.mac;
                  "ip-address" = e.ip;
                }) (v.staticDHCPEntries or []);

                pools = [{
                  pool = "${dhcpStartAddress} - ${lastHostAddress}";
                }];

                option-data = [
                  {
                    name = "routers";
                    data = ip.prettyIp routerAddress.addr;
                  }
                  {
                    name = "domain-name-servers";
                    data = ip.prettyIp routerAddress.addr;
                  }
                  {
                    name = "domain-name";
                    data = "${n}.${cfg.siteName}";
                  }
                  {
                    name = "broadcast-address";
                    data = ip.prettyIp broadcastAddress;
                  }
                  {
                    name = "subnet-mask";
                    data = ip.prettyIp (ip.cidrToMask (ip.subnetIn cfg.networkDefs.ipSpace v.ip).cidr);
                  }
                  {
                    name = "ntp-servers";
                    data = ip.prettyIp routerAddress.addr;
                  }
                ];
              };
            in
              mapAttrsToList toSubnetSpec lanVlans;
          };
        };

        dhcp-ddns = {
          enable = true;
          settings = {
            ip-address = "127.0.0.1";
            port = 53001;
            dns-server-timeout = 100;
            ncr-protocol = "UDP";
            ncr-format = "JSON";
            tsig-keys = [ ];
            forward-ddns = {
              ddns-domains = mapAttrsToList (n: v: {
                name = "${n}.${cfg.siteName}.";
                dns-servers = [{
                  ip-address = "127.0.0.1";
                }];
              }) lanVlans;
            };
            reverse-ddns = {
              ddns-domains = [{
                name = "${reverseZoneLabel}.";
                dns-servers = [{
                  ip-address = "127.0.0.1";
                }];
              }];
            };
          };
        };
      };

      # Local DNS.
      bind = {
        enable = true;
        ipv4Only = true;
        forwarders = [ "9.9.9.9" "1.1.1.1" ]; # Quad9 and Cloudflare.

        cacheNetworks = [ "127.0.0.0/24" ] ++ mapAttrsToList networkDefToPrettySubnet lanVlans;

        # Listen on all of the vlans associated with our internal-facing interfaces.
        listenOn = [ "127.0.0.1" ] ++ vlanRouterAddresses;
        listenOnIpv6 = [];

        extraOptions = ''
          dnssec-validation auto;

          # Try to prevent the `dumping master file: /nix/store/tmp-2if8Kjjd5z: open: unexpected error`
          dump-file "/run/named/cache_dump.db";
        '';
        extraConfig = ''
          statistics-channels {
            inet 127.0.0.1 port 8053 allow { 127.0.0.1; };
          };
        '';
        # The build-time named-checkconf -z loads zone files; patch the check
        # copy to read the store sources, since /var/lib/named exists only on
        # the host. This validates declared zone content at build time.
        preCheckConfig = concatStrings (mapAttrsToList (zname: z: ''
          sed -i 's|"${namedStateDir}/${zname}.zone"|"${z.source}"|' $target
        '') siteZones);

        zones = mapAttrs (zname: z: {
          inherit (z) allowQuery;
          master = true;
          file = "${namedStateDir}/${zname}.zone";
          extraConfig = ''
            allow-update { 127.0.0.0/24; };
            max-journal-size 2m;
          '';
        }) siteZones;
      };
    };
  };
}
