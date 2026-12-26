{
  nixpkgs,
  peer-observer-infra-library,
  system,
  ...
}:

let

  pkgs = import nixpkgs { inherit system; };
  lib = pkgs.lib;

  CONSTANTS = peer-observer-infra-library.constants;

  infraConfig = import ./test-infra.nix { inherit system peer-observer-infra-library; };

  nodeMachines = lib.mapAttrs (name: nodeConfig: {
    imports = peer-observer-infra-library.mkModules nodeConfig.extraModules;
    config = peer-observer-infra-library.mkNodeConfig name nodeConfig infraConfig;
  }) infraConfig.nodes;

  webserverMachines = lib.mapAttrs (name: webConfig: {
    imports = peer-observer-infra-library.mkModules webConfig.extraModules;
    config = peer-observer-infra-library.mkWebConfig name webConfig infraConfig;
  }) infraConfig.webservers;

  allMachines = nodeMachines // webserverMachines;

in

pkgs.testers.runNixOSTest {
  name = "test";

  nodes = allMachines;

  testScript = ''
    import time
    import json

    def assert_log(expected, output, negated=False):
      print(f"asserting that '{expected}' is in output..")
      print(f"output: {output}")
      result = expected in output
      if negated:
        result = not result
      if not result:
        print(f"ASSERT: expected is {"" if negated else "not "}in output!")
      assert result

    BITCOIN_CLI = "${pkgs.bitcoind}/bin/bitcoin-cli -rpcport=${toString CONSTANTS.BITCOIND_RPC_PORT} -datadir=/var/lib/bitcoind-mainnet/regtest"
    NODE_WIREGUARD_IPS = {
      "node1": "${infraConfig.nodes.node1.wireguard.ip}",
      "node2": "${infraConfig.nodes.node2.wireguard.ip}",
    }
    FULL_ACCESS = "http://127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}"
    LIMITED_ACCESS = "http://127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_LIMITED_ACCESS_PORT}"
    WEBSOCAT = "${pkgs.websocat}/bin/websocat"
    JQ = "${pkgs.jq}/bin/jq"

    def http_code(machine, url, extra_args=""):
      command = f"curl -s -o /dev/null -w '%{{http_code}}' --max-time 10 {extra_args} {url}"
      code = machine.succeed(command).strip()
      print(f"{command}: {code}")
      return code

    def check_bitcoind_rpc_connectivity():
      print("check that the Bitcoin RPC port is NOT reachable")
      node1.wait_for_closed_port(${toString CONSTANTS.BITCOIND_RPC_PORT}, addr="node1", timeout=10)
      node2.wait_for_closed_port(${toString CONSTANTS.BITCOIND_RPC_PORT}, addr="node2", timeout=10)

      print("check that web1 can reach the bitcoind RPC on node1 via wireguard")
      command = "curl ${infraConfig.nodes.node1.wireguard.ip}:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}${CONSTANTS.NODE_TO_WEBSERVER_PATH_BITCOIND_RPC}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("JSONRPC server handles only POST requests", output)

    def check_peer_observer_metrics_tool():
      # Give the metrics tool a few seconds to start up
      time.sleep(4)

      print("check peer-observer-metrics-tool metrics")
      # fetching node2 here since it has an inbound connection from node1
      command = "curl ${infraConfig.nodes.node2.wireguard.ip}:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_METRICS_TOOL}"
      output = web1.succeed(command)
      print(f"{command}: {output}")

      assert_log("peerobserver_runtime_start_timestamp ", output)
      assert_log("peerobserver_runtime_start_timestamp 0", output, negated=True)

      print("check that the ebpf-extractor works..")
      assert_log("peerobserver_validation_block_connected_latest_height 20", output)

      print("check that the rpc-extractor works..")
      assert_log("peerobserver_rpc_blockchaininfo_pruned 1", output)
      assert_log("peerobserver_rpc_peer_info_num_peers 1", output)

      print("check that the ipc-extractor works..")
      assert_log("peerobserver_ipc_block_tip_height 20", output)

    def check_fork_observer():
      web1.wait_for_unit("fork-observer.service")
      print("wait for fork-observer to do its first getchaintips query..")
      # It first tries to fetch the version 5x and waits 10s...
      # See https://github.com/0xB10C/fork-observer/issues/107
      time.sleep(60)
      print("check for limited (public) fork-observer on web1")
      command = "curl 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_LIMITED_ACCESS_PORT}/forks/api/networks.json"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log('{"networks":[{"id":1,"name":"regtest","slug":"regtest","description":"  fork-observer attached to peer-observer nodes"}]}', output)
      command = "curl 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_LIMITED_ACCESS_PORT}/forks/api/1/data.json"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("0fc83a94-3eee-44c2-87b4-441638dd75ac", output)
      assert_log("09b318bd-fb84-48b3-9984-5f60ebddf864", output)
      assert_log('"status":"active","height":20', output)

    def check_for_wireguard():
      print("waiting for wireguard-${CONSTANTS.WIREGUARD_INTERFACE_NAME}.service on node1, node2, web1")
      node1.wait_for_unit("wireguard-${CONSTANTS.WIREGUARD_INTERFACE_NAME}.service")
      node2.wait_for_unit("wireguard-${CONSTANTS.WIREGUARD_INTERFACE_NAME}.service")
      web1.wait_for_unit("wireguard-${CONSTANTS.WIREGUARD_INTERFACE_NAME}.service")
      # web2 doesn't have a wireguard interface as it's "setup = true;"

    def check_ssh():
      print("checking sshd only accepts public keys")
      for machine in [node1, web1]:
        output = machine.succeed("sshd -T").lower()
        assert_log("passwordauthentication no", output)
        assert_log("kbdinteractiveauthentication no", output)
        assert_log("permitrootlogin no", output)

    def check_for_index_on_webserver():
      print("check for index.html.nix on web1")
      web1.wait_for_unit("nginx.service")
      command = "curl 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("""${infraConfig.nodes.node1.description}""", output)
      assert_log("""${infraConfig.nodes.node2.description}""", output)

    def check_for_addrman_observer_on_webserver():
      # without trailing slash
      command = "curl 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/addrman"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("302 Found", output)

      # with trailing slash
      command = "curl 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/addrman/"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("addrman-observer", output)

    def check_nix_daemon():
      print("checking services can't use the Nix daemon, but the admin can")
      command = "NIX_REMOTE=daemon nix-store -q --hash /run/current-system"
      node1.fail(f"runuser -u nobody -- env HOME=/var/empty {command}")
      node1.succeed(f"su ${infraConfig.global.admin.username} -c '{command}'")

    def wait_until_nodes_connected():
      bitcoin_cli = BITCOIN_CLI
      print("wait until the two nodes are connected")
      command = bitcoin_cli + " getpeerinfo | jq 'select(. | length >= 1) // error(\"Array length is not >= 1\")'"
      node2.wait_until_succeeds(command, 70)

      command = bitcoin_cli + " getpeerinfo | jq '. | length'"
      peers = node2.succeed(command)
      print(f"node2 has {peers} peer(s)")

      print("mine a few blocks on node2")
      command = bitcoin_cli + " generatetoaddress 20 bcrt1qs758ursh4q9z627kt3pp5yysm78ddny6txaqgw"
      node2.succeed(command)

      # give nodes a bit of time to sync
      time.sleep(4)

    def check_bitcoind_p2p_port_reachable():
      print("from node1, check if node2's Bitcoin node P2P port is reachable and vice-versa")
      node1.wait_for_open_port(${toString infraConfig.nodes.node2.bitcoind.customPort}, addr="node2", timeout=60);
      node2.wait_for_open_port(${
        toString CONSTANTS.BITCOIND_P2P_PORT_BY_CHAIN."${infraConfig.nodes.node1.bitcoind.chain}"
      }, addr="node1", timeout=60);

    def check_node_webserver_interface():
      # create a fake log file on both nodes so that the nginx returns something
      node1.succeed("mkdir -p ${CONSTANTS.DEBUG_LOGS_DIR}")
      node1.succeed("touch ${CONSTANTS.DEBUG_LOGS_DIR}/fake-log.debug.gz")
      node2.succeed("mkdir -p ${CONSTANTS.DEBUG_LOGS_DIR}")
      node2.succeed("touch ${CONSTANTS.DEBUG_LOGS_DIR}/fake-log.debug.gz")

      print("check that web1 can access the exposed webserver paths on the nodes")
      for name, node in NODE_WIREGUARD_IPS.items():
        web1.wait_for_open_port(${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}, addr=node, timeout=10);
        paths = ${builtins.toJSON CONSTANTS.NODE_TO_WEBSERVER_PATHS}
        for path in paths:
          print(f"checking path={path} on node={name} ({node})")
          extra_args = ""
          if path == "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_WEBSOCKET_TOOL}":
            extra_args = "-H 'Connection: upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Key: peerobservertest' -H 'Sec-WebSocket-Version: 13'"
          command = f"curl -s -I -X GET {extra_args} {node}:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}{path} || true"

          output = web1.succeed(command)
          print(f"{command}: {output}")
          match path:
            case "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_WEBSOCKET_TOOL}":
              assert_log("HTTP/1.1 101 Switching Protocols", output)
            case "${CONSTANTS.NODE_TO_WEBSERVER_PATH_BITCOIND_RPC}":
              # Bitcoin Core RPC doesn't like HEAD requests, but that's fine as it means: Bitcoin Core is reachable
              assert_log("HTTP/1.1 405 Method Not Allowed", output)
            case "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_ADDRESSCONNECTIVITY_TOOL}" if name == "node2":
              # node2 has addrLookup turned off, so there's nothing to proxy to
              assert_log("HTTP/1.1 404 Not Found", output)
            case _:
              assert_log("HTTP/1.1 200 OK", output)

      print("check that the node-to-webserver interface only listens on the wireguard IP")
      # node2 has no wireguard tunnel to node1, only the LAN between them
      node2.fail("curl -s --max-time 5 http://node1:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}${CONSTANTS.NODE_TO_WEBSERVER_PATH_DEBUG_LOGS}")

    def check_samply_continuous_profiling():
      print("waiting for bitcoind-profiling.service on node1")
      node1.wait_for_unit("bitcoind-profiling.service")

      print("waiting for samply to produce a profile file in /data/profiling on node1")
      # node1's extraConfig overrides the capture duration to 5s, so the first
      # file should land within a few seconds of the service starting.
      node1.wait_until_succeeds(
        "ls /data/profiling/bitcoind-*-node1.json.gz",
        timeout=120,
      )

      output = node1.succeed("ls -la /data/profiling/")
      print(f"profile dir contents: {output}")

      filename = node1.succeed(
        "ls /data/profiling/bitcoind-*-node1.json.gz | head -1"
      ).strip()
      print(f"checking that {filename} is non-empty")
      size = int(node1.succeed(f"stat -c '%s' {filename}").strip())
      print(f"profile file size: {size} bytes")
      assert size > 0, f"profile file {filename} is empty"

      print("verifying filename format: bitcoind-YYYYMMDD-HHMMSS-node1.json.gz")
      import re
      basename = filename.split("/")[-1]
      assert re.match(r"^bitcoind-\d{8}-\d{6}-node1\.json\.gz$", basename), \
        f"unexpected profile filename: {basename}"

      print("verifying node2 (samply-continuous-profiling=false) has no profile files")
      node2.fail("ls /data/profiling/bitcoind-*.json.gz")

      print("checking webserver can fetch a profile file from node1 via wireguard")
      profile_name = node1.succeed(
        "ls /data/profiling/bitcoind-*-node1.json.gz | head -1 | xargs basename"
      ).strip()
      command = f"curl -s -I ${infraConfig.nodes.node1.wireguard.ip}:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}${CONSTANTS.NODE_TO_WEBSERVER_PATH_PROFILING}{profile_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

      print("checking the FULL_ACCESS frontend proxies a profile file from node1")
      command = f"curl -s -I 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/samply-profiling/node1/{profile_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

      print("checking the FULL_ACCESS frontend serves an autoindex listing for node1")
      command = "curl -s 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/samply-profiling/node1/"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log(profile_name, output)

      # node2 has samply-continuous-profiling=false, so it gets neither a
      # profiling location on the webserver nor a button on the index page.
      print("checking node2 has no profiling endpoint on the FULL_ACCESS frontend")
      command = "curl -s -o /dev/null -w '%{http_code}' 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/samply-profiling/node2/"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert output.strip() == "404", f"expected 404 for node2, got {output!r}"

      print("checking the index page links the profiles of node1 only")
      command = "curl -s 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}"
      output = web1.succeed(command)
      assert_log("/samply-profiling/node1/", output)
      assert "/samply-profiling/node2/" not in output, (
        "node2 must not have a samply profiles button"
      )

      print("triggering bitcoind-profiling-cleanup.service on node1")
      node1.succeed("systemctl start bitcoind-profiling-cleanup.service")

    def check_debug_log_rotation():
      """Tests the hourly SIGHUP-based debug.log rotation: each run renames the
      live log aside, has bitcoind reopen a fresh one via SIGHUP, and appends the
      compressed chunk to a per-day gzip archive staged next to debug.log in the
      bitcoind data dir. A day's archive is only published to the served/rcloned
      DEBUG_LOGS_DIR once it is finalized (we've rolled into the next day), so a
      half-finished day is never exposed. node1 has detailedLogging enabled
      (logsToKeep=2) and runs on regtest, so debug.log lives in the regtest/
      subdir."""
      import re

      # In-progress archives are staged next to debug.log in the data dir.
      staging = "/var/lib/bitcoind-mainnet/regtest"
      served = "${CONSTANTS.DEBUG_LOGS_DIR}"
      debug_log = f"{staging}/debug.log"
      bitcoin_cli = BITCOIN_CLI
      gzip = "${pkgs.gzip}/bin/gzip"
      zcat = "${pkgs.gzip}/bin/zcat"
      # Mining forces bitcoind to emit log lines (so debug.log has content and
      # bitcoind acts on a pending SIGHUP reopen). Runs after the height-
      # sensitive checks, so extra blocks here are harmless.
      mine = bitcoin_cli + " generatetoaddress 1 bcrt1qs758ursh4q9z627kt3pp5yysm78ddny6txaqgw"
      rotate = "systemctl start bitcoind-debug-log-rotate.service"

      print("checking the hourly rotation timer is active on node1")
      node1.wait_for_unit("bitcoind-debug-log-rotate.timer")

      print("verifying the log-extractor fifo pipe follows with `tail -F` (rotation-safe)")
      execstart = node1.succeed(
        "systemctl show peer-observer-log-extractor-fifo-pipe.service --property=ExecStart"
      )
      print(execstart)
      assert_log("tail -F", execstart)
      assert "tail -f " not in execstart, "fifo pipe still uses inode-following `tail -f`"
      # `tail -F` waits forever for a file that doesn't exist, so following the
      # wrong path keeps both log-extractor units active while no log line ever
      # reaches the extractor. node1 is on regtest: the path has to include the
      # chain's subdir (see issue #126).
      assert_log(f"tail -F {debug_log} >", execstart)

      print("waiting for bitcoind's debug.log to exist on node1")
      node1.wait_until_succeeds(f"test -f {debug_log}", timeout=60)
      node1.succeed(mine)
      old_inode = node1.succeed(f"stat -c %i {debug_log}").strip()
      print(f"debug.log inode before rotation: {old_inode}")

      print("triggering bitcoind-debug-log-rotate.service (first run)")
      node1.succeed(rotate)

      print("checking the current day's chunk lands in STAGING, not the served dir")
      staged = node1.succeed(f"ls {staging}/debug.log-*-node1.gz | head -1").strip()
      basename = staged.split("/")[-1]
      print(f"staged archive: {basename}")
      assert re.match(r"^debug\.log-\d{8}-node1\.gz$", basename), \
        f"unexpected archive name: {basename}"
      # The archive is dated with `date -d '1 hour ago'`, which is always today
      # or yesterday; this locks in the day-boundary-safe naming (a 00:00 run
      # files the previous day's lines under the previous day).
      file_date = basename[len("debug.log-"):len("debug.log-") + 8]
      today = node1.succeed("date +%Y%m%d").strip()
      yesterday = node1.succeed("date -d yesterday +%Y%m%d").strip()
      assert file_date in (today, yesterday), \
        f"archive date {file_date} is neither today {today} nor yesterday {yesterday}"
      print("checking the unfinished current day is NOT yet in the served/rcloned dir")
      node1.fail(f"ls {served}/debug.log-*-node1.gz")

      print("checking the staged archive is a valid gzip and decompresses to log content")
      node1.succeed(f"{gzip} -t {staged}")
      contents = node1.succeed(f"{zcat} {staged}")
      assert len(contents) > 0, "staged archive decompressed to empty output"

      print("checking bitcoind reopened a fresh debug.log after SIGHUP (new inode)")
      node1.succeed(mine)
      node1.wait_until_succeeds(f"test -f {debug_log}", timeout=30)
      new_inode = node1.succeed(f"stat -c %i {debug_log}").strip()
      print(f"debug.log inode after rotation: {new_inode}")
      assert new_inode != old_inode, \
        f"debug.log inode unchanged ({old_inode}); bitcoind did not reopen after SIGHUP"

      print("second rotation appends another gzip member to the same staged day file")
      size1 = int(node1.succeed(f"stat -c %s {staged}").strip())
      node1.succeed(mine)
      node1.succeed(rotate)
      node1.succeed(f"{gzip} -t {staged}")  # still valid as a multi-member gzip
      size2 = int(node1.succeed(f"stat -c %s {staged}").strip())
      assert size2 > size1, \
        f"staged archive did not grow on the second rotation ({size1} -> {size2}); append/concat broken"
      print("checking the current day is still NOT published to the served dir")
      node1.fail(f"ls {served}/debug.log-*-node1.gz")

      print("checking a completed (older) day gets finalized to the served dir")
      # Stage a file for an earlier day; the next run's accumulating day differs
      # from it, so it must be published to the served/rcloned dir and removed
      # from staging, while the current day's file stays put.
      finalized = f"{served}/debug.log-20200101-node1.gz"
      old_staged = f"{staging}/debug.log-20200101-node1.gz"
      node1.succeed(f"install -m644 {staged} {old_staged}")
      node1.succeed(mine)
      node1.succeed(rotate)
      node1.succeed(f"test -f {finalized}")            # published
      node1.fail(f"test -e {old_staged}")              # removed from staging
      node1.succeed(f"test -f {staged}")               # current day still staged
      node1.succeed(f"{gzip} -t {finalized}")          # published file is a valid gzip

      print("checking retention deletes published archives older than logsToKeep (2) days")
      old_archive = f"{served}/debug.log-20200102-node1.gz"
      node1.succeed(f"install -m644 {staged} {old_archive}")
      node1.succeed(f"touch -d '30 days ago' {old_archive}")
      node1.succeed(mine)
      node1.succeed(rotate)
      node1.fail(f"test -e {old_archive}")
      print("checking the freshly-finalized archive survived retention")
      node1.succeed(f"test -f {finalized}")

      print("checking the log-extractor kept following the rotated log")
      node1.succeed("systemctl is-active peer-observer-log-extractor-fifo-pipe.service")
      node1.succeed("systemctl is-active peer-observer-log-extractor.service")

    def check_bitcoind_no_restart_on_crash():
      """Regression test for infra-library issue #190: after a crash/OOM-kill
      bitcoind must NOT be automatically restarted, and the samply
      bitcoind-profiling unit must not resurrect it via a requirement
      dependency. node1 has samply-continuous-profiling enabled (the case that
      regressed); node2 does not. This is destructive to bitcoind on node1, so
      it runs last."""
      import time

      print("verifying bitcoind-mainnet has Restart=no on node1 and node2")
      for node in [node1, node2]:
        restart = node.succeed(
          "systemctl show bitcoind-mainnet.service --property=Restart --value"
        ).strip()
        assert restart == "no", f"expected bitcoind-mainnet Restart=no, got {restart!r}"

      print("verifying bitcoind-profiling has no upward (pull-up) dependency on bitcoind on node1")
      # After/PartOf/Requisite are fine (no upward activation). Requires/BindsTo/
      # Wants would let the profiler's Restart=always cycle start a stopped
      # bitcoind back up and defeat Restart=no.
      for prop in ["Requires", "BindsTo", "Wants"]:
        deps = node1.succeed(
          f"systemctl show bitcoind-profiling.service --property={prop} --value"
        ).strip()
        assert "bitcoind-mainnet.service" not in deps, \
          f"bitcoind-profiling {prop} must not contain bitcoind-mainnet.service, got: {deps!r}"

      node1.wait_for_unit("bitcoind-profiling.service")

      print("simulating an OOM-kill of bitcoind on node1 (SIGKILL of the whole unit)")
      node1.succeed("systemctl kill --signal=SIGKILL bitcoind-mainnet.service")

      print("waiting for bitcoind-mainnet to leave the active state on node1")
      node1.wait_until_fails("systemctl is-active bitcoind-mainnet.service")

      print("giving bitcoind-profiling's Restart=always (RestartSec=10s) a chance to resurrect it")
      time.sleep(30)

      print("verifying bitcoind-mainnet stayed down (was NOT auto-restarted)")
      node1.fail("systemctl is-active bitcoind-mainnet.service")

      print("verifying bitcoind can still be started manually again on node1")
      node1.succeed("systemctl start bitcoind-mainnet.service")
      node1.wait_for_unit("bitcoind-mainnet.service")

      # LeakSanitizer runs when the process exits, and fails if the sandbox
      # doesn't let it.
      print("verifying bitcoind shuts down cleanly on node1")
      node1.wait_until_succeeds(BITCOIN_CLI + " getblockcount", timeout=120)
      node1.succeed("systemctl stop bitcoind-mainnet.service")
      result = node1.succeed("systemctl show bitcoind-mainnet.service --property=Result --value").strip()
      assert result == "success", f"bitcoind did not shut down cleanly: Result={result}"

    def check_prometheus_scrape_config():
      """Verify each remote-node Prometheus scrape job uses the correct URL path
      from CONSTANTS. Catches bugs where the wrong metrics_path or port
      constant is used in the scrape config."""

      print("checking Prometheus scrape configuration for remote node jobs...")
      web1.wait_for_open_port(9090, timeout=60)
      command = "curl -sf 'http://127.0.0.1:9090/api/v1/targets?state=active'"
      output = web1.wait_until_succeeds(command, timeout=60)
      data = json.loads(output)

      # Map: job_name -> expected path substring in scrapeUrl
      # Uses the same CONSTANTS as the scrape config in web.nix
      expected_paths = {
        "node": "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PROMETHEUS_EXPORTER_NODE}",
        "wireguard": "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PROMETHEUS_EXPORTER_WIREGUARD}",
        "process-exporter": "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PROMETHEUS_EXPORTER_PROCESS}",
        "peer-observer-metrics": "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_METRICS_TOOL}",
        "peer-observer-addr-connectivity": "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_ADDRESSCONNECTIVITY_TOOL}",
      }

      targets_by_job = {}
      for target in data["data"]["activeTargets"]:
        job = target["labels"]["job"]
        targets_by_job.setdefault(job, []).append(target)

      for job, expected_path in expected_paths.items():
        print(f"  checking job '{job}'...")
        assert job in targets_by_job, \
          f"No targets found for Prometheus job '{job}'"
        for target in targets_by_job[job]:
          url = target["scrapeUrl"]
          health = target["health"]
          print(f"    url='{url}' health='{health}'")
          assert expected_path in url, \
            f"Job '{job}' scrapes '{url}' but expected path containing '{expected_path}'"

      print("all Prometheus remote-node scrape jobs correctly configured!")

    def check_public_ports():
      print("checking only these ports are reachable from other machines")
      public_ports = {
        node1: {22, ${
          toString CONSTANTS.BITCOIND_P2P_PORT_BY_CHAIN."${infraConfig.nodes.node1.bitcoind.chain}"
        }},
        node2: {22, ${toString infraConfig.nodes.node2.bitcoind.customPort}},
        web1: {22, 80},
      }
      for machine, expected in public_ports.items():
        output = machine.succeed("ss -Htln | awk '{print $4}'")
        listening = {
          int(address.rsplit(":", 1)[1])
          for address in output.split()
          if address.rsplit(":", 1)[0] in ["0.0.0.0", "[::]", "*"]
        }
        assert listening == expected, f"{machine.name} listens on {listening}, expected {expected}"

    def check_grafana_image_renderer():
      """Regression test: `services.grafana-image-renderer.settings` is a
      freeform option that nixpkgs turns into CLI flags verbatim, so an option
      name that upstream has since renamed still evaluates and still builds, and
      only fails once the service starts. Checks that the renderer actually
      comes up."""

      addr = "127.0.0.1:${toString CONSTANTS.GRAFANA_IMAGE_RENDERER_PORT}"

      print("waiting for grafana-image-renderer.service on web1")
      web1.wait_for_unit("grafana-image-renderer.service")
      web1.wait_for_open_port(${toString CONSTANTS.GRAFANA_IMAGE_RENDERER_PORT}, timeout=60)

      print("checking the renderer serves on the address we configured")
      output = web1.succeed(f"curl -sf http://{addr}/healthz")
      assert_log("OK", output)

      # /healthz doesn't start the browser, which is what breaks when the
      # renderer's sandbox gets too tight
      print("checking the renderer renders a page")
      url = "http%3A%2F%2F127.0.0.1%3A${toString CONSTANTS.GRAFANA_PORT}%2Fmonitoring%2Flogin"
      web1.succeed(
        "curl -sf -H 'X-Auth-Token: ${CONSTANTS.GRAFANA_IMAGE_RENDERER_AUTH_TOKEN}' -o /tmp/render.png "
        f"'http://{addr}/render?url={url}&width=400&height=300&timeout=60&encoding=png'"
      )
      web1.succeed("head -c 4 /tmp/render.png | grep -q PNG")

    def check_addrman_snapshots():
      print("triggering addrman-snapshot.service on node1")
      node1.succeed("systemctl start addrman-snapshot.service")

      print("checking that a snapshot file was created in ${CONSTANTS.ADDRMAN_SNAPSHOTS_DIR}")
      output = node1.succeed("ls ${CONSTANTS.ADDRMAN_SNAPSHOTS_DIR}/addrman-*.json.zst")
      print(f"snapshot files: {output}")

      print("checking snapshot decompresses to valid addrman JSON (new/tried tables)")
      output = node1.succeed(
        "${pkgs.zstd}/bin/zstd -d -c $(ls ${CONSTANTS.ADDRMAN_SNAPSHOTS_DIR}/addrman-*.json.zst | head -1)"
      )
      assert_log('"new"', output)
      assert_log('"tried"', output)

      print("checking webserver can fetch an addrman snapshot from node1 via wireguard")
      snapshot_name = node1.succeed(
        "ls ${CONSTANTS.ADDRMAN_SNAPSHOTS_DIR}/addrman-*.json.zst | head -1 | xargs basename"
      ).strip()
      command = f"curl -s -I ${infraConfig.nodes.node1.wireguard.ip}:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}${CONSTANTS.NODE_TO_WEBSERVER_PATH_ADDRMAN_SNAPSHOTS}{snapshot_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

      print("checking the FULL_ACCESS frontend serves the addrman-snapshots index page")
      # without trailing slash
      command = "curl 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/addrman-snapshots"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("302 Found", output)

      # with trailing slash, the combined index page lists the nodes and
      # links to both the getrawaddrman and peers.dat snapshots per node.
      command = "curl 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/addrman-snapshots/"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("peer-observer addrman snapshots", output)
      assert_log("/addrman-snapshots/node1/", output)
      assert_log("/peers-dat-snapshots/node1/", output)

      print("checking the FULL_ACCESS frontend proxies a snapshot from node1")
      command = f"curl -s -I 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/addrman-snapshots/node1/{snapshot_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

    def check_peer_observer_archives():
      archive_dir = "${CONSTANTS.PEER_OBSERVER_ARCHIVES_DIR}"

      print("checking the webserver can fetch an archive from node1 via wireguard")
      archive_name = node1.succeed(
        f"ls {archive_dir}/infra-test-node1.*.bin* | head -1 | xargs basename"
      ).strip()
      command = f"curl -s -I ${infraConfig.nodes.node1.wireguard.ip}:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_ARCHIVES}{archive_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

      print("checking the node serves an autoindex listing of the archives")
      command = "curl -s ${infraConfig.nodes.node1.wireguard.ip}:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_ARCHIVES}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("infra-test-node1-low-data.", output)
      assert_log("infra-test-node1-addr-relay.", output)

      print("checking the FULL_ACCESS frontend proxies an archive from node1")
      command = f"curl -s -I 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/peer-observer-archives/node1/{archive_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

      # node1 gives the 'full' archiver a 1 MiB budget. Plant two oversized,
      # older archives for it and check the prune service removes them while
      # leaving the newest one alone, since the archiver is still writing to it.
      print("checking the prune service enforces the per-archiver size budget")
      for stamp in ["20200101-000000-000", "20200102-000000-000"]:
        node1.succeed(f"truncate -s 1M {archive_dir}/infra-test-node1.{stamp}.bin.zst")
        node1.succeed(f"touch -d '2020-01-01' {archive_dir}/infra-test-node1.{stamp}.bin.zst")

      node1.succeed("systemctl start peer-observer-archive-prune.service")

      output = node1.succeed(f"ls {archive_dir}")
      print(f"archives after pruning: {output}")
      for stamp in ["20200101-000000-000", "20200102-000000-000"]:
        assert f"infra-test-node1.{stamp}.bin.zst" not in output, (
          f"the prune service should have deleted the planted {stamp} archive"
        )
      # the newest 'full' archive survives, and so do the other two archivers,
      # whose own budgets are nowhere near exhausted. Their names share the
      # 'infra-test-node1' prefix, so this also checks the prune only matches
      # its own archiver.
      assert archive_name in output, "the newest archive must not be deleted"
      assert_log("infra-test-node1-low-data.", output)
      assert_log("infra-test-node1-addr-relay.", output)

    def check_peers_dat_snapshots():
      print("triggering peers-dat-snapshot.service on node1")
      node1.succeed("systemctl start peers-dat-snapshot.service")

      print("checking that a snapshot file was created in ${CONSTANTS.PEERS_DAT_SNAPSHOTS_DIR}")
      output = node1.succeed("ls ${CONSTANTS.PEERS_DAT_SNAPSHOTS_DIR}/peers-*.dat.zst")
      print(f"snapshot files: {output}")

      print("checking snapshot decompresses to a peers.dat with the regtest network magic")
      node1.succeed(
        "${pkgs.zstd}/bin/zstd -d -c $(ls ${CONSTANTS.PEERS_DAT_SNAPSHOTS_DIR}/peers-*.dat.zst | head -1) > /tmp/peers-snapshot.dat"
      )
      output = node1.succeed("od -An -tx1 -N4 /tmp/peers-snapshot.dat | tr -d ' '")
      assert_log("fabfb5da", output)

      print("checking webserver can fetch a peers.dat snapshot from node1 via wireguard")
      snapshot_name = node1.succeed(
        "ls ${CONSTANTS.PEERS_DAT_SNAPSHOTS_DIR}/peers-*.dat.zst | head -1 | xargs basename"
      ).strip()
      command = f"curl -s -I ${infraConfig.nodes.node1.wireguard.ip}:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEERS_DAT_SNAPSHOTS}{snapshot_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

      # peers.dat snapshots are listed on the combined addrman-snapshots index
      # page (see check_addrman_snapshots); here we only check that the
      # FULL_ACCESS frontend proxies an actual peers.dat snapshot from node1.
      print("checking the FULL_ACCESS frontend proxies a peers.dat snapshot from node1")
      command = f"curl -s -I 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/peers-dat-snapshots/node1/{snapshot_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

    def check_peerinfo_snapshots():
      print("triggering peerinfo-snapshot.service on node1")
      node1.succeed("systemctl start peerinfo-snapshot.service")

      print("checking that a snapshot file was created in ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR}")
      output = node1.succeed("ls ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR}/peerinfo-*.json.zst")
      print(f"snapshot files: {output}")

      # wait_until_nodes_connected() ran before this check, so node1 has at
      # least one peer and getpeerinfo can't be an empty array.
      print("checking snapshot decompresses to a non-empty getpeerinfo JSON array")
      output = node1.succeed(
        "${pkgs.zstd}/bin/zstd -d -c $(ls ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR}/peerinfo-*.json.zst | head -1)"
      )
      assert_log('"subver"', output)
      assert_log('"conntime"', output)
      assert_log('"inbound"', output)

      print("checking webserver can fetch a getpeerinfo snapshot from node1 via wireguard")
      snapshot_name = node1.succeed(
        "ls ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR}/peerinfo-*.json.zst | head -1 | xargs basename"
      ).strip()
      command = f"curl -s -I ${infraConfig.nodes.node1.wireguard.ip}:${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEERINFO_SNAPSHOTS}{snapshot_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

      print("checking the FULL_ACCESS frontend serves the peerinfo-snapshots index page")
      # without trailing slash
      command = "curl 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/peerinfo-snapshots"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("302 Found", output)

      # with trailing slash, the index page lists the nodes with snapshots
      command = "curl 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/peerinfo-snapshots/"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("peer-observer getpeerinfo snapshots", output)
      assert_log("/peerinfo-snapshots/node1/", output)
      assert_log("/peerinfo-snapshots/node2/", output)

      print("checking the FULL_ACCESS frontend proxies a snapshot from node1")
      command = f"curl -s -I 127.0.0.1:${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}/peerinfo-snapshots/node1/{snapshot_name}"
      output = web1.succeed(command)
      print(f"{command}: {output}")
      assert_log("HTTP/1.1 200 OK", output)

      # snapshotsToKeep is a count, so the prune has to delete by position and
      # not by age: these planted snapshots are all far older than the real
      # ones, yet most of them have to survive.
      keep = ${toString infraConfig.nodes.node1.bitcoind.peerinfoSnapshots.snapshotsToKeep}
      print(f"checking the prune keeps the newest {keep} snapshots")
      for i in range(keep + 2):
        planted = f"peerinfo-20260101T0000{i:02d}Z-planted.json.zst"
        node1.succeed(
          f"touch -d '2026-01-01 00:00:{i:02d}' ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR}/{planted}"
        )

      node1.succeed("systemctl start peerinfo-snapshot.service")

      count = int(node1.succeed("ls -1 ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR} | wc -l").strip())
      print(f"snapshots after pruning: {count}")
      assert count == keep, f"expected {keep} snapshots after pruning, got {count}"
      # the two oldest planted ones are the ones that had to go
      node1.fail("ls ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR}/peerinfo-20260101T000000Z-planted.json.zst")
      node1.fail("ls ${CONSTANTS.PEERINFO_SNAPSHOTS_DIR}/peerinfo-20260101T000001Z-planted.json.zst")

    def check_sanitizer_suppressions():
      print("checking sanitizer env vars are set on node1 bitcoind (sanitizersAddressUndefined=true)")
      output = node1.succeed("systemctl show bitcoind-mainnet.service --property=Environment")
      assert_log("ASAN_OPTIONS=", output)
      assert_log("LSAN_OPTIONS=", output)
      assert_log("UBSAN_OPTIONS=", output)
      assert_log("halt_on_error=1", output)
      assert_log("print_stacktrace=1", output)
      assert_log("abort_on_error=1", output)
      assert_log("TSAN_OPTIONS=", output, negated=True)

      print("checking LimitCORE=infinity is set on node1 bitcoind (sanitizersAddressUndefined=true)")
      output = node1.succeed("systemctl show bitcoind-mainnet.service --property=LimitCORE")
      assert_log("LimitCORE=infinity", output)

      print("checking no sanitizer env vars are set on node2 bitcoind (no sanitizers)")
      output = node2.succeed("systemctl show bitcoind-mainnet.service --property=Environment")
      assert_log("ASAN_OPTIONS=", output, negated=True)
      assert_log("LSAN_OPTIONS=", output, negated=True)
      assert_log("UBSAN_OPTIONS=", output, negated=True)
      assert_log("TSAN_OPTIONS=", output, negated=True)

    def check_banlist_script():
      """node1 has a banlistScript, which a unit runs against bitcoind once
      it's up, with an RPC user that may only touch the banlist. node2 has
      none."""
      unit = "bitcoind-banlist.service"

      print(f"waiting for {unit} on node1 to have run")
      node1.wait_until_succeeds(
        f"test $(systemctl show {unit} --property=ExecMainExitTimestampMonotonic --value) -gt 0",
        timeout=180,
      )
      journal = node1.succeed(f"journalctl -u {unit} -o cat --no-pager")
      print(journal)
      result = node1.succeed(f"systemctl show {unit} --property=Result --value").strip()
      assert result == "success", f"{unit} failed: Result={result}"
      assert_log("Done", journal)

      print("checking the subnets from node1's banlistScript are banned")
      # the subnets of the banlistScript in test-infra.nix
      expected = ["162.218.65.0/24", "209.222.252.0/24", "91.198.115.0/24", "2604:d500:4:1::/64"]
      banned = [entry["address"] for entry in json.loads(node1.succeed(BITCOIN_CLI + " listbanned"))]
      print(f"banned on node1: {banned}")
      assert sorted(banned) == sorted(expected), f"expected {expected} to be banned, got {banned}"

      print("checking the ban RPC user can only use the banlist RPCs")
      ban_cli = "${pkgs.bitcoind}/bin/bitcoin-cli -rpcport=${toString CONSTANTS.BITCOIND_RPC_PORT} -rpcuser=ban -rpcpassword=${CONSTANTS.BANLIST_RPC_PASSWORD}"
      node1.succeed(ban_cli + " listbanned")
      node1.fail(ban_cli + " getblockcount")

      print("checking node2 has no banlist unit and nothing banned")
      node2.fail(f"systemctl cat {unit}")
      assert json.loads(node2.succeed(BITCOIN_CLI + " listbanned")) == []

    def check_addr_lookup():
      """node1 has peer-observer.addrLookup on, node2 has it off. What the
      tool's metrics contain depends on which addr messages the nodes happen to
      see, so this checks that it runs, is exposed and gets scraped."""
      unit = "peer-observer-tool-addr-connectivity-check.service"
      port = ${toString CONSTANTS.PEER_OBSERVER_TOOL_ADDRCONNECTIVITY_PORT}
      path = "${CONSTANTS.NODE_TO_WEBSERVER_PATH_PEER_OBSERVER_ADDRESSCONNECTIVITY_TOOL}"

      print("checking the addr-connectivity tool runs on node1 but not on node2")
      node1.wait_for_unit(unit)
      node1.wait_for_open_port(port)
      node2.fail(f"systemctl cat {unit}")
      node2.wait_for_closed_port(port, timeout=10)

      print("checking web1 can fetch node1's addr-connectivity metrics, and node2 has none to offer")
      port_to_web = ${toString CONSTANTS.NODE_TO_WEBSERVER_PORT}
      assert http_code(web1, f"http://{NODE_WIREGUARD_IPS['node1']}:{port_to_web}{path}") == "200"
      assert http_code(web1, f"http://{NODE_WIREGUARD_IPS['node2']}:{port_to_web}{path}") == "404"

      print("checking Prometheus scrapes the addr-connectivity tool on node1 only, and successfully")
      targets = (
        "curl -sf 'http://127.0.0.1:9090/api/v1/targets?state=active' | "
        + JQ + " -e '[.data.activeTargets[] | select(.labels.job == \"peer-observer-addr-connectivity\")]"
        + " | length == 1 and .[0].labels.host == \"node1\" and .[0].health == \"up\"'"
      )
      web1.wait_until_succeeds(targets, timeout=120)

      print("checking the index page has the addr connectivity badge for node1 only")
      output = web1.succeed(f"curl -s {FULL_ACCESS}/")
      count = output.count("addr connectivity check")
      assert count == 1, f"expected one addr connectivity check badge, found {count}"

      # Runs curl in the cgroup of the tool, which has its IP filter. web1 is on a
      # private network. IPv4 only, as the VMs' IPv6 addresses look like public ones.
      print("checking the addr-connectivity tool can't connect to private networks")
      cgroup = node1.succeed(
        "systemctl show peer-observer-tool-addr-connectivity-check.service --property=ControlGroup --value"
      ).strip()
      for host in ["web1", "${infraConfig.webservers.web1.wireguard.ip}"]:
        curl = f"curl -4 -s -o /dev/null --max-time 5 http://{host}/"
        node1.succeed(curl)
        node1.fail(f"sh -c 'echo $$ > /sys/fs/cgroup{cgroup}/cgroup.procs && exec {curl}'")

    def check_websocket_tool():
      """The websocket tool on each node, reached the way the browser pages
      reach it: through web1's FULL_ACCESS frontend, which proxies to the
      node over wireguard."""

      print("checking the FULL_ACCESS frontend serves the websocket tool pages")
      output = web1.succeed(f"curl -s {FULL_ACCESS}/websocket/")
      assert_log("peer-observer websocket tools", output)

      print("checking websockets.json lists the websocket of every node")
      output = web1.succeed(f"curl -sf {FULL_ACCESS}/websocket/websockets.json")
      print(f"websockets.json: {output}")
      websockets = json.loads(output)
      assert websockets == {"node1": "/websocket/node1/", "node2": "/websocket/node2/"}, \
        f"unexpected websockets.json: {websockets}"

      ws_base = FULL_ACCESS.replace("http://", "ws://")
      for name, path in websockets.items():
        # The tool sends nothing until a client subscribes. The rpc-extractor
        # publishes every 10s, so an RPC subscription gets an event soon.
        # -n keeps the connection open after the subscription is sent, and
        # websocat exits after the first message it receives.
        print(f"subscribing to RPC events on {name}'s websocket")
        subscription = json.dumps({"rpc": True})
        command = f"echo '{subscription}' | timeout 60 {WEBSOCAT} -n -B 16777216 --max-messages-rev 1 {ws_base}{path}"
        output = web1.succeed(command)
        print(f"{command}: {output[:500]}")
        event = json.loads(output)
        assert list(event.keys()) == ["RpcExtractor"], \
          f"expected only RpcExtractor events, got {list(event.keys())}"

      print("checking a client that subscribes to nothing gets nothing")
      # timeout exits with 124 when websocat is still waiting for a message
      command = (
        f"if echo '{{}}' | timeout 25 {WEBSOCAT} -n --max-messages-rev 1 {ws_base}/websocket/node1/; "
        "then exit 1; else test $? -eq 124; fi"
      )
      web1.succeed(command)

    def check_web_paths():
      """Walks the paths web1 serves. FULL_ACCESS has to serve all of them.
      LIMITED_ACCESS, which the public virtual host serves by default, may
      only serve the index page and fork-observer: anything else there would
      give the nodes away."""

      full_paths = {
        "/": "200",
        "/forks": "302",
        "/forks/": "200",
        "/monitoring/api/health": "200",
        "/addrman": "302",
        "/addrman/": "200",
        "/debug-logs": "302",
        "/debug-logs/": "200",
        "/addrman-snapshots": "302",
        "/addrman-snapshots/": "200",
        "/peerinfo-snapshots": "302",
        "/peerinfo-snapshots/": "200",
        "/websocket": "302",
        "/websocket/": "200",
        "/websocket/websockets.json": "200",
        # only node1 runs archivers and samply
        "/peer-observer-archives/node1/": "200",
        "/peer-observer-archives/node2/": "404",
        "/samply-profiling/node1/": "200",
        "/samply-profiling/node2/": "404",
      }
      for node in NODE_WIREGUARD_IPS:
        for prefix in ["debug-logs", "addrman-snapshots", "peers-dat-snapshots", "peerinfo-snapshots"]:
          full_paths[f"/{prefix}/{node}/"] = "200"

      print("checking the paths on the FULL_ACCESS frontend")
      for path, expected in full_paths.items():
        code = http_code(web1, f"{FULL_ACCESS}{path}")
        assert code == expected, f"FULL_ACCESS {path}: expected {expected}, got {code}"

      limited_paths = {"/": "200", "/forks": "301", "/forks/": "200"}
      public = "http://127.0.0.1"
      public_args = "-H 'Host: ${infraConfig.webservers.web1.domain}'"
      for base, extra_args in [(LIMITED_ACCESS, ""), (public, public_args)]:
        print(f"checking the paths on {base} {extra_args}")
        for path in set(full_paths) | set(limited_paths):
          expected = limited_paths.get(path, "404")
          code = http_code(web1, f"{base}{path}", extra_args)
          assert code == expected, f"{base} {path}: expected {expected}, got {code}"

      print("checking which notice each index page carries")
      output = web1.succeed(f"curl -s {FULL_ACCESS}/")
      assert_log("fullAccessNotice", output)
      assert_log("limitedAccessNotice", output, negated=True)
      for base, extra_args in [(LIMITED_ACCESS, ""), (public, public_args)]:
        output = web1.succeed(f"curl -s {extra_args} {base}/")
        assert_log("limitedAccessNotice", output)
        assert_log("fullAccessNotice", output, negated=True)

      print("checking the internal frontends aren't reachable from other machines")
      for port in [${toString CONSTANTS.NGINX_INTERNAL_FULL_ACCESS_PORT}, ${toString CONSTANTS.NGINX_INTERNAL_LIMITED_ACCESS_PORT}]:
        for addr in ["web1", "${infraConfig.webservers.web1.wireguard.ip}"]:
          node1.fail(f"curl -s --max-time 5 http://{addr}:{port}/")

    def check_hardening():
      """Keeps services from silently losing their sandbox or gaining access.
      The limits are a bit above what `systemd-analyze security` reports today.
      A unit that needs more access can get a higher limit, with a reason."""

      default_limit = 1.5
      limits = {
        (node1, "nginx"): 2.0,
        (node2, "nginx"): 2.0,
        (web1, "nginx"): 2.0,
        # not in a user namespace because of the profiler, and LeakSanitizer
        # needs ptrace
        (node1, "bitcoind-mainnet"): 2.0,
        # loads eBPF programs
        (node1, "peer-observer-ebpf-extractor"): 2.0,
        (node2, "peer-observer-ebpf-extractor"): 2.0,
        # starts as root
        (node1, "cjdns"): 3.0,
      }
      node_units = [
        "nginx", "bitcoind-debug-log-rotate",
        "addrman-snapshot", "peers-dat-snapshot", "peerinfo-snapshot",
        "bitcoind-mainnet",
        "prometheus-node-exporter", "prometheus-process-exporter",
        "prometheus-wireguard-exporter",
        "nats",
      ]
      units = {
        node1: node_units + [
          "peer-observer-archive-prune", "tor",
          "bitcoind-banlist",
          "bitcoind-profiling", "bitcoind-profiling-cleanup",
          "i2pd", "cjdns",
        ],
        node2: node_units,
        web1: [
          "nginx", "prometheus", "grafana",
          "prometheus-node-exporter", "prometheus-wireguard-exporter",
          "addrman-observer-proxy", "fork-observer", "grafana-image-renderer",
        ],
      }
      for node in [node1, node2]:
        output = node.succeed("systemctl list-units --plain --no-legend 'peer-observer-*.service' | awk '{print $1}'")
        units[node] += [unit.removesuffix(".service") for unit in output.split()]

      for machine, names in units.items():
        for unit in dict.fromkeys(names):
          limit = limits.get((machine, unit), default_limit)
          print(f"checking the exposure of {unit} on {machine.name} is at most {limit}")
          machine.succeed(f"systemd-analyze security --no-pager --threshold={int(limit * 10)} {unit}.service >&2")

      print("checking no service runs as root, except for the ones of the OS")
      allowed_as_root = {
        "getty@tty1", "nix-daemon", "sshd", "systemd-journald",
        "systemd-logind", "systemd-udevd",
        # the test driver
        "backdoor", "serial-getty@ttyS0",
      }
      for machine in [node1, node2, web1]:
        output = machine.succeed(
          "ps -eo user=,unit= | awk '$1 == \"root\" && $2 ~ /\\.service$/ {print $2}' | sort -u"
        )
        as_root = {unit.removesuffix(".service") for unit in output.split()}
        print(f"running as root on {machine.name}: {as_root}")
        assert as_root <= allowed_as_root, f"unexpected on {machine.name}: {as_root - allowed_as_root}"

    start_all()

    check_for_wireguard()

    check_ssh()

    node1.wait_for_unit("multi-user.target")
    node2.wait_for_unit("multi-user.target")
    web1.wait_for_unit("multi-user.target")
    web2.wait_for_unit("multi-user.target")

    check_samply_continuous_profiling()

    check_sanitizer_suppressions()


    check_node_webserver_interface()

    web1.wait_for_unit("grafana.service")
    web1.wait_for_unit("prometheus.service")

    check_for_index_on_webserver()

    check_for_addrman_observer_on_webserver()

    check_nix_daemon()

    node1.wait_for_unit("bitcoind-mainnet.service")
    node2.wait_for_unit("bitcoind-mainnet.service")

    print("verifying sanitizer env vars are present in the running bitcoind process on node1")
    pid = node1.succeed("systemctl show bitcoind-mainnet.service --property=MainPID --value").strip()
    environ = node1.succeed(f"cat /proc/{pid}/environ | tr '\\0' '\\n'")
    assert_log("ASAN_OPTIONS=", environ)
    assert_log("LSAN_OPTIONS=", environ)
    assert_log("UBSAN_OPTIONS=", environ)

    check_bitcoind_p2p_port_reachable()

    node1.wait_for_unit("nats.service")
    node1.wait_for_open_port(4222)
    node2.wait_for_unit("nats.service")
    node2.wait_for_open_port(4222)

    node1.wait_for_unit("peer-observer-ebpf-extractor.service")
    node2.wait_for_unit("peer-observer-ebpf-extractor.service")

    node1.wait_for_unit("peer-observer-rpc-extractor.service")
    node1.wait_for_open_port(${toString CONSTANTS.PEER_OBSERVER_TOOL_RPC_METRICS_PORT})
    node2.wait_for_unit("peer-observer-rpc-extractor.service")
    node2.wait_for_open_port(${toString CONSTANTS.PEER_OBSERVER_TOOL_RPC_METRICS_PORT})

    node1.wait_for_unit("peer-observer-p2p-extractor.service")
    node1.wait_for_open_port(${toString CONSTANTS.PEER_OBSERVER_EXTRACTOR_P2P_PORT})
    node2.wait_for_unit("peer-observer-p2p-extractor.service")
    node2.wait_for_open_port(${toString CONSTANTS.PEER_OBSERVER_EXTRACTOR_P2P_PORT})

    node1.wait_for_unit("peer-observer-ipc-extractor.service")
    node1.wait_for_open_port(${toString CONSTANTS.PEER_OBSERVER_TOOL_IPC_METRICS_PORT})
    node2.wait_for_unit("peer-observer-ipc-extractor.service")
    node2.wait_for_open_port(${toString CONSTANTS.PEER_OBSERVER_TOOL_IPC_METRICS_PORT})

    node1.wait_for_unit("peer-observer-tool-metrics.service")
    node2.wait_for_unit("peer-observer-tool-metrics.service")

    node1.wait_for_unit("peer-observer-tool-websocket.service")
    node2.wait_for_unit("peer-observer-tool-websocket.service")

    node1.wait_for_unit("peer-observer-tool-alerts.service")
    node2.wait_for_unit("peer-observer-tool-alerts.service")

    # node1 runs all three predefined archivers. Their names are
    # "<baseName>-<node name>" plus a variant suffix.
    for archiver in ["infra-test-node1", "infra-test-node1-low-data", "infra-test-node1-addr-relay"]:
        node1.wait_for_unit(f"peer-observer-tool-archiver-{archiver}.service")

    # each archiver writes files carrying its own name as the prefix
    for archiver in ["infra-test-node1", "infra-test-node1-low-data", "infra-test-node1-addr-relay"]:
        node1.wait_until_succeeds(
            f"test $(find /data/peer-observer-archives -maxdepth 1 -type f "
            f"-name '{archiver}.*.bin*' | wc -l) -ge 1",
            timeout=30,
        )

    # the low-data and addr-relay archivers got the right event filters
    node1.succeed(
        "journalctl -u peer-observer-tool-archiver-infra-test-node1-low-data.service --no-pager "
        "| grep -F 'archiving in low-data mode: true'"
    )
    # the low-data archiver keeps the P2P and mempool data, but not the rpc-,
    # log- and ipc-extractor events, which it would archive in full
    for line in [
        "P2P messages: +true",
        "mempool events: +true",
        "rpc events: +false",
        "log_extractor events: +false",
        "ipc_extractor events: +false",
    ]:
        node1.succeed(
            "journalctl -u peer-observer-tool-archiver-infra-test-node1-low-data.service --no-pager "
            f"| grep -E 'archiving {line}'"
        )
    node1.succeed(
        "journalctl -u peer-observer-tool-archiver-infra-test-node1-addr-relay.service --no-pager "
        "| grep -E 'archiving addr-relay messages: +true'"
    )
    node1.succeed(
        "journalctl -u peer-observer-tool-archiver-infra-test-node1-addr-relay.service --no-pager "
        "| grep -E 'archiving connections-with-handshakes: +true'"
    )

    wait_until_nodes_connected()

    check_addrman_snapshots()

    check_peers_dat_snapshots()

    check_peerinfo_snapshots()

    check_peer_observer_archives()

    check_bitcoind_rpc_connectivity()

    check_banlist_script()

    check_peer_observer_metrics_tool()

    check_websocket_tool()

    check_fork_observer()

    check_prometheus_scrape_config()

    check_public_ports()

    check_addr_lookup()

    check_grafana_image_renderer()

    check_web_paths()

    check_debug_log_rotation()

    check_hardening()

    # Runs last: it kills bitcoind on node1 to assert it is not auto-restarted.
    check_bitcoind_no_restart_on_crash()
  '';
}
