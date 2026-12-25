# Sandboxing for the long-running services of a node. The modules in nixpkgs and
# b10c-nix sandbox most of them already, this closes what they leave open. The
# units defined in this library are sandboxed where they are defined.
{ config, lib, ... }:

let
  hardening = import ../hardening.nix { inherit lib; };
  inherit (hardening) overrides;

  bitcoind = config.services.bitcoind.mainnet;
  bitcoindCfg = config.peer-observer.node.bitcoind;
  extractors = config.services.peer-observer.extractors;
  tools = config.services.peer-observer.tools;

  # The peer-observer extractors and tools only need the NATS server, bitcoind,
  # and nginx, which are all on this host. They come sandboxed from b10c-nix.
  peerObserver = hardening.localhostOnly // {
    # nginx serves the archives: it's in the peerobserver group
    UMask = "0027";
  };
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

        nats.serviceConfig = overrides {
          IPAddressDeny = "any";
          IPAddressAllow = "localhost";
          SystemCallArchitectures = "native";
          RemoveIPC = true;
        };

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

      (lib.mkIf bitcoindCfg.net.useI2P {
        i2pd.serviceConfig = overrides {
          CapabilityBoundingSet = "";
          RestrictNamespaces = true;
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
          SystemCallErrorNumber = "EPERM";
          UMask = "0077";
        };
      })

      (lib.mkIf bitcoindCfg.net.useCJDNS {
        # Starts as root to set up the TUN interface, then switches to "nobody"
        # by itself.
        cjdns.serviceConfig = overrides {
          NoNewPrivileges = true;
          CapabilityBoundingSet = [
            "CAP_NET_ADMIN"
            "CAP_SETUID"
            # nixpkgs leaves this out, which keeps cjdns in the root group
            "CAP_SETGID"
          ]
          ++ lib.optional (config.services.cjdns.ETHInterface.bind != "") "CAP_NET_RAW";
          ProtectSystem = "strict";
          # generates /etc/cjdns.keys on the first start
          ReadWritePaths = [ "/etc" ];
          # ProtectSystem= alone leaves this writeable for root, and the wrapper
          # for sudo is in there
          ReadOnlyPaths = [ "/run" ];
          DevicePolicy = "closed";
          DeviceAllow = "/dev/net/tun rw";
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectProc = "invisible";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
            "AF_NETLINK"
          ]
          ++ lib.optional (config.services.cjdns.ETHInterface.bind != "") "AF_PACKET";
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          SystemCallArchitectures = "native";
          SystemCallFilter = [
            "@system-service"
            "chroot"
          ];
          SystemCallErrorNumber = "EPERM";
        };
      })

      (lib.mkIf extractors.ebpf.enable {
        peer-observer-ebpf-extractor.serviceConfig = overrides (
          peerObserver
          // {
            # Attaches to bitcoind with perf_event_open(). b10c-nix allows all of
            # @debug for this, which includes ptrace().
            SystemCallFilter = hardening.systemCalls ++ [
              "bpf perf_event_open"
              # libbpf raises its memlock limit
              "prlimit64 setrlimit"
            ];
            SystemCallErrorNumber = "EPERM";
          }
        );
      })
      (lib.mkIf extractors.rpc.enable {
        peer-observer-rpc-extractor.serviceConfig = overrides peerObserver;
      })
      (lib.mkIf extractors.p2p.enable {
        peer-observer-p2p-extractor.serviceConfig = overrides peerObserver;
      })
      (lib.mkIf extractors.ipc.enable {
        peer-observer-ipc-extractor.serviceConfig = overrides (
          peerObserver
          // {
            RestrictAddressFamilies = hardening.localhostOnly.RestrictAddressFamilies ++ [ "AF_UNIX" ];
          }
        );
      })
      (lib.mkIf extractors.log.enable {
        peer-observer-log-extractor.serviceConfig = overrides peerObserver;

        # Feeds the debug.log, which only bitcoind's user can read, into a pipe
        # for the log-extractor. The pipe is still created as root
        # (PermissionsStartOnly=), and is owned by peerobserver:peerobserver.
        # The UMask= makes it writeable for the group.
        peer-observer-log-extractor-fifo-pipe.serviceConfig = overrides (
          hardening.sandbox
          // hardening.offline
          // {
            User = bitcoind.user;
            Group = bitcoind.group;
            SupplementaryGroups = [ "peerobserver" ];
            ProtectHome = hardening.protectHomeFor bitcoind.dataDir;
            UMask = "0007";
          }
        );
      })
      (lib.mkIf tools.metrics.enable {
        peer-observer-tool-metrics.serviceConfig = overrides peerObserver;
      })
      (lib.mkIf tools.websocket.enable {
        peer-observer-tool-websocket.serviceConfig = overrides peerObserver;
      })
      (lib.mkIf tools.alerts.enable {
        peer-observer-tool-alerts.serviceConfig = overrides peerObserver;
      })
      (lib.mkIf tools.addrConnectivity.enable {
        # connects to the addresses it sees, so it needs more than localhost
        peer-observer-tool-addr-connectivity-check.serviceConfig = overrides (
          removeAttrs peerObserver [
            "IPAddressDeny"
            "IPAddressAllow"
          ]
        );
      })
      (lib.mapAttrs' (
        name: _:
        lib.nameValuePair "peer-observer-tool-archiver-${name}" { serviceConfig = overrides peerObserver; }
      ) (lib.filterAttrs (_: archiver: archiver.enable) tools.archivers))
    ];
  };
}
