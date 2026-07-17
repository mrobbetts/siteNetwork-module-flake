# Pure-Nix IPv4 address arithmetic.
#
# Core parsing/masking logic thanks to infinisil:
#   https://discourse.nixos.org/t/manipulate-ip-addresses-in-nix-lang/33363/2
#   https://github.com/infinisil/system/blob/f41c1437aa146fcfd038694d92a077a02f01f142/deploy/lib/ip.nix
#
# Conventions used throughout:
#   - An "IP list" is a 4-element list of octets, e.g. [ 10 83 40 1 ].
#   - A "subnet" is { addr = <IP list>; cidr = <int>; }.
#   - `ipSpace` (as used by the siteNetwork module) is the subnet occupied by
#     network index 0, e.g. "10.83.0.0/24"; network index `i` occupies that
#     subnet shifted up by `i` whole subnets (see `subnetIn`).

lib: rec {

  splitParts = str: builtins.split "/" str;

  parseIp = str: map lib.toInt (builtins.match "([0-9]+)\\.([0-9]+)\\.([0-9]+)\\.([0-9]+)" str);

  ipListToInt = builtins.foldl' (x: y: x * 256 + y) 0;

  # Given a 32-bit collapsed integer version of an IP address, convert it back
  # to its octet list.
  intToIpList = ipInt:
    let
      LSBits = lib.mod ipInt 256;
    in
      if ipInt >= 256 then intToIpList (ipInt / 256) ++ [ LSBits ]
                      else [ LSBits ];

  prettyIp = ip: lib.concatMapStringsSep "." toString ip;
  prettyIpReverse = ip: prettyIp (lib.lists.reverseList ip);
  prettySubnet = ip: "${prettyIp ip.addr}/${toString ip.cidr}";

  # Broadcast address (as an IP list) of the given subnet.
  to = subnet: lib.zipListsWith (b: m: 255 - m + b) subnet.addr (cidrToMask subnet.cidr);

  pow = exp: x: if exp == 0 then 1 else x * (pow (exp - 1) x);

  cidrToNumAddresses = cidr: pow (32 - cidr) 2;

  # Number of bits needed to represent every integer in 0..n.
  bitsFor = n: if n <= 0 then 0 else 1 + bitsFor (n / 2);

  cidrToMask =
    let
      # Generate a partial mask for an integer from 0 to 7
      #   part 1 = 128
      #   part 7 = 254
      part = n:
        if n == 0 then 0
        else part (n - 1) / 2 + 128;
    in cidr:
      let
        # How many initial parts of the mask are full (=255)
        fullParts = cidr / 8;
      in lib.genList (i:
        if i < fullParts then 255
        else if fullParts < i then 0
        else part (lib.mod cidr 8)
      ) 4;

  makeIp = addr: cidr: { inherit addr cidr; };

  checkSubnet = ipAddr:
    let
      derivedAddr = lib.zipListsWith lib.bitAnd ipAddr.addr (cidrToMask ipAddr.cidr);
      warn = if derivedAddr == ipAddr.addr then lib.id else lib.warn
        ( "subnet ${prettySubnet ipAddr} has too specific a base address ${prettyIp ipAddr.addr}, "
        + "which will get masked to ${prettyIp derivedAddr}, which should be used instead");
    in warn ipAddr;

  parse = str:
    let
      addr = parseIp (lib.elemAt (splitParts str) 0);
      cidr = lib.toInt (lib.elemAt (splitParts str) 2);
    in checkSubnet { inherit addr cidr; };

  # The subnet occupied by network index `networkIndex`: the base subnet
  # `ipSpace`, shifted up by `networkIndex` whole subnets.
  #
  #   subnetIn "10.83.0.0/24" 40 -> { addr = [ 10 83 40 0 ]; cidr = 24; }
  subnetIn = ipSpace: networkIndex:
    let
      subnet = parse ipSpace;
      subnetScale = 32 - subnet.cidr;
      newSubnetAddr = intToIpList ((ipListToInt subnet.addr) + (networkIndex * (pow subnetScale 2)));
    in
      checkSubnet (makeIp newSubnetAddr subnet.cidr);

  prettySubnetIn = ipSpace: networkIndex:
    prettySubnet (subnetIn ipSpace networkIndex);

  # The nth address within the subnet of network index `networkIndex`.
  nthAddressIn = ipSpace: networkIndex: n:
    let
      subnet = subnetIn ipSpace networkIndex;
    in
      makeIp (intToIpList ((ipListToInt subnet.addr) + n)) subnet.cidr;

  prettyNthAddressIn = ipSpace: networkIndex: n:
    prettyIp (nthAddressIn ipSpace networkIndex n).addr;

  # The name of the octet-aligned in-addr.arpa zone that encloses the subnets
  # produced by `subnetIn ipSpace i` for every i in 0..maxIndex.
  #
  #   reverseZoneNameFor "10.83.0.0/24" 60   -> "83.10.in-addr.arpa"
  #   reverseZoneNameFor "192.168.0.0/24" 20 -> "168.192.in-addr.arpa"
  #
  # Note: assumes the base address of ipSpace is aligned to the enclosing
  # prefix (i.e. the indexed subnets don't straddle an octet boundary above
  # it). With a base like x.y.0.0/24 this always holds.
  reverseZoneNameFor = ipSpace: maxIndex:
    let
      subnet = parse ipSpace;
      enclosingCidr = subnet.cidr - bitsFor maxIndex;
      zoneOctets = enclosingCidr / 8; # round down to an octet boundary
    in
      assert lib.assertMsg (zoneOctets >= 1 && zoneOctets <= 3)
        ("reverseZoneNameFor: cannot express a reverse zone covering "
        + "${toString (maxIndex + 1)} subnets of ${ipSpace} as a single in-addr.arpa zone");
      lib.concatStringsSep "."
        (map toString (lib.lists.reverseList (lib.take zoneOctets subnet.addr)) ++ [ "in-addr.arpa" ]);
}
