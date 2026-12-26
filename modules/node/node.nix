{
  config,
  lib,
  pkgs,
  ...
}:

with lib;

let
  CONSTANTS = import ../constants.nix;
  baseOptions = (import ../base/base.nix { inherit config lib pkgs; }).options;
  NATS_PORT = 4222;
  hardening = import ../hardening.nix { inherit lib; };

  # Takes snapshots over RPC and writes them to the snapshot directories. It has
  # no access to bitcoind's data directory.
  RPC_SNAPSHOT_USER = "bitcoind-rpc-snapshot";

  # A shell script that talks to bitcoind's RPC server and nothing else.
  rpcClientSandbox = hardening.allowSanitizers config.peer-observer.node.bitcoind.package (
    hardening.sandbox
    // hardening.localhostOnly
    // {
      # bitcoin-cli fails without AF_UNIX, even when it connects over TCP
      RestrictAddressFamilies = hardening.localhostOnly.RestrictAddressFamilies ++ [ "AF_UNIX" ];
    }
  );

  archiverCfg = config.peer-observer.node.peer-observer.tools.archiver;

  # Dependencies for a peer-observer extractor unit that follow bitcoind
  # without starting it. `otherWants` are the unit's Wants= other than
  # network-online.target and bitcoind. See where this is used for why.
  extractorWithoutPullingInBitcoind =
    otherWants:
    let
      bitcoindUnit = "${config.services.peer-observer.extractors.dependOn}.service";
    in
    {
      wants = lib.mkForce ([ "network-online.target" ] ++ otherWants);
      requisite = [ bitcoindUnit ];
      partOf = [ bitcoindUnit ];
      wantedBy = [ bitcoindUnit ];
    };

  # The archiver instance name. It is the archiver's --base-name, so it is also
  # the prefix of every archive file the instance writes.
  archiverName = suffix: "${archiverCfg.baseName}-${config.peer-observer.base.name}${suffix}";

  # The categories the low-data archiver records. It needs an explicit list, as
  # --low-data requires "messages" to be selected.
  #
  # The rpc-, log- and ipc-extractor events are left out. --low-data only strips
  # transactions from P2P messages, so they'd be archived in full, and the
  # rpc-extractor alone publishes the full getpeerinfo every 10s and the full
  # getrawaddrman every 2 minutes. The full archiver still has them.
  lowDataArchiverEvents = [
    "messages"
    "connections"
    "mempool"
    "validation"
    "p2p-extractor"
  ];

  # The predefined archiver variants that are turned on, as
  # { suffix, cfg, extra } where `extra` carries the event filters that make the
  # variant what it is.
  enabledArchivers = lib.filter (variant: variant.cfg.enable) [
    {
      suffix = "";
      cfg = archiverCfg.full;
      extra = { };
    }
    {
      suffix = "-low-data";
      cfg = archiverCfg.lowData;
      extra = {
        events = lowDataArchiverEvents;
        lowData = true;
      };
    }
    {
      suffix = "-addr-relay";
      cfg = archiverCfg.addrRelay;
      extra = {
        events = [
          "addr-relay"
          "connections-with-handshakes"
        ];
      };
    }
  ];

  anyArchiverEnabled = enabledArchivers != [ ];
in
{
  imports = [ ./logrotate.nix ];

  options = {
    enable = lib.mkEnableOption "this host is a Bitcoin node";

    inherit (baseOptions)
      id
      name
      description
      wireguard
      setup
      arch
      extraConfig
      extraModules
      ;

    bitcoind = {
      prune = lib.mkOption {
        type = lib.types.int;
        default = 4000;
        description = "The prune parameter for Bitcoin Core. 0 turns pruning off.";
      };

      package = lib.mkOption {
        type = lib.types.package;
        # this is the default package without overrides
        default = (pkgs.callPackage ../../pkgs/bitcoind/default.nix { }) { };
        description = "The bitcoind package to run on this node.";
      };

      chain = lib.mkOption {
        type = types.enum [
          "main"
          "test"
          "testnet4"
          "signet"
          "regtest"
        ];
        default = "main";
        description = "The chain / network the node should run.";
      };

      customPort = lib.mkOption {
        type = types.nullOr types.port;
        default = null;
        description = "A custom port the Bitcoin node should use for the P2P network. If unset, the default port is used.";
        example = 12345;
      };

      extraConfig = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Extra configuration passed to bitcoind in the 'bitcoin.conf' format.";
      };

      net = {
        useASMap = lib.mkEnableOption "using a recent ASMap file with this node. See https://asmap.org for more information.";

        useTor = lib.mkEnableOption "Tor with this node and accept connections from Tor.";

        useI2P = lib.mkEnableOption "i2p with this node and accept connections from i2p.";

        useCJDNS = lib.mkEnableOption "CJDNS with this node and accept connections from CJDNS.";
      };

      dataDir = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "The data directory of the node. By default, this is /var/lib/bitcoind-*/. Setting this can be useful if there's a bigger drive mounted somewhere else.";
      };

      banlistScript = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        description = ''
          A banlist script. Has access to the 'RPC_BAN_USER' and 'RPC_BAN_PW' env
          variables. Runs as an unprivileged user in a sandbox, where it can
          reach bitcoind's RPC server, but not the internet. To loosen this, set
          the respective option in
          `systemd.services.bitcoind-banlist.serviceConfig`, e.g.
          `IPAddressAllow = "any"`.
        '';
        default = null;
      };

      detailedLogging = {
        enable = lib.mkOption {
          type = lib.types.bool;
          description = "If enabled, turn on potentially spammy debug log categories like `net` and `mempoolrej`. The debug.log is rotated hourly and each compressed hourly chunk is accumulated into a per-day gzip archive kept next to debug.log in the bitcoind data dir; a day's archive is only published to the served/rcloned debug-logs dir once the day is complete (the next day), so half-finished days are never exposed.";
          default = true;
        };
        logsToKeep = lib.mkOption {
          type = lib.types.ints.u16;
          description = "Number of finalized daily debug.log archives to keep on the server before deleting them. The log is rotated hourly and published as one gzip file per completed day, so this is a count of days.";
          default = 4;
          example = 2;
        };
        printToConsole = lib.mkEnableOption "Wether to print the debug logs to console (i.e. systemd) too. Disabled by default, but can be useful for testing.";
      };

      addrmanSnapshots = {
        enable =
          lib.mkEnableOption "periodic addrman snapshots using getrawaddrman. Snapshots are compressed with zstd and taken as often as `onCalendar` says."
          // {
            default = true;
          };
        snapshotsToKeep = lib.mkOption {
          type = lib.types.ints.u16;
          description = "Number of days of snapshots to keep on the server before deleting them. With the default daily `onCalendar`, this is the number of snapshots.";
          default = 30;
          example = 7;
        };
        onCalendar = lib.mkOption {
          type = lib.types.str;
          description = "When to take a snapshot, as a systemd OnCalendar expression (see systemd.time(7)). Daily by default.";
          default = "daily";
          example = "*-*-* 00,06,12,18:00:00";
        };
      };

      peersDatSnapshots = {
        enable =
          lib.mkEnableOption "periodic snapshots of the node's peers.dat file. Snapshots are compressed with zstd and taken as often as `onCalendar` says."
          // {
            default = true;
          };
        snapshotsToKeep = lib.mkOption {
          type = lib.types.ints.u16;
          description = "Number of snapshots to keep on the server before deleting them. A count rather than an age, so that changing `onCalendar` doesn't change how much is kept.";
          default = 30;
          example = 7;
        };
        onCalendar = lib.mkOption {
          type = lib.types.str;
          description = "When to take a snapshot, as a systemd OnCalendar expression (see systemd.time(7)). Daily by default.";
          default = "daily";
          example = "hourly";
        };
      };

      peerinfoSnapshots = {
        enable =
          lib.mkEnableOption "periodic snapshots of the node's peers using getpeerinfo. Snapshots are compressed with zstd and taken as often as `onCalendar` says."
          // {
            default = true;
          };
        snapshotsToKeep = lib.mkOption {
          type = lib.types.ints.u16;
          description = "Number of snapshots to keep on the server before deleting them. A count rather than an age, so that changing `onCalendar` doesn't change how much is kept.";
          default = 120;
          example = 28;
        };
        onCalendar = lib.mkOption {
          type = lib.types.str;
          description = "When to take a snapshot, as a systemd OnCalendar expression (see systemd.time(7)). Every six hours by default.";
          default = "*-*-* 00,06,12,18:00:00";
          example = "hourly";
        };
      };
    };

    fork-observer = {
      enable = lib.mkEnableOption "this node for use in a fork-observer instance." // {
        default = true;
      };
    };

    addrman-observer = {
      enable = lib.mkEnableOption "this node for use in a addrman-observer instance." // {
        default = true;
      };
    };

    peer-observer = {
      extractors = {
        logs = {
          enable = lib.mkEnableOption "the peer-observer log-extractor" // {
            default = true;
          };
        };
        ipc = {
          enable = lib.mkEnableOption "the peer-observer ipc-extractor" // {
            default = true;
          };
        };
      };
      tools = {
        archiver = {
          baseName = mkOption {
            type = types.str;
            example = "demo-peer-observer";
            description = ''
              Base name for archive files. The node name and, for the variants
              below, a variant suffix are appended to it, e.g. 'mainnet' ->
              '[node-name]-mainnet.<timestamp>.bin.zst'.

              Required as soon as one of the archivers below is enabled.
            '';
          };

          full = {
            enable = lib.mkEnableOption "an archiver recording every event";

            compressionLevel = mkOption {
              type = types.ints.between 0 22;
              default = 18;
              example = 3;
              description = "Zstd compression level (0 = no compression, 1-22)";
            };

            maxArchiveSize = mkOption {
              type = types.ints.positive;
              default = 5368709120; # 5 GiB
              example = 53687091200; # 50 GiB
              description = ''
                How many bytes of archives this archiver may keep on the node.
                Hourly, the oldest archives of this archiver are deleted until
                the total is back under the budget. The archiver it belongs to
                writes at its own rate, so each one gets its own budget.

                The newest archive is never deleted, as the archiver is still
                writing to it. Deletion happens in whole files, so the actual
                usage sits below the budget by up to one file, which is
                `maxFileSize` in the peer-observer module.
              '';
            };
          };

          lowData = {
            enable = lib.mkEnableOption ''
              an archiver recording the P2P, mempool and validation events and
              the p2p-extractor's, but not the rpc-, log- or ipc-extractor's,
              and without raw transaction data. Transactions keep their txid
              and wtxid, blocks keep only their header. Writes files suffixed
              '-low-data'
            '';

            compressionLevel = mkOption {
              type = types.ints.between 0 22;
              default = 18;
              example = 3;
              description = "Zstd compression level (0 = no compression, 1-22)";
            };

            maxArchiveSize = mkOption {
              type = types.ints.positive;
              default = 5368709120; # 5 GiB
              example = 53687091200; # 50 GiB
              description = ''
                How many bytes of archives this archiver may keep on the node.
                Hourly, the oldest archives of this archiver are deleted until
                the total is back under the budget. The archiver it belongs to
                writes at its own rate, so each one gets its own budget.

                The newest archive is never deleted, as the archiver is still
                writing to it. Deletion happens in whole files, so the actual
                usage sits below the budget by up to one file, which is
                `maxFileSize` in the peer-observer module.
              '';
            };
          };

          addrRelay = {
            enable = lib.mkEnableOption ''
              an archiver recording address-relay messages (getaddr, addr,
              addrv2) and P2P connections together with the version messages
              of their handshake. Writes files suffixed '-addr-relay'
            '';

            compressionLevel = mkOption {
              type = types.ints.between 0 22;
              default = 18;
              example = 3;
              description = "Zstd compression level (0 = no compression, 1-22)";
            };

            maxArchiveSize = mkOption {
              type = types.ints.positive;
              default = 5368709120; # 5 GiB
              example = 53687091200; # 50 GiB
              description = ''
                How many bytes of archives this archiver may keep on the node.
                Hourly, the oldest archives of this archiver are deleted until
                the total is back under the budget. The archiver it belongs to
                writes at its own rate, so each one gets its own budget.

                The newest archive is never deleted, as the archiver is still
                writing to it. Deletion happens in whole files, so the actual
                usage sits below the budget by up to one file, which is
                `maxFileSize` in the peer-observer module.
              '';
            };
          };
        };
      };

      addrLookup = lib.mkEnableOption "the peer-observer address-connectivity lookup tool. This reaches out to nodes on the network and might leak IP addresses.";

    };

    samply-continuous-profiling = lib.mkEnableOption "samply continuous CPU profiling of the bitcoind process. Writes one 24h-long, gzipped sample file per run to /data/profiling, restarting on exit. Runs as bitcoind's user with CAP_PERFMON.";
  };

  config = lib.mkIf (config.peer-observer.node.enable && !config.peer-observer.base.setup) {

    # A NATS server that the peer-observer and
    services.nats = {
      enable = true;
      settings = {
        listen = "127.0.0.1:${toString NATS_PORT}";
        http = "127.0.0.1:8222";
        # See https://github.com/0xB10C/peer-observer/blob/master/extractors/ebpf/README.md#nats-settings
        # addtionally, some RPC events like `getrawaddrman` produce a large message.
        max_payload = 15728640; # 15MB
      };
    };

    # HACK: restart peer-observer-tool-metrics every 48h
    # TODO: fix peer-observer metrics to not grow on RAM too much.
    # systemd.services."peer-observer-tool-metrics".serviceConfig.RuntimeMaxSec = "48h";

    # To be sure to notice a crashed Bitcoin node, we configure the NixOS systemd service to
    # NOT restart the node. This must be done manually (either systemctl restart bitcoind-mainnet
    # or restarting the whole host). Calling the "stop" RPC also causes the node to be NOT restarted.
    # See https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html#Restart=
    systemd.services.bitcoind-mainnet.serviceConfig.Restart = lib.mkForce "no";

    # The peer-observer extractors have Restart=always and Wants= on bitcoind.
    # When bitcoind crashes, the extractors exit too, and restarting them pulls
    # bitcoind back up through the Wants=, which defeats the Restart=no above.
    # Instead, make bitcoind a Requisite= (an extractor fails to start while
    # bitcoind isn't running, rather than starting it), and tie the extractors
    # to bitcoind with PartOf= and WantedBy= so that manually stopping,
    # starting, or restarting bitcoind does the same to them.
    systemd.services.peer-observer-ebpf-extractor =
      mkIf config.services.peer-observer.extractors.ebpf.enable
        (extractorWithoutPullingInBitcoind [ config.services.peer-observer.dependsOnNATSService ]);
    systemd.services.peer-observer-rpc-extractor =
      mkIf config.services.peer-observer.extractors.rpc.enable
        (extractorWithoutPullingInBitcoind [ config.services.peer-observer.dependsOnNATSService ]);
    systemd.services.peer-observer-ipc-extractor =
      mkIf config.services.peer-observer.extractors.ipc.enable
        (extractorWithoutPullingInBitcoind [ config.services.peer-observer.dependsOnNATSService ]);
    systemd.services.peer-observer-log-extractor-fifo-pipe =
      mkIf config.services.peer-observer.extractors.log.enable
        (extractorWithoutPullingInBitcoind [ ]);

    systemd.services.bitcoind-mainnet.serviceConfig.LimitCORE = mkIf (
      config.peer-observer.node.bitcoind.package.sanitizersAddressUndefined
      || config.peer-observer.node.bitcoind.package.sanitizersThread
    ) "infinity";

    # Raise systemd-coredump limits for sanitizer builds so dumps aren't
    # silently truncated. Core dumps land in /var/lib/systemd/coredump/ and
    # are accessible via `coredumpctl list / coredumpctl dump`.
    systemd.coredump.settings.Coredump =
      mkIf
        (
          config.peer-observer.node.bitcoind.package.sanitizersAddressUndefined
          || config.peer-observer.node.bitcoind.package.sanitizersThread
        )
        {
          ExternalSizeMax = "infinity";
          ProcessSizeMax = "infinity";
        };

    systemd.services.bitcoind-mainnet.environment = mkMerge [
      (mkIf config.peer-observer.node.bitcoind.package.sanitizersAddressUndefined {
        ASAN_OPTIONS = "detect_leaks=1:abort_on_error=1:halt_on_error=1";
        LSAN_OPTIONS = "suppressions=${config.peer-observer.node.bitcoind.package.sanitizerSuppressionsDir}/lsan:print_stacktrace=1:halt_on_error=1";
        UBSAN_OPTIONS = "suppressions=${config.peer-observer.node.bitcoind.package.sanitizerSuppressionsDir}/ubsan:print_stacktrace=1:halt_on_error=1";
      })
      (mkIf config.peer-observer.node.bitcoind.package.sanitizersThread {
        TSAN_OPTIONS = "suppressions=${config.peer-observer.node.bitcoind.package.sanitizerSuppressionsDir}/tsan:print_stacktrace=1:halt_on_error=1:second_deadlock_stack=1:verbosity=1";
      })
    ];

    # for backwards compatability reasons, this is called "mainnet" and has to stay this way for now.
    # Even if we run a signet/testnet/regtest node..
    services.bitcoind."mainnet" = {
      enable = true;
      package = config.peer-observer.node.bitcoind.package;
      dataDir = mkIf (
        config.peer-observer.node.bitcoind.dataDir != null
      ) config.peer-observer.node.bitcoind.dataDir;
      rpc.port = CONSTANTS.BITCOIND_RPC_PORT;
      prune = config.peer-observer.node.bitcoind.prune;
      # needs to be "/run/bitcoind-<name>/bitcoind.pid"
      pidFile = "/run/bitcoind-mainnet/bitcoind.pid";
      extraConfig = ''

        chain=${config.peer-observer.node.bitcoind.chain}
        [${config.peer-observer.node.bitcoind.chain}]

        port=${
          toString (
            if config.peer-observer.node.bitcoind.customPort != null then
              config.peer-observer.node.bitcoind.customPort
            else
              CONSTANTS.BITCOIND_P2P_PORT_BY_CHAIN."${config.peer-observer.node.bitcoind.chain}"
          )
        }

        # disabled, as it has gotten quite spammy in
        # https://github.com/bitcoin/bitcoin/pull/32604/commits/d541409a64c60d127ff912dad9dea949d45dbd8c
        logsourcelocations=0
        logips=1
        logthreadnames=1
        logtimemicros=1
        server=1
        rpcbind=127.0.0.1
        rpcallowip=127.0.0.1
        rpcwhitelistdefault=0

        ${optionalString (config.services.peer-observer.extractors.p2p.enable) ''
          addnode=${config.services.peer-observer.extractors.p2p.p2pAddress}
        ''}
        ${optionalString (config.services.peer-observer.extractors.ipc.enable) ''
          ipcbind=unix:/run/bitcoind-mainnet/node.sock
        ''}
        ${optionalString (config.services.peer-observer.extractors.rpc.enable) ''
          server=1

          # rpc-extractor (peer-observer) user
          rpcwhitelist=rpc-extractor:getpeerinfo,getmempoolinfo,uptime,getnettotals,getaddrmaninfo,getmemoryinfo,getchaintxstats,getnetworkinfo,getblockchaininfo,getorphantxs,getrawaddrman,estimatesmartfee
          rpcauth=rpc-extractor:${CONSTANTS.RPC_EXTRACTOR_RPC_AUTH}
        ''}
        ${optionalString config.peer-observer.node.bitcoind.addrmanSnapshots.enable ''
          server=1

          # addrman-snapshot user
          rpcwhitelist=addrman-snapshot:getrawaddrman
          rpcauth=addrman-snapshot:${CONSTANTS.ADDRMAN_SNAPSHOTS_RPC_AUTH}
        ''}
        ${optionalString config.peer-observer.node.bitcoind.peerinfoSnapshots.enable ''
          server=1

          # peerinfo-snapshot user
          rpcwhitelist=peerinfo-snapshot:getpeerinfo
          rpcauth=peerinfo-snapshot:${CONSTANTS.PEERINFO_SNAPSHOTS_RPC_AUTH}
        ''}
        ${optionalString (config.peer-observer.node.bitcoind.banlistScript != null) ''
          server=1

          # banlist user
          rpcwhitelist=ban:clearbanned,listbanned,setban
          rpcauth=ban:${CONSTANTS.BANLIST_RPC_RPC_AUTH}
        ''}
        ${optionalString (config.peer-observer.node.fork-observer.enable) ''
          server=1
          rest=1

          # forkobserver user
          # Don't allow getnetworkinfo even if fork-observer tires to use it to fetch the version
          # Otherwise, fork-observer will show the version, which can be a honeypot leak.
          rpcwhitelist=forkobserver:getchaintips,getblockhash,getblockheader,getblock,waitfornewblock
          rpcauth=forkobserver:${CONSTANTS.FORK_OBSERVER_RPC_AUTH}
        ''}
        ${optionalString (config.peer-observer.node.addrman-observer.enable) ''
          server=1

          # addrmanobserver user
          rpcwhitelist=addrmanobserver:getrawaddrman
          rpcauth=addrmanobserver:${CONSTANTS.ADDRMAN_OBSERVER_RPC_AUTH}
        ''}
        ${optionalString config.peer-observer.node.bitcoind.net.useTor "debug=tor"}
        ${optionalString config.peer-observer.node.bitcoind.net.useI2P ''
          debug=i2p
          i2pacceptincoming=1
          i2psam=${config.services.i2pd.settings.sam.address}:${toString config.services.i2pd.settings.sam.port}
        ''}
        ${optionalString config.peer-observer.node.bitcoind.net.useCJDNS ''
          cjdnsreachable=1
        ''}
        ${optionalString config.peer-observer.node.bitcoind.net.useASMap ''
          asmap=${config.peer-observer.base.b10c-pkgs.asmap-data}
        ''}
        ${optionalString config.peer-observer.node.bitcoind.detailedLogging.enable ''
          ${lib.concatStrings (map (cat: "debug=${cat}\n") CONSTANTS.DETAILED_DEBUG_LOG_CATEGORIES)}
          printtoconsole=${
            if config.peer-observer.node.bitcoind.detailedLogging.printToConsole then "1" else "0"
          }
        ''}
      ''
      + config.peer-observer.node.bitcoind.extraConfig;
    };

    networking = {
      wireguard.interfaces.${CONSTANTS.WIREGUARD_INTERFACE_NAME} = {
        # the remainder of this interface is defined in base.nix

        # node hosts are connected to web hosts. The node hosts initiate
        # the wireguard connection to the web hosts, so node hosts don't
        # need to be reachable from the public internet. Web hosts need
        # to be reachable.
        listenPort = null;
        peers = map (webserver: {
          allowedIPs = [ "${webserver.wireguard.ip}/32" ];
          endpoint = "${webserver.domain}:${toString CONSTANTS.WIREGUARD_INTERFACE_PORT}";
          publicKey = webserver.wireguard.pubkey;
          persistentKeepalive = 25;
        }) (lib.attrValues (lib.attrsets.filterAttrs (name: host: !host.setup) config.infra.webservers));
      };
      firewall = {
        allowedTCPPorts = [
          (
            if config.peer-observer.node.bitcoind.customPort != null then
              config.peer-observer.node.bitcoind.customPort
            else
              CONSTANTS.BITCOIND_P2P_PORT_BY_CHAIN."${config.peer-observer.node.bitcoind.chain}"
          )
        ];
        interfaces.${CONSTANTS.WIREGUARD_INTERFACE_NAME}.allowedTCPPorts = [
          # A nginx that proxies (and compresses, if possible) the connections between the webserver and node.
          CONSTANTS.NODE_TO_WEBSERVER_PORT
        ];
      };
    };

    services.tor = {
      enable = config.peer-observer.node.bitcoind.net.useTor;
      client.enable = true;
      settings.ControlPort = [ { port = 9051; } ];
    };

    services.i2pd = {
      enable = config.peer-observer.node.bitcoind.net.useI2P;
      settings = {
        sam = {
          enabled = true;
          address = "127.0.0.1";
          port = 7656;
        };
        # on by default since NixOS 26.11, but not needed by bitcoind
        http.enabled = false;
        httpproxy.enabled = false;
        socksproxy.enabled = false;
        # NixOS set these to false before 26.11, i2pd defaults to true
        ntcp2.published = false;
        ssu2.published = false;
      };
    };

    services.cjdns = {
      enable = config.peer-observer.node.bitcoind.net.useCJDNS;
      UDPInterface = {
        bind = "0.0.0.0:36468";
        # These are CJNDS peers I found to be working. However,
        # they might not be needed anymore with newer CJDNS versions..
        # due to better peer finding. If that's true, these can be removed.
        connectTo = {
          "107.170.57.34:63472" = {
            login = "public-peer";
            password = "ppm6j89mgvss7uvtntcd9scy6166mwb";
            peerName = "cord.ventricle.us";
            publicKey = "1xkf13m9r9h502yuffsq1cg13s5648bpxrtf2c3xcq1mlj893s90.k";
          };
          "81.6.2.165:56879" = {
            login = "theswissbay-peering-login";
            password = "rr1lsx8vvxq7m5107gvsn98gc2h2l54";
            peerName = "theswissbay.ch";
            publicKey = "nuvtkly8swgkwsyyjrv89f4y4y0w3x17w61twgsfh9zv1r87h060.k";
          };
        };
      };
    };

    assertions = [
      {
        assertion =
          config.peer-observer.node.peer-observer.extractors.ipc.enable
          == config.peer-observer.node.bitcoind.package.symlinkBitcoinNode;
        message = "ipc-extractor enabled, but bitcoin-node not symlinked on ${config.peer-observer.base.name}";
      }
    ];

    # Connects to every address a peer sends, without looking at it. Don't let
    # peers use this to reach the network of the host. Localhost has to stay
    # reachable, as NATS is there. This replaces the IPAddressAllow=any from
    # b10c-nix, which would win over IPAddressDeny=.
    systemd.services.peer-observer-tool-addr-connectivity-check =
      mkIf config.peer-observer.node.peer-observer.addrLookup
        {
          serviceConfig = {
            IPAddressAllow = lib.mkOverride 90 "localhost";
            IPAddressDeny = lib.mkOverride 90 [
              "0.0.0.0/8"
              "10.0.0.0/8"
              "100.64.0.0/10"
              "169.254.0.0/16"
              "172.16.0.0/12"
              "192.168.0.0/16"
              "224.0.0.0/4"
              "fc00::/7"
              "fe80::/10"
              "ff00::/8"
            ];
          };
        };

    services.peer-observer = {
      extractors = {
        dependOn = "bitcoind-mainnet";
        ebpf = {
          enable = true;
          bitcoindPIDFile = config.services.bitcoind.mainnet.pidFile;
          bitcoindPath = "${config.services.bitcoind.mainnet.package}/bin/bitcoind";
        };
        rpc = {
          enable = true;
          rpcHost = "127.0.0.1:${toString config.services.bitcoind.mainnet.rpc.port}";
          rpcUser = "rpc-extractor";
          rpcPass = CONSTANTS.RPC_EXTRACTOR_RPC_PASSWORD;
          metricsAddress = "127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_RPC_METRICS_PORT}";
        };
        p2p = {
          enable = true;
          p2pAddress = "127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_EXTRACTOR_P2P_PORT}";
          network =
            CONSTANTS.PEER_OBSERVER_EXTRACTOR_P2P_NETWORK_NAME_MAP."${config.peer-observer.node.bitcoind.chain
            }";
        };
        log = {
          enable = config.peer-observer.node.peer-observer.extractors.logs.enable;
          # bitcoind writes its debug.log into the chain's subdir of the
          # data dir ("" for mainnet, "signet/" for signet, ...), and the data
          # dir itself can be changed with bitcoind.dataDir. The log-extractor
          # follows this path with `tail -F`, which patiently waits for a file
          # that never shows up, so a wrong path here doesn't fail anything:
          # the extractor just stays silent.
          debugLog = "${config.services.bitcoind.mainnet.dataDir}/${
            CONSTANTS.BITCOIND_DATADIR_SUBDIR_BY_CHAIN."${config.peer-observer.node.bitcoind.chain}"
          }debug.log";
        };
        ipc = {
          enable = config.peer-observer.node.peer-observer.extractors.ipc.enable;
          metricsAddress = "127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_IPC_METRICS_PORT}";
          ipcSocket = "/run/bitcoind-mainnet/node.sock";
        };
      };

      tools = {
        metrics = {
          enable = true;
          metricsAddress = "127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_METRICS_PORT}";
        };

        addrConnectivity = {
          enable = config.peer-observer.node.peer-observer.addrLookup;
          metricsAddress = "127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_ADDRCONNECTIVITY_PORT}";
        };

        websocket = {
          enable = true;
          websocketAddress = "127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_WEBSOCKET_PORT}";
        };

        alerts = {
          enable = true;
        };

        # The attribute name is the archiver's --base-name and part of its unit
        # name. All instances share one output directory, since the archives are
        # separated by that prefix.
        archivers = lib.listToAttrs (
          map (variant: {
            name = archiverName variant.suffix;
            value = {
              enable = true;
              outputDir = "${CONSTANTS.PEER_OBSERVER_ARCHIVES_DIR}/";
              compressionLevel = variant.cfg.compressionLevel;
            }
            // variant.extra;
          }) enabledArchivers
        );
      };
    };

    systemd.services."bitcoind-banlist" =
      mkIf (config.peer-observer.node.bitcoind.banlistScript != null)
        {
          after = [ "bitcoind-mainnet.service" ];
          wantedBy = [ "multi-user.target" ];
          script = ''
            set -e
            shopt -s expand_aliases
            # -rpcwait retries until the RPC server is up and out of warmup
            # (e.g. "Loading block index…", which can take minutes on mainnet).
            alias bitcoin-cli="${
              config.services.bitcoind."mainnet".package
            }/bin/bitcoin-cli -rpcwait -rpcuser=$RPC_BAN_USER -rpcpassword=$RPC_BAN_PW"
            echo "Banlist script started"
            echo "Waiting for bitcoind to come online"

            echo "Currently banned IPs/Subnets:"
            bitcoin-cli listbanned
            echo ""

            echo "Clearing banned IPs/Subnets.."
            bitcoin-cli clearbanned
            echo ""

            echo "Banning IPs/Subnets.."
            ${config.peer-observer.node.bitcoind.banlistScript}

            echo "Now banned IPs/Subnets:"
            bitcoin-cli listbanned
            echo ""

            echo "Done"
          '';
          serviceConfig = hardening.defaults rpcClientSandbox // {
            # Not oneshot: waiting for bitcoind's warmup would otherwise hold up
            # boot and deploys.
            Type = "exec";
            Environment = "RPC_BAN_USER=ban RPC_BAN_PW=${CONSTANTS.BANLIST_RPC_PASSWORD}";
            DynamicUser = true;
          };
        };
    systemd.tmpfiles.rules =
      optionals config.peer-observer.node.bitcoind.addrmanSnapshots.enable [
        "d ${CONSTANTS.ADDRMAN_SNAPSHOTS_DIR} 755 ${RPC_SNAPSHOT_USER} ${RPC_SNAPSHOT_USER} -"
      ]
      ++ optionals config.peer-observer.node.bitcoind.peersDatSnapshots.enable [
        "d ${CONSTANTS.PEERS_DAT_SNAPSHOTS_DIR} 775 ${config.services.bitcoind.mainnet.user} ${config.services.bitcoind.mainnet.group} -"
      ]
      ++ optionals config.peer-observer.node.bitcoind.peerinfoSnapshots.enable [
        "d ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR} 755 ${RPC_SNAPSHOT_USER} ${RPC_SNAPSHOT_USER} -"
      ];

    users.users.${RPC_SNAPSHOT_USER} = {
      isSystemUser = true;
      group = RPC_SNAPSHOT_USER;
      description = "Takes snapshots over the Bitcoin Core RPC interface";
    };
    users.groups.${RPC_SNAPSHOT_USER} = { };

    systemd.services."addrman-snapshot" =
      mkIf config.peer-observer.node.bitcoind.addrmanSnapshots.enable
        {
          after = [ "bitcoind-mainnet.service" ];
          script = ''
            set -e
            shopt -s expand_aliases
            alias bitcoin-cli="${config.services.bitcoind.mainnet.package}/bin/bitcoin-cli -rpcuser=addrman-snapshot -rpcpassword=${CONSTANTS.ADDRMAN_SNAPSHOTS_RPC_PASSWORD}"
            # The snapshots can be taken multiple times a day (see onCalendar), so
            # the timestamp needs to be more granular than a date. UTC, to not
            # depend on the node's timezone.
            DATE=$(date -u +%Y%m%dT%H%M%SZ)
            SNAPSHOT="${CONSTANTS.ADDRMAN_SNAPSHOTS_DIR}/addrman-$DATE-${config.peer-observer.base.name}.json.zst"
            # -f: a second run within the same second (e.g. a manual start
            # racing the timer) gets the same name. It replaces the other
            # snapshot instead of failing, as zstd refuses to overwrite.
            bitcoin-cli getrawaddrman | ${pkgs.zstd}/bin/zstd -19 -f -o "$SNAPSHOT"
            find ${CONSTANTS.ADDRMAN_SNAPSHOTS_DIR} -name "addrman-*.json.zst" \
              -mtime +${toString config.peer-observer.node.bitcoind.addrmanSnapshots.snapshotsToKeep} \
              -delete
          '';
          serviceConfig = hardening.defaults rpcClientSandbox // {
            Type = "oneshot";
            User = RPC_SNAPSHOT_USER;
            Group = RPC_SNAPSHOT_USER;
            ReadWritePaths = [ CONSTANTS.ADDRMAN_SNAPSHOTS_DIR ];
            # nginx serves the snapshots
            UMask = "0022";
          };
        };

    systemd.timers."addrman-snapshot" =
      mkIf config.peer-observer.node.bitcoind.addrmanSnapshots.enable
        {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = config.peer-observer.node.bitcoind.addrmanSnapshots.onCalendar;
            Persistent = true;
          };
        };

    systemd.services."peers-dat-snapshot" =
      mkIf config.peer-observer.node.bitcoind.peersDatSnapshots.enable
        {
          after = [ "bitcoind-mainnet.service" ];
          script = ''
            set -e
            # Bitcoin Core writes peers.dat atomically (write to peers.dat.new,
            # then rename) every 15 minutes, so copying it here is safe. The
            # snapshot is at most 15 minutes stale.
            # The snapshots can be taken multiple times a day (see onCalendar), so
            # the timestamp needs to be more granular than a date. UTC, to not
            # depend on the node's timezone.
            DATE=$(date -u +%Y%m%dT%H%M%SZ)
            PEERS_DAT="${config.services.bitcoind.mainnet.dataDir}/${
              CONSTANTS.BITCOIND_DATADIR_SUBDIR_BY_CHAIN."${config.peer-observer.node.bitcoind.chain}"
            }peers.dat"
            SNAPSHOT="${CONSTANTS.PEERS_DAT_SNAPSHOTS_DIR}/peers-$DATE-${config.peer-observer.base.name}.dat.zst"
            # Read peers.dat via stdin (rather than passing it as a file
            # argument) so the compressed output gets default permissions
            # instead of inheriting peers.dat's restrictive 0600 mode, which
            # would stop nginx from serving it. The open fd also gives us a
            # consistent point-in-time read even if bitcoind rewrites the file.
            # -f: see the addrman snapshot above.
            ${pkgs.zstd}/bin/zstd -19 -f -o "$SNAPSHOT" < "$PEERS_DAT"
            # Keep the newest snapshots, delete the rest. Pruning by count
            # rather than by age keeps the retention independent of
            # `onCalendar`, which decides how fast they pile up.
            find ${CONSTANTS.PEERS_DAT_SNAPSHOTS_DIR} -maxdepth 1 -type f \
              -name "peers-*.dat.zst" -printf '%T@\t%p\n' \
              | sort -rn \
              | tail -n +${
                toString (config.peer-observer.node.bitcoind.peersDatSnapshots.snapshotsToKeep + 1)
              } \
              | while IFS="$(printf '\t')" read -r _mtime path; do
                  echo "deleting $path, over the ${toString config.peer-observer.node.bitcoind.peersDatSnapshots.snapshotsToKeep} snapshot limit"
                  rm -f -- "$path"
                done
          '';
          serviceConfig = hardening.defaults (hardening.sandbox // hardening.offline) // {
            Type = "oneshot";
            # only bitcoind's user can read peers.dat
            User = config.services.bitcoind.mainnet.user;
            Group = config.services.bitcoind.mainnet.group;
            ProtectHome = hardening.protectHomeFor config.services.bitcoind.mainnet.dataDir;
            ReadWritePaths = [ CONSTANTS.PEERS_DAT_SNAPSHOTS_DIR ];
            # nginx serves the snapshots
            UMask = "0022";
          };
        };

    systemd.timers."peers-dat-snapshot" =
      mkIf config.peer-observer.node.bitcoind.peersDatSnapshots.enable
        {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = config.peer-observer.node.bitcoind.peersDatSnapshots.onCalendar;
            Persistent = true;
          };
        };

    systemd.services."peerinfo-snapshot" =
      mkIf config.peer-observer.node.bitcoind.peerinfoSnapshots.enable
        {
          after = [ "bitcoind-mainnet.service" ];
          script = ''
            set -e
            shopt -s expand_aliases
            alias bitcoin-cli="${config.services.bitcoind.mainnet.package}/bin/bitcoin-cli -rpcuser=peerinfo-snapshot -rpcpassword=${CONSTANTS.PEERINFO_SNAPSHOTS_RPC_PASSWORD}"
            # Unlike the addrman snapshots, these are taken multiple times a day,
            # so the timestamp needs to be more granular than a date. UTC, to not
            # depend on the node's timezone.
            DATE=$(date -u +%Y%m%dT%H%M%SZ)
            SNAPSHOT="${CONSTANTS.PEERINFO_SNAPSHOTS_DIR}/peerinfo-$DATE-${config.peer-observer.base.name}.json.zst"
            # -f: see the addrman snapshot above.
            bitcoin-cli getpeerinfo | ${pkgs.zstd}/bin/zstd -19 -f -o "$SNAPSHOT"
            # Keep the newest snapshots, delete the rest. Pruning by count
            # rather than by age keeps the retention independent of
            # `onCalendar`, which decides how fast they pile up.
            find ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR} -maxdepth 1 -type f \
              -name "peerinfo-*.json.zst" -printf '%T@\t%p\n' \
              | sort -rn \
              | tail -n +${
                toString (config.peer-observer.node.bitcoind.peerinfoSnapshots.snapshotsToKeep + 1)
              } \
              | while IFS="$(printf '\t')" read -r _mtime path; do
                  echo "deleting $path, over the ${toString config.peer-observer.node.bitcoind.peerinfoSnapshots.snapshotsToKeep} snapshot limit"
                  rm -f -- "$path"
                done
          '';
          serviceConfig = hardening.defaults rpcClientSandbox // {
            Type = "oneshot";
            User = RPC_SNAPSHOT_USER;
            Group = RPC_SNAPSHOT_USER;
            ReadWritePaths = [ CONSTANTS.PEERINFO_SNAPSHOTS_DIR ];
            # nginx serves the snapshots
            UMask = "0022";
          };
        };

    systemd.timers."peerinfo-snapshot" =
      mkIf config.peer-observer.node.bitcoind.peerinfoSnapshots.enable
        {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = config.peer-observer.node.bitcoind.peerinfoSnapshots.onCalendar;
            Persistent = true;
          };
        };

    # The peer-observer module creates the archive directory as 0770
    # peerobserver:peerobserver, so nginx needs to be in the group to serve the
    # directory listing and the files themselves.
    users.users.nginx.extraGroups = lib.optional anyArchiverEnabled "peerobserver";

    # The archiver rotates on file size and never deletes anything, so keep each
    # instance inside its own disk budget. Deleting the newest file is skipped,
    # since that is the one the archiver is currently writing to.
    systemd.services."peer-observer-archive-prune" = mkIf anyArchiverEnabled {
      script = ''
        set -eu

        prune() {
          prefix="$1"
          budget="$2"
          total=0
          kept=0
          find ${CONSTANTS.PEER_OBSERVER_ARCHIVES_DIR} -maxdepth 1 -type f \
            -name "$prefix.*.bin*" -printf '%T@\t%s\t%p\n' \
            | sort -rn \
            | while IFS="$(printf '\t')" read -r _mtime size path; do
                total=$((total + size))
                kept=$((kept + 1))
                if [ "$kept" -gt 1 ] && [ "$total" -gt "$budget" ]; then
                  echo "deleting $path, over the $budget byte budget for $prefix"
                  rm -f -- "$path"
                fi
              done
        }

        ${lib.concatMapStringsSep "\n" (
          variant:
          "prune ${lib.escapeShellArg (archiverName variant.suffix)} ${toString variant.cfg.maxArchiveSize}"
        ) enabledArchivers}
      '';
      serviceConfig = hardening.defaults (hardening.sandbox // hardening.offline) // {
        Type = "oneshot";
        User = "peerobserver";
        Group = "peerobserver";
        ReadWritePaths = [ CONSTANTS.PEER_OBSERVER_ARCHIVES_DIR ];
      };
    };

    systemd.timers."peer-observer-archive-prune" = mkIf anyArchiverEnabled {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        Persistent = true;
      };
    };

    services.bitcoind-profiling = mkIf config.peer-observer.node.samply-continuous-profiling {
      enable = true;
      package = config.peer-observer.base.b10c-pkgs.samply;
      nodeName = config.peer-observer.base.name;
    };

    services.nginx = {
      enable = true;
      recommendedGzipSettings = true;
      recommendedOptimisation = true;

      # This virtual host is exposed to the webserver(s). We use this to
      # explicitly limit what the webserver has access to on the node.
      virtualHosts."node-to-webserver-interface" = {
        listen = [
          {
            addr = "${config.peer-observer.base.wireguard.ip}";
            port = CONSTANTS.NODE_TO_WEBSERVER_PORT;
          }
        ];

        locations = {

          # access to the Bitcoin Core RPC interface
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_BITCOIND_RPC}" = {
            proxyPass = "http://127.0.0.1:${toString config.services.bitcoind.mainnet.rpc.port}";
            extraConfig = ''
              # Turn off some optimizations that don't work for some RPC clients.
              proxy_buffering on;
              proxy_request_buffering on;
              chunked_transfer_encoding off;
            '';
          };

          # access to debug logs the node hasn't deleted yet.
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_DEBUG_LOGS}" = {
            alias = "${CONSTANTS.DEBUG_LOGS_DIR}/";
            extraConfig = ''
              autoindex on;
              autoindex_exact_size off;
            '';
          };

          # access to addrman snapshots the node hasn't deleted yet.
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_ADDRMAN_SNAPSHOTS}" =
            mkIf config.peer-observer.node.bitcoind.addrmanSnapshots.enable
              {
                alias = "${CONSTANTS.ADDRMAN_SNAPSHOTS_DIR}/";
                extraConfig = ''
                  autoindex on;
                  autoindex_exact_size off;
                '';
              };

          # access to peers.dat snapshots the node hasn't deleted yet.
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEERS_DAT_SNAPSHOTS}" =
            mkIf config.peer-observer.node.bitcoind.peersDatSnapshots.enable
              {
                alias = "${CONSTANTS.PEERS_DAT_SNAPSHOTS_DIR}/";
                extraConfig = ''
                  autoindex on;
                  autoindex_exact_size off;
                '';
              };

          # access to getpeerinfo snapshots the node hasn't deleted yet.
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEERINFO_SNAPSHOTS}" =
            mkIf config.peer-observer.node.bitcoind.peerinfoSnapshots.enable
              {
                alias = "${CONSTANTS.PEERINFO_SNAPSHOTS_DIR}/";
                extraConfig = ''
                  autoindex on;
                  autoindex_exact_size off;
                '';
              };

          # access to peer-observer archives the node hasn't pruned yet.
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_ARCHIVES}" = mkIf anyArchiverEnabled {
            alias = "${CONSTANTS.PEER_OBSERVER_ARCHIVES_DIR}/";
            extraConfig = ''
              autoindex on;
              autoindex_exact_size off;
            '';
          };

          # access to samply profile files the node hasn't deleted yet.
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PROFILING}" =
            mkIf config.peer-observer.node.samply-continuous-profiling
              {
                alias = "${config.services.bitcoind-profiling.outputDir}/";
                extraConfig = ''
                  autoindex on;
                  autoindex_exact_size off;
                '';
              };

          # access to the peer-observer websocket tool
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_WEBSOCKET_TOOL}" = {
            proxyPass = "http://127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_WEBSOCKET_PORT}/";
            proxyWebsockets = true;
          };

          # access to the peer-observer metrics tool
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_METRICS_TOOL}" = {
            proxyPass = "http://127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_METRICS_PORT}/metrics";
          };

          # access to the metrics by the peer-observer address connectivity tool
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_ADDRESSCONNECTIVITY_TOOL}" =
            mkIf config.peer-observer.node.peer-observer.addrLookup
              {
                proxyPass = "http://127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_ADDRCONNECTIVITY_PORT}/metrics";
              };

          # access to the peer-observer rpc-extractor metrics
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_RPC_EXTRACTOR_METRICS}" = {
            proxyPass = "http://127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_RPC_METRICS_PORT}/metrics";
          };

          # access to the peer-observer ipc-extractor metrics
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_IPC_EXTRACTOR_METRICS}" = {
            proxyPass = "http://127.0.0.1:${toString CONSTANTS.PEER_OBSERVER_TOOL_IPC_METRICS_PORT}/metrics";
          };

          # access to the /metrics endpoint of the node-exporter tool.
          # Note: we don't want to give access to other paths on the node-exporter as they expose
          # sensitive information that we don't need to expose.
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PROMETHEUS_EXPORTER_NODE}" = {
            proxyPass = "http://127.0.0.1:${toString config.services.prometheus.exporters.node.port}/metrics";
          };

          # access to the /metrics endpoint of the wireguard-exporter tool.
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PROMETHEUS_EXPORTER_WIREGUARD}" = {
            proxyPass = "http://127.0.0.1:${toString config.services.prometheus.exporters.wireguard.port}/metrics";
          };

          # access to the /metrics endpoint of the process-exporter tool.
          "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PROMETHEUS_EXPORTER_PROCESS}" = {
            proxyPass = "http://127.0.0.1:${toString config.services.prometheus.exporters.process.port}/metrics";
          };

        };
      };
    };

    # A process exporter for bitcoind. Exports the time spent in the different bitcoind threads.
    services.prometheus.exporters.process = {
      enable = true;
      listenAddress = "127.0.0.1";
      settings.process_names = [
        # Remove nix store path from process name
        {
          comm = [ "bitcoind" ];
          name = "{{.Matches.Wrapped}} {{ .Matches.Args }}";
          cmdline = [ "^/nix/store[^ ]*/(?P<Wrapped>[^ /]*) (?P<Args>.*)" ];
        }
      ];
    };

    # The "root" user can use bitcoin-cli directly.
    programs.bash.shellAliases = {
      "bitcoin-cli" =
        "${config.services.bitcoind.mainnet.package}/bin/bitcoin-cli -rpccookiefile=${config.services.bitcoind.mainnet.dataDir}/.cookie";
    };

    environment.systemPackages = [
      # the peer-observer tools and extractors as packages
      # e.g. `$ logger`
      config.peer-observer.base.b10c-pkgs.peer-observer
    ];

  };

}
