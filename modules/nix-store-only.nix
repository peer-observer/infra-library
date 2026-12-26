# Our services can only run programs from the Nix store, and not e.g. one that an
# attacker wrote to a directory the service can write to.
{ lib, ... }:

let
  # Units of the library, and the ones it configures.
  applies =
    name:
    lib.hasPrefix "peer-observer-" name
    || lib.hasPrefix "bitcoind-" name
    || lib.elem name [
      "addrman-observer-proxy"
      "addrman-snapshot"
      "cjdns"
      "fork-observer"
      "grafana"
      "grafana-image-renderer"
      "i2pd"
      "nats"
      "nginx"
      "peerinfo-snapshot"
      "peers-dat-snapshot"
      "prometheus"
      "prometheus-node-exporter"
      "prometheus-process-exporter"
      "prometheus-wireguard-exporter"
      "tor"
    ];

  # NoExecPaths=/ doesn't include the directories a unit can write to: systemd
  # mounts these separately, and they stay executable unless they are listed too.
  writeableDirectories =
    serviceConfig:
    let
      get = name: lib.concatMap (lib.splitString " ") (lib.toList (serviceConfig.${name} or [ ]));
      paths = map (lib.removePrefix "-") (get "ReadWritePaths" ++ get "ReadWriteDirectories");
      managed =
        name: base: map (dir: "${base}/${lib.head (lib.splitString ":" dir)}") (get "${name}Directory");
    in
    lib.filter (dir: dir != "") paths
    ++ managed "Runtime" "/run"
    ++ managed "State" "/var/lib"
    ++ managed "Cache" "/var/cache"
    ++ managed "Logs" "/var/log"
    ++ managed "Configuration" "/etc";

  noExecPaths =
    serviceConfig:
    let
      # Tor has its own root directory, which the paths have to be relative to.
      root = lib.optionalString (serviceConfig ? RootDirectory) "+";
    in
    lib.concatMapStringsSep " " (dir: "-${root}${dir}") (
      [
        "/"
        "/dev"
        "/dev/shm"
        "/run"
        "/tmp"
        "/var/tmp"
      ]
      ++ writeableDirectories serviceConfig
    );
in
{
  options.systemd.services = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          config.serviceConfig = lib.mkIf (applies name) (
            lib.mapAttrs (_: lib.mkDefault) {
              ExecPaths = "/nix/store";
              # All in one string: this reads the attribute set it's part of, so
              # the number of elements can't depend on it. And an empty element
              # would clear the ones before it.
              NoExecPaths = [ (noExecPaths config.serviceConfig) ];
            }
          );
        }
      )
    );
  };
}
