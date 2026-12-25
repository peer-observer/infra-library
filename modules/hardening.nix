# Systemd sandboxing shared by the units of this library.
#
# `systemd-analyze security <unit>` shows what a unit can still do. The
# integration test keeps an upper limit on the score of every unit listed in
# there, and checks which processes run as root.
{ lib }:

rec {
  # For units defined in this library: every setting can be changed with a plain
  # definition, e.g. from a host's extraConfig.
  defaults = lib.mapAttrs (_: lib.mkDefault);

  # For units defined in nixpkgs or b10c-nix, which set some of these options
  # already. This replaces their values (also the lists, which would be merged
  # otherwise). Changing one of these takes a lib.mkForce.
  overrides = lib.mapAttrs (_: lib.mkOverride 90);

  # Everything a unit doesn't need by default. Units loosen what they need.
  sandbox = {
    NoNewPrivileges = true;
    CapabilityBoundingSet = "";
    AmbientCapabilities = "";

    # The file system is read-only, except for what's in ReadWritePaths.
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    UMask = "0077";

    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectProc = "invisible";
    ProcSubset = "pid";

    PrivateUsers = true;
    PrivateMounts = true;
    PrivateIPC = true;
    RemoveIPC = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;

    SystemCallArchitectures = "native";
    SystemCallFilter = systemCalls;
    # Fail the system call instead of killing the process.
    SystemCallErrorNumber = "EPERM";
  };

  # The ProtectHome= setting for a unit that needs `path`: hide the home
  # directories, unless the path is in one.
  protectHomeFor =
    path:
    if
      lib.any (home: lib.hasPrefix "${home}/" path) [
        "/home"
        "/root"
      ]
    then
      "read-only"
    else
      true;

  systemCalls = [
    "@system-service"
    "~@privileged @resources"
  ];

  # For units that run bitcoind or bitcoin-cli from `package`. LeakSanitizer
  # ptraces its own process when it exits, and the sanitizers restart the process
  # without ASLR, if it gets in their way.
  allowSanitizers =
    package: settings:
    if package.sanitizersAddressUndefined || package.sanitizersThread then
      settings
      // {
        SystemCallFilter = settings.SystemCallFilter ++ [ "@debug personality" ];
        LockPersonality = false;
      }
    else
      settings;

  # No network at all, not even localhost.
  offline = {
    PrivateNetwork = true;
    RestrictAddressFamilies = "none";
    IPAddressDeny = "any";
  };

  # Only talks to other services on this host.
  localhostOnly = {
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
    ];
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
  };
}
