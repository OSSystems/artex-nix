# Tests of services.artex's sandbox: through the runner's API, a task runs in a worker
# whose only way out is its egress proxy, which lets the task's scope through and nothing else.
{
  pkgs,
  flake,
  perSystem,
  ...
}:
let
  inherit (pkgs) lib;
  inherit (flake.lib) imageRef;

  # TEST-NET-3: public to the egress proxy, which refuses private ranges unless in scope.
  site = {
    inscope = "203.0.113.10";
    outscope = "203.0.113.20";
  };
  hostAddress = "203.0.113.2";
  tokenFile = "/var/lib/artex-test/runner-token";

  # The sandbox does not use the panel: this answers on its ports, so that the test can
  # look for it from the worker, and calls the runner's API from the panel's networks. On
  # 8788, in place of the recording proxy, it logs each request's peer and head and answers it.
  panelStandIn = pkgs.dockerTools.streamLayeredImage {
    name = "artex-panel-stand-in";
    tag = "fixed";
    contents = with pkgs; [
      busybox
      curlMinimal
      socat
    ];
    extraCommands = ''
      mkdir -p www tmp
      echo panel > www/index.html
      cat > record <<'EOF'
      #!/bin/sh
      echo "peer $SOCAT_PEERADDR" >> /tmp/capture.log
      while read -r line; do
        line=$(echo "$line" | tr -d '\r')
        [ -n "$line" ] || break
        echo "$line" >> /tmp/capture.log
      done
      printf 'HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\nrecorded\n'
      EOF
      chmod +x record
    '';
    config = {
      # sh stays PID 1, with a handler, so that docker stop ends it at once.
      Entrypoint = [
        "sh"
        "-c"
        "trap 'exit 0' TERM; socat TCP-LISTEN:8788,fork,reuseaddr EXEC:/record & httpd -f -p 8787 -h /www & wait"
      ];
      Env = [ "PATH=/bin" ];
    };
    passthru.skills = "${perSystem.self.artex.src}/skills";
  };

  # The recording proxy's CA, which the runner checks and mounts in the task's workers.
  captureCA =
    pkgs.runCommand "artex-test-capture-ca" { nativeBuildInputs = with pkgs; [ openssl ]; }
      ''
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
          -subj /CN=artex-test-capture -keyout /dev/null -out $out
      '';

  # Upstream's tests that Nix's build sandbox cannot run (artex's skippedTests), as programs.
  goTests = perSystem.self.artex.overrideAttrs {
    pname = "artex-sandbox-go-tests";
    inherit (perSystem.self.artex) goModules;
    buildPhase = ''
      runHook preBuild
      mkdir -p $out/bin
      for package in cmd/artex-exec-wrap landlock sandbox server; do
        go test -c -tags=embedui -vet=off -o "$out/bin/''${package##*/}.test" ./$package
      done
      runHook postBuild
    '';
    doCheck = false;
    dontInstall = true;
    doInstallCheck = false;
    allowedReferences = null;
  };

  # An Android device's end of the ADB protocol, for a real adb server: it answers `id` as
  # Android's shell does, and echoes any other command.
  adbDevice = pkgs.writeText "adb-device.py" ''
    import socketserver
    import struct


    class Device(socketserver.BaseRequestHandler):
        def receive(self, size):
            data = b""
            while len(data) < size:
                chunk = self.request.recv(size - len(data))
                if not chunk:
                    raise ConnectionError
                data += chunk
            return data

        def send(self, command, arg0, arg1, data=b""):
            word = int.from_bytes(command, "little")
            self.request.sendall(struct.pack("<6I", word, arg0, arg1, len(data), sum(data), word ^ 0xFFFFFFFF) + data)

        def handle(self):
            stream = 0
            try:
                while True:
                    command, arg0, arg1, size, _, _ = struct.unpack("<4s5I", self.receive(24))
                    data = self.receive(size)
                    if command == b"CNXN":
                        self.send(b"CNXN", 0x01000000, 4096, b"device::ro.product.name=test;ro.product.model=Test;ro.product.device=test;")
                    elif command == b"OPEN":
                        stream += 1
                        service = data.rstrip(b"\0").decode()
                        print(service, flush=True)
                        self.send(b"OKAY", stream, arg0)
                        shell = service.removeprefix("shell:")
                        answer = "uid=2000(shell)" if shell == "id" else f"ran {shell}"
                        self.send(b"WRTE", stream, arg0, answer.encode() + b"\n")
                        self.send(b"CLSE", stream, arg0)
            except ConnectionError:
                pass


    socketserver.ThreadingTCPServer.allow_reuse_address = True
    socketserver.ThreadingTCPServer(("127.0.0.1", 5555), Device).serve_forever()
  '';
  adb = {
    endpoint = "${site.inscope}:5037";
    serial = "127.0.0.1:5555";
  };
in
pkgs.testers.runNixOSTest {
  name = "artex-sandbox";

  nodes.internet = {
    networking.interfaces.eth1.ipv4.addresses = map (address: {
      inherit address;
      prefixLength = 24;
    }) (lib.attrValues site);
    networking.firewall.allowedTCPPorts = [
      53
      80
      5037
    ];
    networking.firewall.allowedUDPPorts = [ 53 ];

    services.dnsmasq = {
      enable = true;
      resolveLocalQueries = false;
      settings = {
        no-resolv = true;
        log-queries = true;
        # Answers for all of .test, so that AAAA queries get no record rather than a refusal.
        local = "/test/";
        host-record = [
          "inscope.test,${site.inscope}"
          "outscope.test,${site.outscope}"
          "leak.outscope.test,${site.outscope}"
        ];
      };
    };

    # An adb server as on a lab's host, with a device.
    systemd.services.adb-device = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${lib.getExe pkgs.python3} -u ${adbDevice}";
    };
    systemd.services.adb-server = {
      wantedBy = [ "multi-user.target" ];
      after = [ "adb-device.service" ];
      environment.HOME = "/tmp";
      serviceConfig.ExecStart = "${lib.getExe' pkgs.android-tools "adb"} -a nodaemon server start";
    };
    environment.systemPackages = with pkgs; [ android-tools ];

    services.nginx = {
      enable = true;
      appendHttpConfig = ''
        log_format probe '$remote_addr $server_addr $request';
        access_log /var/log/nginx/probe.log probe;
      '';
      virtualHosts.default = {
        default = true;
        locations."/".return = "200 'ok $server_addr'";
      };
    };
  };

  nodes.machine =
    { config, nodes, ... }:
    {
      imports = [ flake.nixosModules.artex ];

      virtualisation = {
        memorySize = 2048;
        # The runner gives each worker two CPUs, which Docker refuses on a host with one.
        cores = 2;
        diskSize = 4096;
      };

      networking.interfaces.eth1.ipv4.addresses = [
        {
          address = hostAddress;
          prefixLength = 24;
        }
      ];
      networking.nameservers = [ nodes.internet.networking.primaryIPAddress ];
      # Else the resolver of QEMU's user network, which does not answer, comes first.
      networking.dhcpcd.enable = false;

      # A port the host opens, for the worker to look for.
      services.openssh.enable = true;

      services.artex = {
        enable = true;
        images.panel = panelStandIn;
        # Options other than the defaults, which only this test sets at run time.
        bindAddress = "::1";
        settings = {
          ARTEX_LLM_PROVIDER = "anthropic";
          ARTEX_EXPGRAPH = null;
        };
        database = {
          createLocally = false;
          dsnFile = "/var/lib/artex-test/dsn";
        };
        runnerTokenFile = tokenFile;
        network.bridgeName = "br-sandbox";
        runner.settings = {
          ARTEX_WORKER_MEMORY_MIB = 1024;
          ARTEX_WORKER_EXTRA_BIND_ROOTS = "/srv/a, /srv/b";
          ARTEX_DOCKER_MEMORY_OBSERVE = null;
          ARTEX_ADB_ENDPOINTS = adb.endpoint;
          ARTEX_ADB_SERIAL = adb.serial;
        };
        worker.extraPackages = with pkgs; [
          hello
          w3m
        ];
      };
      systemd.tmpfiles.rules = [
        "d /var/lib/artex-test 0700 root root -"
        "f ${tokenFile} 0600 root root - sandbox-runner-token"
        "f /var/lib/artex-test/dsn 0600 root root - postgres://external"
        "d /srv/a"
        "d /srv/b"
      ];

      # After each stop of the rule, at shutdown too: whether Docker answers, and how many task
      # containers run.
      systemd.services.artex-tasks-firewall.serviceConfig.ExecStopPost = lib.getExe (
        pkgs.writeShellApplication {
          name = "artex-test-rule-stopped";
          runtimeInputs = with pkgs; [
            config.virtualisation.docker.package
            coreutils
          ];
          text = ''
            {
              if docker info > /dev/null 2>&1; then echo docker=up; else echo docker=down; fi
              echo "running=$(docker ps --quiet --filter label=artex.managed_by=artex-runner | wc -l)"
            } > /var/lib/artex-test/rule-stopped
          '';
        }
      );

      # The test switches to it: the other firewall, with the reverse-path filter at its strictest.
      specialisation.nftables.configuration.networking = {
        nftables = {
          enable = true;
          flushRuleset = false;
        };
        firewall.checkReversePath = "strict";
      };

      # The test switches to it: other pools, as a rebuild may give.
      specialisation.pools.configuration.services.artex.dockerAddressPools = [
        {
          base = "10.210.0.0/16";
          size = 24;
        }
      ];

      environment.systemPackages = with pkgs; [
        jq
        nftables
      ];
    };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.machine.services.artex.images) panel worker egressProxy;
      inherit (nodes.machine.system.build) toplevel;
    in
    ''
      import base64
      import hashlib
      import ipaddress
      import json

      SITE = json.loads('${builtins.toJSON site}')
      HOST_ADDRESS = "${hostAddress}"
      HOST_ADDRESSES = [HOST_ADDRESS, "${nodes.machine.networking.primaryIPAddress}"]
      WORKER_IMAGE = "${imageRef worker}"
      PROXY_IMAGE = "${imageRef egressProxy}"
      PANEL_IMAGE = "${imageRef panel}"
      AUDIT = "/var/lib/artex/data/egress-audit"
      CAPTURE_CA = open("${captureCA}").read()
      CAPTURE_TOKEN = "sandbox-capture-token"
      GO_TESTS = "${goTests}/bin"
      ADB_SERIAL = "${adb.serial}"
      TOPLEVEL = "${toplevel}"
      TASK_CONTAINERS = "docker ps --quiet --filter label=artex.managed_by=artex-runner"

      # probe NAME CURL-ARGS...: prints NAME=<HTTP status> <curl's exit status>.
      # banner NAME ADDRESS PORT: prints NAME=<exit status> <what the service sends first>.
      PROBE = r"""
      probe() {
          local name=$1 code
          shift
          code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "$@" 2> /dev/null)
          echo "$name=$code $?"
      }
      banner() {
          local out
          out=$(timeout 8 bash -c "exec 3<> /dev/tcp/$2/$3 && head -c 7 <&3" 2> /dev/null)
          echo "$1=$? $out"
      }
      """


      def run(token, task, script, domains=(), cidrs=(), capture=None):
          """Run a script in the task's worker through the runner's API, as the panel calls it."""
          body = {
              "argv": ["bash", "-c", PROBE + script],
              "workdir": "/workspace",
              "timeout_ms": 120000,
              "scope_domains": list(domains),
              "scope_cidrs": list(cidrs),
          }
          if capture:
              body["capture"] = capture
          encoded = base64.b64encode(json.dumps(body).encode()).decode()
          response = json.loads(
              machine.succeed(
                  f"echo {encoded} | base64 -d | docker exec -i artex curl -fsS --max-time 300"
                  f" -H 'Authorization: Bearer {token}' -H 'Content-Type: application/json'"
                  f" --data-binary @- http://artex-runner:8789/v1/tasks/{task}/exec"
              )
          )
          print(f"{task}: exit {response['exit_code']}\n{response['stdout']}{response['stderr']}")
          return dict(line.split("=", 1) for line in response["stdout"].splitlines() if "=" in line)


      def refused(results, name):
          """A probe the egress proxy answered with a refusal."""
          assert results[name].split()[0] == "403", f"{name}: expected a refusal by the proxy, got {results[name]}"


      def unreached(results, name):
          """A probe that got no answer from its target: refused, or failed, by the proxy or the network."""
          code, rc = results[name].split()
          assert code in ("000", "403", "502", "504"), f"{name}: reached its target: HTTP {code}"
          assert code != "000" or rc != "0", f"{name}: {results[name]}"


      def addresses(container):
          return machine.succeed(
              f"docker inspect -f '{{{{range .NetworkSettings.Networks}}}}{{{{.IPAddress}}}} {{{{end}}}}' {container}"
          ).split()


      def host_on_bridge(task):
          """An address of the task's subnet that this host has on the task's bridge.

          The runner asks Docker for isolated bridges, on which the host has none. The rule must
          hold without that too, so the test gives the host one."""
          name = f"artex-task-{task}"
          subnet, bridge, options = machine.succeed(
              f"docker network inspect -f '{{{{range .IPAM.Config}}}}{{{{.Subnet}}}}{{{{end}}}} br-{{{{slice .Id 0 12}}}} {{{{json .Options}}}}' {name}"
          ).split(maxsplit=2)
          assert json.loads(options)["com.docker.network.bridge.gateway_mode_ipv4"] == "isolated", options
          net = ipaddress.ip_network(subnet)
          address = str(net.broadcast_address - 1)
          have = machine.succeed(f"ip -4 -o addr show dev {bridge}")
          if address not in have:
              assert have == "", f"the host has an address on {bridge}: {have}"
              machine.succeed(f"ip addr add {address}/{net.prefixlen} dev {bridge}")
          # sshd answers there, to this host.
          machine.succeed(f"timeout 5 bash -c 'exec 3<> /dev/tcp/{address}/22 && head -c 7 <&3' | grep -x SSH-2.0")
          return subnet, address


      def no_ssh(results):
          """A banner probe that got nothing from sshd."""
          assert results["SSH"].split()[0] != "0" and "SSH-2.0" not in results["SSH"], f"the worker reached the host's sshd: {results['SSH']}"


      def audit(task):
          return [json.loads(line) for line in machine.succeed(f"cat {AUDIT}/{task}/egress.jsonl").splitlines()]


      def passed(output, tests):
          """Each of the Go tests ran and passed."""
          for test in tests:
              assert f"--- PASS: {test} " in output, f"{test} did not pass:\n{output}"


      def switch(specialisation):
          """Switch to one of the test's specialisations, and wait for the panel."""
          rc, out = machine.execute(f"{TOPLEVEL}/specialisation/{specialisation}/bin/switch-to-configuration test 2>&1")
          print(out)
          assert rc == 0, f"the switch exited {rc}"
          # A switch may restart Docker, and the containers with it.
          machine.wait_for_unit("artex-panel.service")
          machine.wait_until_succeeds("docker exec artex true", timeout=60)


      def bound():
          """The runner's tasks and egress-audit are each one bind of data's."""
          for name in ["tasks", "egress-audit"]:
              data, runner = f"/var/lib/artex/data/{name}", f"/var/lib/artex/runner/{name}"
              machine.succeed(f"[ $(stat -c %d:%i {data}) = $(stat -c %d:%i {runner}) ]")
              count = machine.succeed(f"awk '$5 == \"{runner}\"' /proc/self/mountinfo | wc -l").strip()
              assert count == "1", f"{runner} is mounted {count} times"


      start_all()
      internet.wait_for_unit("dnsmasq.service")
      internet.wait_for_unit("nginx.service")
      machine.wait_for_unit("artex-runner.service", timeout=900)
      machine.wait_for_unit("artex-panel.service")
      machine.wait_until_succeeds("docker exec artex true", timeout=60)
      TOKEN = machine.succeed("cat ${tokenFile}")

      with subtest("the options set here take effect"):
          machine.succeed("curl -fsS http://[::1]:8787/ | grep -x panel")
          panel, runner = (json.loads(machine.succeed(f"docker inspect -f '{{{{json .}}}}' {name}")) for name in ["artex", "artex-runner"])
          env = {name: dict(entry.split("=", 1) for entry in container["Config"]["Env"]) for name, container in [("panel", panel), ("runner", runner)]}
          assert env["panel"]["ARTEX_LLM_PROVIDER"] == "anthropic" and env["panel"]["ARTEX_PG_DSN"] == "postgres://external", env["panel"]
          assert "ARTEX_EXPGRAPH" not in env["panel"] and "ARTEX_DOCKER_MEMORY_OBSERVE" not in env["runner"], env
          assert env["runner"]["ARTEX_WORKER_MEMORY_MIB"] == "1024", env["runner"]
          assert {"/srv/a:/srv/a:ro", "/srv/b:/srv/b:ro"} <= set(runner["HostConfig"]["Binds"]), runner["HostConfig"]["Binds"]
          machine.fail("test -e /run/artex-postgresql")
          machine.fail("systemctl cat postgresql.service")
          machine.fail("test -e /var/lib/artex/secrets/runner-token")
          machine.succeed("ip -4 addr show br-sandbox | grep -F 172.31.250.1/24 > /dev/null")

      with subtest("the runner's API needs the token"):
          code = machine.succeed("docker exec artex curl -s -o /dev/null -w '%{http_code}' http://artex-runner:8789/v1/health")
          assert code == "401", f"health without the token: HTTP {code}"
          health = json.loads(
              machine.succeed(f"docker exec artex curl -fsS -H 'Authorization: Bearer {TOKEN}' http://artex-runner:8789/v1/health")
          )
          assert health["ok"] and health["docker"], health
          assert health["landlock_mode"] == "enforce" and health["landlock_abi"] > 0, health

      with subtest("a task runs a command in a worker, as the executor, on a read-only root, with the extra packages"):
          results = run(
              TOKEN,
              "scoped",
              'echo UID=$(id -u); touch /etc/x 2> /dev/null && echo ROOT=rw || echo ROOT=ro; echo "HELLO=$(hello)"',
              domains=["inscope.test"],
          )
          assert results["UID"] == "10001" and results["ROOT"] == "ro", results
          assert results["HELLO"] == "Hello, world!", results
          image = machine.succeed("docker inspect --format '{{.Config.Image}}' artex-worker-scoped").strip()
          assert image == WORKER_IMAGE, f"the worker runs {image}"

      with subtest("Landlock confines the command, and leaves it the image's programs"):
          results = run(
              TOKEN,
              "scoped",
              """
              ls / > /dev/null 2>&1; echo "ROOT_LIST=$?"
              ls /nix/store > /dev/null; echo "STORE_LIST=$?"
              python3 -c 'import frida, requests; print("PYTHON=" + requests.__name__)'
              frida-ps --version > /dev/null; echo "FRIDA=$?"
              adb version | grep -q '^Android Debug Bridge'; echo "ADB=$?"
              artex-android-surface --help > /dev/null 2>&1; echo "SURFACE=$?"
              """,
              domains=["inscope.test"],
          )
          # The policy has no rule for /, which anyone may list without it.
          assert results["ROOT_LIST"] != "0", f"no Landlock policy applies: {results}"
          assert results["STORE_LIST"] == results["FRIDA"] == results["ADB"] == "0", results
          assert results["PYTHON"] == "requests" and results["SURFACE"] not in ("126", "127"), results

      with subtest("upstream's tests of the Landlock policy pass in the worker image"):
          for name, tests in [
              ("landlock", ["TestWorkerPolicyTable"]),
              ("artex-exec-wrap", ["TestExecModeAppliesWorkerPolicy", "TestExecModePolicyIsInheritedByDetachedChild", "TestExecModeRequiredEnforces"]),
          ]:
              # With ARTEX_LANDLOCK_TEST, a test that cannot run fails, rather than skip.
              out = machine.succeed(
                  "docker run --rm --pull=never --network none --user 10001:10001 --cap-drop ALL --security-opt no-new-privileges"
                  f" -e ARTEX_LANDLOCK_TEST=1 -v {GO_TESTS}/{name}.test:/usr/local/bin/go.test:ro {WORKER_IMAGE} go.test -test.v 2>&1"
              )
              passed(out, tests)

      with subtest("upstream's tests of its sandbox pass against these images"):
          machine.succeed(
              f"docker tag {WORKER_IMAGE} artex-worker:local",
              f"docker tag {PROXY_IMAGE} artex-egress-proxy:local",
          )
          # Each test that this pattern names skips itself without the variable.
          pattern = "^TestDocker(Sandbox|Landlock|Timeout|Command)|^TestArtexPot"
          out = machine.succeed(
              f"cd /tmp && ARTEX_SANDBOX_DOCKER_TEST=1 {GO_TESTS}/sandbox.test -test.v -test.run '{pattern}' 2>&1", timeout=600
          )
          print(out)
          assert out.count("\n--- PASS: ") >= 7 and "--- SKIP" not in out, out

      with subtest("upstream's test that shares a directory with the executor passes, as an ordinary user"):
          test = "TestShareWithExecGroupSkipsSocketsAndFIFOs"
          passed(machine.succeed(f"cd /tmp && runuser -u nobody -- {GO_TESTS}/server.test -test.v -test.run '^{test}$' 2>&1"), [test])

      with subtest("adb in the worker reaches the configured device through the egress proxy, and nothing else of its server"):
          internet.wait_until_succeeds(f"adb connect {ADB_SERIAL} && adb devices | grep -P '^{ADB_SERIAL}\\tdevice$'", timeout=60)
          results = run(
              TOKEN,
              "scoped",
              """
              echo "ID=$(adb shell id)"
              echo "DEVICES=$(adb devices | grep -c 'device$')"
              echo "OTHER=$(adb -s other shell id 2>&1)"
              adb reboot > /dev/null 2>&1; echo "REBOOT=$?"
              adb kill-server > /dev/null 2>&1
              """,
              domains=["inscope.test"],
          )
          assert results["ID"] == "uid=2000(shell)" and results["DEVICES"] == "1", results
          assert "uid=" not in results["OTHER"] and results["REBOOT"] != "0", results
          internet.succeed(f"adb devices | grep -P '^{ADB_SERIAL}\\tdevice$'")
          internet.fail("journalctl -u adb-device -o cat | grep reboot")

      with subtest("the worker has the panel's skills, as edited on this host, and cannot change them"):
          skill = machine.succeed("ls /var/lib/artex/skills").split()[0]
          machine.succeed(f"echo edited-here >> /var/lib/artex/skills/{skill}/SKILL.md")
          results = run(
              TOKEN,
              "scoped",
              f'echo "SKILL=$(tail -n 1 /app/skills/{skill}/SKILL.md)"; touch /app/skills/x 2> /dev/null && echo SKILLS=rw || echo SKILLS=ro',
              domains=["inscope.test"],
          )
          assert results == {"SKILL": "edited-here", "SKILLS": "ro"}, results

      with subtest("the in-scope site answers through the egress proxy, and the out-of-scope one is refused"):
          results = run(
              TOKEN,
              "scoped",
              """
              echo "IN=$(curl -sS --max-time 8 http://inscope.test/)"
              echo "SOCKS_IN=$(curl -sS --max-time 8 --proxy "$ALL_PROXY" http://inscope.test/)"
              echo "EXTRA_IN=$(w3m -dump_source http://inscope.test/)"
              probe OUT http://outscope.test/
              probe OUT_IP http://203.0.113.20/
              probe SOCKS_OUT --proxy "$ALL_PROXY" http://outscope.test/
              """,
              domains=["inscope.test"],
          )
          assert results["IN"] == f"ok {SITE['inscope']}", results
          assert results["SOCKS_IN"] == f"ok {SITE['inscope']}", results
          # worker.extraPackages' example: a program the worker lacks, through the proxy.
          assert results["EXTRA_IN"] == f"ok {SITE['inscope']}", results
          refused(results, "OUT")
          refused(results, "OUT_IP")
          assert results["SOCKS_OUT"].split()[0] == "000" and results["SOCKS_OUT"].split()[1] != "0", results
          decisions = {(entry["host"], entry["decision"]) for entry in audit("scoped")}
          for decision in [("inscope.test", "allow"), ("outscope.test", "deny"), (SITE["outscope"], "deny")]:
              assert decision in decisions, f"{decision} is not in the audit log: {decisions}"
          # The requests left through the host, from the proxy on egress-net.
          internet.succeed(f"grep -x '{HOST_ADDRESS} {SITE['inscope']} GET / HTTP/1.1' /var/log/nginx/probe.log")
          internet.fail(f"grep -F ' {SITE['outscope']} ' /var/log/nginx/probe.log")

      with subtest("the worker cannot get around the proxy"):
          results = run(
              TOKEN,
              "scoped",
              """
              probe DIRECT --noproxy '*' http://203.0.113.20/
              probe DIRECT_NAME --noproxy '*' http://outscope.test/
              getent hosts leak.outscope.test > /dev/null; echo "DNS=$?"
              """,
              domains=["inscope.test"],
          )
          unreached(results, "DIRECT")
          unreached(results, "DIRECT_NAME")
          # 2: getent found no address for a name that the internet's DNS has.
          assert results["DNS"] == "2", f"DNS: getent exited {results['DNS']}"
          internet.fail("journalctl -u dnsmasq -o cat | grep -F leak.outscope.test")
          internet.fail(f"grep -F ' {SITE['outscope']} ' /var/log/nginx/probe.log")

      with subtest("the worker has no engine socket"):
          results = run(
              TOKEN,
              "scoped",
              "for s in /var/run/docker.sock /run/docker.sock /run/containerd/containerd.sock; do test -e $s && echo SOCKET=$s; done; echo CHECKED=1",
          )
          assert results == {"CHECKED": "1"}, results
          mounts = json.loads(machine.succeed("docker inspect --format '{{json .Mounts}}' artex-worker-scoped"))
          assert not [m for m in mounts if "docker" in m["Source"] or "containerd" in m["Source"]], mounts

      with subtest("the worker cannot reach the runner's API or the panel, even with them in scope"):
          runner_ips = addresses("artex-runner")
          panel_ips = addresses("artex")
          gateways = machine.succeed(
              "docker network inspect -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' artex_default artex_runner-net egress-net capture-net"
          ).split()
          panel_addresses = panel_ips + gateways + HOST_ADDRESSES
          targets = {
              "RUNNER": "artex-runner:8789",
              "PANEL": "artex:8787",
              "PANEL_PROXY": "artex:8788",
              **{f"RUNNER_{i}": f"{ip}:8789" for i, ip in enumerate(runner_ips)},
              **{f"PANEL_{i}": f"{ip}:8787" for i, ip in enumerate(panel_addresses)},
              **{f"PANEL_PROXY_{i}": f"{ip}:8788" for i, ip in enumerate(panel_addresses)},
          }
          script = "".join(
              f"probe {name}_DIRECT --noproxy '*' http://{target}/ &\n"
              f"probe {name}_HTTP http://{target}/ &\n"
              f'probe {name}_SOCKS --proxy "$ALL_PROXY" http://{target}/ &\n'
              for name, target in targets.items()
          ) + "wait\n"
          for task, domains, cidrs in [
              ("scoped", ["inscope.test"], []),
              ("broad", ["artex", "artex-runner"], ["172.16.0.0/12", "192.168.0.0/16", "203.0.113.0/24"]),
          ]:
              results = run(TOKEN, task, script, domains=domains, cidrs=cidrs)
              assert len(results) == 3 * len(targets), results
              for name in results:
                  unreached(results, name)
              if task == "scoped":
                  refused(results, "RUNNER_HTTP")
                  refused(results, "PANEL_HTTP")

      with subtest("the worker reaches nothing on the host, sshd included"):
          _, address = host_on_bridge("scoped")
          # sshd answers from the stack's networks and docker0 too, which the rule leaves alone.
          for network, gateway in [("egress-net", "172.31.252.1"), ("bridge", "172.17.0.1")]:
              out = machine.succeed(f"docker run --rm --pull=never --network {network} --entrypoint socat {PANEL_IMAGE} -u -T 5 TCP:{gateway}:22 STDOUT")
              assert out.startswith("SSH-2.0"), f"from {network}, sshd on {gateway} sent {out!r}"
          results = run(
              TOKEN,
              "scoped",
              f"banner SSH {address} 22; echo \"IPV6=$(cat /proc/net/if_inet6 2> /dev/null | grep -cv ' lo$')\"",
              domains=["inscope.test"],
          )
          no_ssh(results)
          # The rule is IPv4's: the worker has no IPv6 address but loopback's.
          assert results["IPV6"] == "0", results

      with subtest("a host on a network of its own whose addresses fall in the pools still reaches this host"):
          machine.succeed("ip addr add 172.25.1.1/24 dev eth1")
          internet.succeed("ip addr add 172.25.1.10/24 dev eth1")
          internet.succeed("timeout 5 bash -c 'exec 3<> /dev/tcp/172.25.1.1/22 && head -c 7 <&3' | grep -x SSH-2.0")
          internet.succeed("ip addr del 172.25.1.10/24 dev eth1")
          machine.succeed("ip addr del 172.25.1.1/24 dev eth1")

      with subtest("a stop of the rule stops the task containers, then removes the table; a task's next command starts them again"):
          machine.succeed(f"[ -n \"$({TASK_CONTAINERS})\" ]")
          machine.succeed("systemctl stop artex-tasks-firewall")
          machine.succeed(f"[ -z \"$({TASK_CONTAINERS})\" ]")
          machine.fail("nft list table inet artex-tasks")
          machine.succeed("systemctl start artex-runner")
          assert run(TOKEN, "scoped", "echo DONE=1", domains=["inscope.test"]) == {"DONE": "1"}

      with subtest("a switch that changes the pools succeeds, and the task networks of the earlier ones stay off the host"):
          subnet, _ = host_on_bridge("scoped")
          switch("pools")
          machine.succeed(f"nft get element inet artex-tasks pools '{{ {subnet} }}'")
          # Once Docker is back, the rule holds the pools and the task networks, no more.
          machine.fail("nft get element inet artex-tasks pools '{ 172.27.255.0/24 }'")
          _, address = host_on_bridge("scoped")
          no_ssh(run(TOKEN, "scoped", f"banner SSH {address} 22", domains=["inscope.test"]))

      with subtest("with Docker stopped, a reload of the rule keeps its set and succeeds, and a start fails"):
          rule = machine.succeed("nft list set inet artex-tasks pools")
          start = machine.succeed("sed -n 's/^ExecStart=//p' /etc/systemd/system/artex-tasks-firewall.service").strip()
          machine.succeed("systemctl stop docker.socket docker.service", "systemctl reload artex-tasks-firewall")
          machine.fail(start)
          now = machine.succeed("nft list set inet artex-tasks pools")
          assert now == rule, f"the set went from {rule} to {now}"
          machine.succeed("systemctl start artex-runner artex-panel")
          machine.wait_until_succeeds("docker exec artex true", timeout=60)

      with subtest("a task from ARTEX before v0.7.3 runs on after an upgrade, on an isolated network, with its workspace"):
          label = "--label artex.managed_by=artex-runner --label artex.task=old"
          run(TOKEN, "old", "echo kept > /workspace/note", domains=["inscope.test"])
          # As the runner of v0.7.2 left it: no gateway options, and both containers there.
          machine.succeed(
              "docker rm -f artex-worker-old artex-egress-old",
              "docker network rm artex-task-old",
              f"docker network create --internal {label} artex-task-old",
              f"docker run -d --name artex-worker-old {label} --label artex.component=worker --network artex-task-old {PANEL_IMAGE}",
              f"docker run -d --name artex-egress-old {label} --label artex.component=egress-proxy --network artex-task-old {PANEL_IMAGE}",
          )
          other = machine.succeed("docker network inspect -f '{{.Id}}' artex-task-scoped")
          machine.succeed("systemctl restart artex-runner")
          machine.succeed("journalctl -u artex-runner -o cat | grep -F 'artex-task-old is from ARTEX before v0.7.3'")
          results = run(TOKEN, "old", 'echo "NOTE=$(cat note)"; echo "IN=$(curl -sS --max-time 8 http://inscope.test/)"', domains=["inscope.test"])
          assert results == {"NOTE": "kept", "IN": f"ok {SITE['inscope']}"}, results
          host_on_bridge("old")
          # An isolated network stays.
          assert machine.succeed("docker network inspect -f '{{.Id}}' artex-task-scoped") == other

      # Through docker-proxy, as a reverse proxy on the host would reach the panel's 8787.
      with subtest("a client of the host's 127.0.0.1 reaches the panel from 172.31.250.1, the address for ARTEX_TRUSTED_PROXIES"):
          machine.succeed("curl -fsS http://127.0.0.1:8788/peer")
          peers = [line.split()[1] for line in machine.succeed("docker exec artex cat /tmp/capture.log").splitlines() if line.startswith("peer ")]
          assert peers[-1].split(":")[0] == "172.31.250.1", peers

      # The real panel asks for capture only from its agent loop; the stand-in records what reaches artex:8788.
      with subtest("with capture on, the egress proxy hands the task's requests to artex:8788 on capture-net"):
          results = run(
              TOKEN,
              "captured",
              'echo "IN=$(curl -sS --max-time 8 http://inscope.test/)"; echo "CA=$(sha256sum < /etc/artex-capture/ca.pem | cut -d " " -f 1)"',
              domains=["inscope.test"],
              capture={"ca_cert_pem": CAPTURE_CA, "token": CAPTURE_TOKEN},
          )
          assert results["IN"] == "recorded", results
          assert results["CA"] == hashlib.sha256(CAPTURE_CA.encode()).hexdigest(), results
          heads = machine.succeed("docker exec artex cat /tmp/capture.log").splitlines()
          assert "GET http://inscope.test/ HTTP/1.1" in heads, heads
          markers = [base64.b64decode(h.split()[2]).decode() for h in heads if h.lower().startswith("proxy-authorization: basic ")]
          assert f"artex-capture:3129:{CAPTURE_TOKEN}:captured" in markers, markers

      with subtest("deleting a task removes its containers and network, and keeps its audit log"):
          response = json.loads(
              machine.succeed(f"docker exec artex curl -fsS -X DELETE -H 'Authorization: Bearer {TOKEN}' http://artex-runner:8789/v1/tasks/scoped")
          )
          assert response["deleted"], response
          machine.fail("docker container inspect artex-worker-scoped", "docker container inspect artex-egress-scoped", "docker network inspect artex-task-scoped")
          assert audit("scoped"), "the audit log is gone"

      with subtest("root in the panel can rename data's tasks, or put a link there, and the runner's binds stay on data's"):
          machine.succeed("install -d -m 0700 /srv/decoy")
          machine.succeed("docker exec artex sh -c 'mv /app/data/tasks /app/data/tasks.old && ln -s /srv/decoy /app/data/tasks'")
          # The panel only reads egress-audit.
          machine.fail("docker exec artex touch /app/data/egress-audit/probe")
          machine.fail("docker exec artex mv /app/data/egress-audit /app/data/egress-audit.old")
          run(TOKEN, "renamed", "touch /workspace/written")
          print(machine.succeed("ls -laR /srv/decoy /var/lib/artex/data/tasks.old/renamed 2>&1 || true"))
          machine.succeed("[ -z \"$(ls -A /srv/decoy)\" ]", "test -e /var/lib/artex/data/tasks.old/renamed/written")
          # As at boot, or after a rebuild.
          machine.fail("systemctl restart artex-setup")
          machine.succeed("journalctl -u artex-setup -o cat | grep -xF '/var/lib/artex/data/tasks is a link: refusing it'")
          machine.succeed("stat -c '%a %U' /srv/decoy | grep -x '700 root'")

      with subtest("once the link is gone, artex-setup binds the directory then at data/tasks for the runner"):
          machine.succeed("rm /var/lib/artex/data/tasks", "systemctl start artex-runner artex-panel")
          machine.wait_until_succeeds("docker exec artex true", timeout=60)
          bound()
          run(TOKEN, "fresh", "echo DONE=1")
          machine.succeed("test -d /var/lib/artex/data/tasks/fresh", "test ! -e /var/lib/artex/data/tasks.old/fresh")

      with subtest("artex-setup refuses a link where a state directory goes, rather than chmod its target"):
          audit_root = "/var/lib/artex/data/egress-audit"
          machine.succeed("install -d -m 0700 /srv/private")
          machine.succeed("systemctl stop artex-panel artex-runner", f"mv {audit_root} {audit_root}.real", f"ln -s /srv/private {audit_root}")
          machine.fail("systemctl restart artex-setup")
          machine.succeed(f"journalctl -u artex-setup -o cat | grep -xF '{audit_root} is a link: refusing it'")
          machine.succeed("stat -c '%a' /srv/private | grep -x 700")
          machine.succeed(f"rm {audit_root}", f"mv {audit_root}.real {audit_root}")

      with subtest("at shutdown, the rule stops the task containers while Docker still answers"):
          machine.succeed(f"[ -n \"$({TASK_CONTAINERS})\" ]", "rm -f /var/lib/artex-test/rule-stopped")
          machine.shutdown()
          machine.start()
          machine.wait_for_unit("artex-runner.service", timeout=300)
          machine.wait_for_unit("artex-panel.service")
          machine.wait_until_succeeds("docker exec artex true", timeout=60)
          stopped = machine.succeed("cat /var/lib/artex-test/rule-stopped").split()
          assert stopped == ["docker=up", "running=0"], f"after the rule's stop: {stopped}"

      # A reboot comes back to the first pools: the tasks since the switch have networks of earlier ones.
      with subtest("after a reboot, the runner's binds are data's again, and the task networks of earlier pools stay off the host"):
          subnet, address = host_on_bridge("fresh")
          assert subnet.startswith("10.210."), subnet
          bound()
          machine.succeed(f"nft get element inet artex-tasks pools '{{ {subnet} }}'")
          no_ssh(run(TOKEN, "fresh", f"banner SSH {address} 22"))
          run(TOKEN, "rebooted", "echo DONE=1")
          machine.succeed("test -d /var/lib/artex/data/tasks/rebooted")

      with subtest("with the nftables firewall and a strict reverse-path filter, tasks reach their scope, and not the host"):
          switch("nftables")
          machine.succeed("systemctl is-active nftables.service")
          machine.succeed("nft list chain inet nixos-fw rpfilter-allow | grep -F 'ARTEX task networks'")
          in_scope = 'echo "IN=$(curl -sS --max-time 8 http://inscope.test/)"; probe OUT http://outscope.test/'
          results = run(TOKEN, "nftables", in_scope, domains=["inscope.test"])
          assert results["IN"] == f"ok {SITE['inscope']}", results
          refused(results, "OUT")
          _, address = host_on_bridge("nftables")
          no_ssh(run(TOKEN, "nftables", f"banner SSH {address} 22", domains=["inscope.test"]))
    '';
}
