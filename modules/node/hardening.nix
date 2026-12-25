# Sandboxing for the long-running services of a node. The modules in nixpkgs and
# b10c-nix sandbox most of them already, this closes what they leave open. The
# units defined in this library are sandboxed where they are defined.
{ config, lib, ... }:

let
  hardening = import ../hardening.nix { inherit lib; };
  inherit (hardening) overrides;

  bitcoind = config.services.bitcoind.mainnet;
  bitcoindCfg = config.peer-observer.node.bitcoind;
in
{
  config = lib.mkIf (config.peer-observer.node.enable && !config.peer-observer.base.setup) {

    systemd.services = lib.mkMerge [
      {
        # The process most exposed to the internet. It can write to its data
        # directory and /run/bitcoind-mainnet, and nowhere else: a `blocksdir`
        # or a symlink in the data directory that leads to a different place
        # needs a ReadWritePaths= entry.
        bitcoind-mainnet.serviceConfig = overrides (
          hardening.allowSanitizers bitcoindCfg.package (
            hardening.sandbox
            // {
              ProtectHome = hardening.protectHomeFor bitcoind.dataDir;
              ReadWritePaths = [ bitcoind.dataDir ];
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                # the IPC socket
                "AF_UNIX"
                # listing the network interfaces and the default gateway
                "AF_NETLINK"
              ];
              SystemCallFilter = [
                "@system-service"
                # @resources is needed to raise the file descriptor limit and to
                # run the block import with a low priority
                "~@privileged"
              ];
              # bitcoind sets a strict umask for its own files. This one is for the
              # `chmod +r` in ExecStartPost=, which makes the PID file readable for
              # the ebpf-extractor, and adheres to the umask.
              UMask = "0022";
              # The profiler runs as bitcoind's user. In a user namespace, that's
              # not enough to look into the bitcoind process anymore.
              PrivateUsers = !config.services.bitcoind-profiling.enable;
            }
          )
        );

        # Only reads /proc, but needs to see the processes of other users there.
        prometheus-process-exporter.serviceConfig = overrides (
          hardening.localhostOnly
          // {
            ProtectSystem = "strict";
            SystemCallFilter = hardening.systemCalls;
            SystemCallErrorNumber = "EPERM";
          }
        );
      }
    ];
  };
}
