# Sandboxing for the services of a webserver, on top of what the modules in
# nixpkgs and b10c-nix do already.
{ config, lib, ... }:

let
  hardening = import ../hardening.nix { inherit lib; };
  inherit (hardening) overrides;
in
{
  config = lib.mkIf (config.peer-observer.web.enable && !config.peer-observer.base.setup) {

    systemd.services = {
      # Only talks to the nodes, which it reaches over wireguard.
      addrman-observer-proxy.serviceConfig = overrides {
        IPAddressDeny = "any";
        IPAddressAllow = [
          "localhost"
        ]
        ++ map (node: node.wireguard.ip) (lib.attrValues config.infra.nodes);
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };

      # Not limited to the nodes: fork-observer can also query e.g. esplora APIs.
      fork-observer.serviceConfig = overrides {
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          # DNS lookups through nscd
          "AF_UNIX"
        ];
      };

      # Runs a Chromium, which opens the URLs it is given. It only needs to reach
      # the Grafana on this host.
      grafana-image-renderer.serviceConfig = overrides {
        IPAddressDeny = "any";
        IPAddressAllow = "localhost";
        ProtectSystem = "strict";
        # Chromium crashes without @privileged
        SystemCallFilter = [ "@system-service" ];
        SystemCallErrorNumber = "EPERM";
        UMask = "0077";
      };
    };
  };
}
