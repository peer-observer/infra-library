# Limits which hosts services can connect to, for when one gets broken into.
#
# IPAddressAllow= wins over IPAddressDeny=, and lists are merged. So a host where
# a service needs more can add an address to the IPAddressAllow of the unit.
{ config, lib, ... }:

let
  inherit (config.peer-observer) base node web;
  bitcoindNet = node.bitcoind.net;

  nodes = map (host: host.wireguard.ip) (lib.attrValues config.infra.nodes);
  webservers = map (host: host.wireguard.ip) (lib.attrValues config.infra.webservers);

  # For services that talk to the internet: they have no reason to connect to the
  # other hosts over wireguard, or to a metadata service, which some hosters have
  # on a link-local address.
  notToInfra.serviceConfig.IPAddressDeny = [ "169.254.0.0/16" ] ++ nodes ++ webservers;

  onlyTo = addresses: {
    serviceConfig = {
      IPAddressDeny = "any";
      IPAddressAllow = [ "localhost" ] ++ addresses;
    };
  };
in
{
  config = lib.mkIf (!base.setup) {
    systemd.services = lib.mkMerge [
      (lib.mkIf node.enable {
        bitcoind-mainnet = notToInfra;
        tor = lib.mkIf bitcoindNet.useTor notToInfra;
        i2pd = lib.mkIf bitcoindNet.useI2P notToInfra;
        cjdns = lib.mkIf bitcoindNet.useCJDNS notToInfra;
        # Proxies local services to the web hosts, and nothing else.
        nginx = onlyTo ([ base.wireguard.ip ] ++ webservers);
      })
      (lib.mkIf web.enable {
        # Only fetches metrics from this host and the nodes.
        prometheus = onlyTo nodes;
      })
    ];
  };
}
