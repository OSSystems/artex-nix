{
  pkgs,
  flake,
  perSystem,
  ...
}:
let
  inherit (pkgs) lib;

  subnet = "172.31.250.0/24";
  gateway = "172.31.250.1";
  subnet6 = "fd00:a7e::/64";
  gateway6 = "fd00:a7e::1";
  bridge = "br-artex";

  # Short, so that the test can wait for an address to expire.
  timeout = 20;

  # Stands in for a service on the guard host, such as a forward proxy, that bypasses the allowlist.
  hostPort = 8080;
  hostSite = pkgs.writeTextDir "index.html" "host";
  holdPort = 8082;

  site = {
    allowed = "192.168.1.10";
    api = "192.168.1.11";
    runtime = "192.168.1.12";
    cached = "192.168.1.13";
    blocked = "192.168.1.20";
    scope = "192.168.1.30";
    scopeRuntime = "192.168.1.31";
    outside = "192.168.1.40";
    # Resolved for an allowed name that may not resolve to a private address.
    rebind = "192.168.1.50";
  };

  # The clouds' metadata service, and a client in CGNAT, as Tailscale's are: both in the never set.
  metadata = "169.254.169.254";
  cgnat = "100.64.1.1";
  # In 198.18.0.0/15, for benchmarks: not public, and not filtered by dnsmasq.
  benchmark = "198.18.0.1";

  # An address of the hosts' LAN that no host has.
  forged = "192.168.1.99";

  # TEST-NET-1: nothing answers there, so an answer can only come from the guard.
  nowhere = "192.0.2.53";

  # A download slow enough to still be running when the test cuts it.
  slowRoot = pkgs.runCommand "egress-guard-slow" { } ''
    mkdir $out
    head -c 2097152 /dev/zero > $out/slow
  '';

  probeImage = pkgs.dockerTools.buildImage {
    name = "egress-probe";
    tag = "latest";
    copyToRoot = pkgs.buildEnv {
      name = "egress-probe-root";
      paths = with pkgs; [
        curlMinimal
        dig
        busybox
      ];
      pathsToLink = [ "/bin" ];
      ignoreCollisions = true;
    };
    extraCommands = "mkdir -m 1777 tmp";
    config = {
      Cmd = [
        "/bin/sleep"
        "86400"
      ];
      Env = [ "PATH=/bin" ];
    };
  };

  evalWith =
    modules:
    (pkgs.nixos {
      imports = [ flake.nixosModules.egress-guard ] ++ modules;
      boot.loader.grub.enable = false;
      fileSystems."/" = {
        device = "/dev/vda";
        fsType = "ext4";
      };
      system.stateVersion = lib.mkDefault lib.trivial.release;
      services.artex.egressGuard.enable = true;
    }).config;

  # Filter failing assertions first: some messages evaluate only when their assertion fails.
  refusals =
    modules:
    lib.filter (lib.hasPrefix "services.artex.egressGuard") (
      map (assertion: assertion.message) (
        lib.filter (assertion: !assertion.assertion) (evalWith modules).assertions
      )
    );

  refused = modules: needle: lib.any (lib.hasInfix needle) (refusals modules);

  complete = {
    services.artex.egressGuard = {
      interface = bridge;
      inherit subnet6;
      filterHost = true;
      scopeListsDir = "/var/lib/egress-scope";
    };
  };
  strict.networking.firewall.checkReversePath = "strict";

  # Only the version is faked, so nixpkgs need not keep an old kernel. NixOS
  # extends the set to patch the kernel: `extend` returns this one unchanged.
  oldKernel.boot.kernelPackages =
    let
      kernelPackages = pkgs.linuxPackages // {
        kernel = pkgs.linuxPackages.kernel // {
          version = "6.11.0";
        };
        extend = _: kernelPackages;
      };
    in
    kernelPackages;

  evalChecks = {
    "a complete configuration is accepted" = refusals [ complete ] == [ ];
    "every mode but off is refused on a kernel that does not refresh an address's expiry" =
      lib.all
        (
          mode:
          refused [
            complete
            oldKernel
            { services.artex.egressGuard.mode = mode; }
          ] "Linux 6.12"
        )
        [
          null
          "enforce"
          "monitor"
        ];
    "off is accepted on a kernel that does not refresh an address's expiry" =
      refusals [
        complete
        oldKernel
        { services.artex.egressGuard.mode = "off"; }
      ] == [ ];
    "a flush of the ruleset, which deletes Docker's rules, is refused" = refused [
      complete
      { system.stateVersion = "23.05"; }
    ] "flushRuleset";
    "with the flush turned off, an old stateVersion is accepted" =
      refusals [
        complete
        {
          system.stateVersion = "23.05";
          networking.nftables.flushRuleset = false;
        }
      ] == [ ];
    "matching by source address is refused with a loose reverse-path filter" =
      refused [ ]
        "reverse-path filter";
    "matching by source address is accepted with a strict reverse-path filter" =
      refusals [ strict ] == [ ];
    "the host filter with IPv6 and no interface is refused" = refused [
      strict
      {
        services.artex.egressGuard = {
          filterHost = true;
          inherit subnet6;
        };
      }
    ] "link-local";
    "monitor and off are accepted with a loose reverse-path filter, no interface, and the host filter with IPv6" =
      lib.all
        (
          mode:
          refusals [
            {
              services.artex.egressGuard = {
                inherit mode subnet6;
                filterHost = true;
              };
            }
          ] == [ ]
        )
        [
          "monitor"
          "off"
        ];
    "scope lists in the Nix store are refused" =
      !(builtins.tryEval (
        builtins.deepSeq
          (evalWith [
            complete
            { services.artex.egressGuard.scopeListsDir = lib.mkForce "${pkgs.emptyDirectory}"; }
          ]).services.artex.egressGuard.scopeListsDir
          true
      )).success;
  };

  failedEvalChecks = lib.attrNames (lib.filterAttrs (_: passed: !passed) evalChecks);

  ctl = lib.getExe (evalWith [ complete ]).system.build.artexEgressGuardCtl;

  ctlTests = pkgs.runCommand "egress-guard-ctl-tests" { } ''
    ${lib.getExe (
      pkgs.writeShellApplication {
        name = "egress-guard-ctl-tests";
        text = ''
          # shellcheck source=/dev/null disable=SC2034,SC2154
          source ${ctl}

          fail() {
            echo "FAIL: $*" >&2
            exit 1
          }
          expect() {
            [ "$2" = "$3" ] || fail "$1: expected [$2], got [$3]"
          }
          refuses() {
            local out
            if out=$("$@" 2>&1); then
              fail "$* succeeded: $out"
            fi
            echo "$out"
          }

          lists_dir=$(mktemp -d)
          static=$(mktemp)
          echo static.test > "$static"
          # Each line after the first is one file that must be refused.
          check() {
            local name=$1 pattern=$2 good=$3 expected=$4 bad
            shift 4
            printf '%s\n' "$good" > "$lists_dir/$name"
            expect "$name" "$expected" "$(entries "$static" "$name" "$pattern" "$(scope_file "$name")" 2> /dev/null)"
            for bad in "$@"; do
              printf 'ok.test\n%s\n' "$bad" > "$lists_dir/$name"
              refuses entries "$static" "$name" "$pattern" "$(scope_file "$name")" | grep -F "malformed entry"
            done
          }
          check scope-domains.txt "''${domain_re:?}" $'# from export-scope.sh\n*.Runtime.test\n .a_b.ORG # comment\n\n.dot.test' \
            $'static.test\nruntime.test\na_b.org\ndot.test' bad/entry -dash.test
          check scope-cidrs.txt "''${cidr_re:?}" $'192.0.2.0/24\nfd00::/8\n198.51.100.7' \
            $'static.test\n192.0.2.0/24\n198.51.100.7' 999.1.1.1 10.0.0.0/33 10.0.0.0/ 10.0.0 example.com

          echo "all control script tests passed"
        '';
      }
    )}
    mkdir $out
  '';

  # From the packaged source, so that a bump of ARTEX checks the lists again.
  guardSource = "${perSystem.self.artex.src}/egress-guard";

  neverTest = pkgs.runCommand "egress-guard-never" { } ''
    # The addresses of entrypoint.sh's loop over never_cidr. 100.100.100.200 is in 100.64.0.0/10.
    sed -n '/for never_cidr in/,/do$/p' ${guardSource}/entrypoint.sh \
      | grep -oE '[0-9]+(\.[0-9]+){3}/[0-9]+' | sed 's|/32$||' | grep -vxF 100.100.100.200 | sort > upstream
    test -s upstream
    grep -A3 'set never {' ${
      lib.last (
        lib.splitString " " (
          lib.head (evalWith [ ]).systemd.services.artex-egress-guard-table.serviceConfig.ExecStart
        )
      )
    } | grep -oE '[0-9]+(\.[0-9]+){3}(/[0-9]+)?' | sort > module
    diff -u upstream module
    mkdir $out
  '';

  baseDomainsTest = pkgs.runCommand "egress-guard-base-domains" { } ''
    # The subshell keeps the script's shell options and PATH from the build's shell.
    (source ${ctl} && read_list ${guardSource}/lists/base-domains.txt) | sort > upstream
    printf '%s\n' ${lib.escapeShellArgs (evalWith [ ]).services.artex.egressGuard.baseDomains} \
      | sort > module
    diff -u upstream module
    mkdir $out
  '';

  upstreamDefaults = {
    scopeCidrs = lib.mkForce [ ];
    scopeListsDir = lib.mkForce null;
    subnet6 = lib.mkForce null;
    filterHost = lib.mkForce false;
  };
in
assert lib.assertMsg (
  failedEvalChecks == [ ]
) "egress-guard evaluation checks failed: ${lib.concatStringsSep "; " failedEvalChecks}";
(pkgs.testers.runNixOSTest {
  name = "egress-guard";

  passthru = { inherit ctlTests baseDomainsTest neverTest; };

  nodes.internet =
    { nodes, ... }:
    {
      networking.interfaces.eth1.ipv4.addresses =
        map
          (address: {
            inherit address;
            prefixLength = 24;
          })
          (
            lib.attrValues site
            ++ [
              metadata
              cgnat
              benchmark
            ]
          );
      # Replies to the containers' IPv6 addresses, in case Docker does not NAT them.
      networking.interfaces.eth1.ipv6.routes =
        let
          parts = lib.splitString "/" subnet6;
        in
        [
          {
            address = lib.head parts;
            prefixLength = lib.toInt (lib.last parts);
            via = nodes.guard.networking.primaryIPv6Address;
          }
        ];
      networking.firewall.allowedTCPPorts = [
        53
        80
      ];
      networking.firewall.allowedUDPPorts = [ 53 ];

      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          no-resolv = true;
          log-queries = true;
          address = [
            "/allowed.test/${site.allowed}"
            "/api.allowed.test/${site.api}"
            "/runtime.test/${site.runtime}"
            "/blocked.test/${site.blocked}"
            "/metadata.test/${metadata}"
            "/benchmark.allowed.test/${benchmark}"
            "/rebind.example/${site.rebind}"
          ];
          # Cacheable far longer than the guard keeps an address.
          host-record = "cached.test,${site.cached},3600";
        };
      };

      services.nginx = {
        enable = true;
        appendHttpConfig = ''
          log_format probe '$server_addr $request';
          access_log /var/log/nginx/probe.log probe;
        '';
        virtualHosts.default = {
          default = true;
          locations."/".return = "200 'ok $server_addr'";
          locations."= /slow" = {
            root = slowRoot;
            extraConfig = "limit_rate 4k;";
          };
        };
      };
    };

  nodes.guard =
    { nodes, ... }:
    {
      imports = [ flake.nixosModules.egress-guard ];

      virtualisation = {
        docker.enable = true;
        memorySize = 2048;
        diskSize = 4096;
      };

      services.artex.egressGuard = {
        enable = true;
        interface = bridge;
        inherit subnet6 timeout;
        baseDomains = [
          "allowed.test"
          "cached.test"
          "metadata.test"
          "rebind.example"
        ];
        # The test's sites are in 192.168.1.0/24.
        rebindDomains = [ "test" ];
        scopeCidrs = [ "${site.scope}/32" ];
        scopeListsDir = "/var/lib/egress-scope";
        upstreamServers = [ nodes.internet.networking.primaryIPAddress ];
        filterHost = true;
      };

      # Open in the host firewall, so that only the guard can refuse it.
      networking.firewall.allowedTCPPorts = [
        hostPort
        holdPort
      ];
      boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = true;
      networking.interfaces.eth1.ipv4.routes =
        map
          (address: {
            inherit address;
            prefixLength = 32;
            via = nodes.internet.networking.primaryIPAddress;
          })
          [
            metadata
            cgnat
            benchmark
          ];

      # Lowered, so that a burst of queries goes over journald's per-unit limit.
      services.journald.settings.Journal = {
        RateLimitBurst = 50;
        RateLimitIntervalSec = "30s";
      };

      specialisation.monitor.configuration.services.artex.egressGuard.mode = "monitor";
      specialisation.off.configuration.services.artex.egressGuard.mode = "off";
      specialisation.wider.configuration.services.artex.egressGuard.scopeCidrs = [ "203.0.113.0/24" ];
      specialisation.unfiltered-host.configuration.services.artex.egressGuard.filterHost =
        lib.mkForce false;
      specialisation.disabled.configuration = {
        services.artex.egressGuard.enable = lib.mkForce false;
        # As on a host whose own firewall is nftables: the guard's table goes in a reload.
        networking.nftables.enable = true;
      };
      specialisation.defaults.configuration.services.artex.egressGuard = upstreamDefaults;
      specialisation.wrong-interface.configuration.services.artex.egressGuard.interface =
        lib.mkForce "br-typo";
      specialisation.enforce.configuration = {
        services.artex.egressGuard = upstreamDefaults // {
          mode = "enforce";
          interface = lib.mkForce null;
        };
        networking.firewall.checkReversePath = "strict";
      };
    };

  testScript =
    { nodes, ... }:
    ''
      import json
      import re

      GATEWAY = "${gateway}"
      GATEWAY6 = "${gateway6}"
      BRIDGE = "${bridge}"
      GUARD = "${nodes.guard.networking.primaryIPAddress}"
      INTERNET = "${nodes.internet.networking.primaryIPAddress}"
      INTERNET6 = "${nodes.internet.networking.primaryIPv6Address}"
      NOWHERE = "${nowhere}"
      FORGED = "${forged}"
      METADATA = "${metadata}"
      CGNAT = "${cgnat}"
      BENCHMARK = "${benchmark}"
      SITE = json.loads('${builtins.toJSON site}')
      HOST_PORT = ${toString hostPort}
      HOLD_PORT = ${toString holdPort}
      TIMEOUT = ${toString timeout}
      HOST = [GUARD, GATEWAY, f"[{GATEWAY6}]"]
      SCOPE_DIR = "/var/lib/egress-scope"
      NFT = "${lib.getExe' pkgs.nftables "nft"}"


      def run(command):
          """Run a command in the probe container; return (exit code, output)."""
          return guard.execute(f"docker exec probe {command}")


      def get(target, timeout=5):
          # Verbose, so that a refusal shows the error it came from.
          return run(f"curl -gsSv --max-time {timeout} http://{target}/ 2>&1")


      def answers(target, body):
          guard.wait_until_succeeds(
              f"docker exec probe curl -gsS --max-time 5 http://{target}/ | grep -qx '{body}'",
              timeout=60,
          )


      def reaches(target, address):
          answers(target, f"ok {address}")


      def refused(target):
          # Resolved (else curl exits 6), then rejected by the guard, not an unreachable host.
          rc, out = get(target)
          assert rc == 7 and "Connection refused" in out, f"{target}: expected a refused connection, got {rc}: {out}"


      def dropped(target):
          rc, out = get(target, timeout=3)
          assert rc == 28, f"{target}: expected a timeout (curl exit 28), got {rc}: {out}"


      def logged(mode, address):
          guard.wait_until_succeeds(
              f"journalctl -k -o cat | grep -E '^ARTEX-EGRESS-{mode} .* DST={address} .* DPT=80 '",
              timeout=30,
          )


      def allow_set():
          """The allow set: address, then seconds until it expires."""
          listing = json.loads(guard.succeed("nft -j list set inet artex-egress-guard allow"))
          return {
              elem["elem"]["val"]: elem["elem"]["expires"]
              for item in listing["nftables"]
              for elem in item.get("set", {}).get("elem", [])
              if isinstance(elem, dict)
          }


      def expires(address):
          left = allow_set().get(address)
          assert left is not None, f"{address} is not in the allow set"
          return left


      def link_local(where, device):
          """The IPv6 link-local address of a device, once it can be used."""
          show = f"{where}ip -6 -o addr show dev {device} scope link"
          guard.wait_until_succeeds(f"{show} | grep -v tentative | grep -q inet6", timeout=30)
          return guard.succeed(show).split()[3].split("/")[0]


      def internet_traffic():
          requests = internet.succeed("wc -l < /var/log/nginx/probe.log").strip()
          queries = internet.succeed("journalctl -u dnsmasq -o cat | grep -c 'query\\[' || true").strip()
          return (requests, queries)


      def count(name, match):
          """From now on, count the packets the internet host gets that match."""
          internet.succeed(
              f"{NFT} add counter inet count {name}",
              f"{NFT} add rule inet count packets {match} counter name {name}",
          )


      def counted(name):
          listing = json.loads(internet.succeed(f"{NFT} -j list counter inet count {name}"))
          return next(item["counter"]["packets"] for item in listing["nftables"] if "counter" in item)


      def download(host, address, name):
          """Start a slow download in the probe container; /tmp/{name}.rc gets curl's exit code."""
          # After a cut, the client notices only when it sends: keepalive probes make it send.
          guard.succeed(
              f"docker exec -d probe sh -c 'curl -s --keepalive-time 1 -o /tmp/{name} http://{host}/slow;"
              f" echo $? > /tmp/{name}.rc'"
          )
          internet.wait_until_succeeds(f"ss -Htn state established | grep -q '{address}:80 '", timeout=30)
          guard.wait_until_succeeds(f"docker exec probe test -s /tmp/{name}", timeout=30)


      def cut_off(name):
          guard.wait_until_succeeds(f"docker exec probe test -s /tmp/{name}.rc", timeout=30)
          rc = guard.succeed(f"docker exec probe cat /tmp/{name}.rc").strip()
          assert rc != "0", f"the download {name} finished"


      def kept(name):
          """Assert that the download still runs, then end it."""
          # Long enough for the client to notice a cut.
          guard.succeed("sleep 5")
          rc, out = guard.execute(f"docker exec probe cat /tmp/{name}.rc")
          assert rc != 0, f"the download {name} ended with curl exit code {out.strip()}"
          size = int(guard.succeed(f"docker exec probe stat -c %s /tmp/{name}"))
          guard.wait_until_succeeds(f"[ $(docker exec probe stat -c %s /tmp/{name}) -gt {size} ]", timeout=30)
          guard.succeed(f"docker exec probe test ! -e /tmp/{name}.rc", f"docker exec probe pkill -f '/tmp/{name} '")


      def switch(to=None, check=True):
          """Switch to the test's configuration, or to its specialisation `to`."""
          system = "${nodes.guard.system.build.toplevel}" + (f"/specialisation/{to}" if to else "")
          command = f"{system}/bin/switch-to-configuration test"
          if check:
              guard.succeed(command)
          else:
              guard.execute(command)


      start_all()
      internet.wait_for_unit("dnsmasq.service")
      internet.wait_for_unit("nginx.service")
      guard.wait_for_unit("docker.service")
      guard.wait_for_unit("artex-egress-guard.service")
      RECORD = "/run/artex-egress-guard.record"

      with subtest("Docker's rules and the guard's are separate nf_tables tables"):
          # Docker 29 on NixOS writes through iptables-nft, so DOCKER-USER is in table ip filter.
          print(guard.succeed("nft list tables"))
          print(guard.succeed("nft list chain ip filter DOCKER-USER"))
          guard.succeed("nft list table inet artex-egress-guard")

      guard.succeed(
          "docker load -i ${probeImage}",
          f"docker network create --ipv6 --subnet ${subnet} --gateway {GATEWAY} --subnet ${subnet6} --gateway {GATEWAY6}"
          f" -o com.docker.network.bridge.name={BRIDGE} guarded",
          f"docker run -d --name probe --restart unless-stopped --network guarded --dns {GATEWAY} egress-probe:latest",
          f"systemd-run --unit=host-http ${pkgs.busybox}/bin/httpd -f -p {HOST_PORT} -h ${hostSite}",
          f"systemd-run --unit=host-hold ${lib.getExe' pkgs.socat "socat"} -u TCP6-LISTEN:{HOLD_PORT} CREATE:/tmp/held",
      )
      link_local("docker exec probe ", "eth0")
      bridge_ll = link_local("", BRIDGE)
      # Counts packets before the internet host's own filters see them.
      internet.succeed(
          f"{NFT} add table inet count",
          f"{NFT} add chain inet count packets '{{ type filter hook prerouting priority -400; }}'",
      )

      with subtest("allowed.test answers"):
          reaches("allowed.test", SITE["allowed"])
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'mode not set and the scope lists have entries: enforce'")

      with subtest("blocked.test is refused and logged"):
          refused("blocked.test")
          logged("enforce", SITE["blocked"])
          internet.fail(f"grep -q '^{SITE['blocked']} ' /var/log/nginx/probe.log")

      with subtest("an address outside the scope is refused and logged"):
          refused(SITE["outside"])
          logged("enforce", SITE["outside"])

      with subtest("a scope CIDR is reachable"):
          reaches(SITE["scope"], SITE["scope"])

      with subtest("the host is refused, except DNS, neighbour discovery and replies to its own connections"):
          # Refused by the guard, so the IPv6 gateway was resolved first.
          for address in HOST:
              refused(f"{address}:{HOST_PORT}")
          # From a link-local address: the bridge's name catches it.
          refused(f"[{bridge_ll}%25eth0]:{HOST_PORT}")
          guard.succeed(
              "docker exec probe sh -c 'mkdir -p /www && echo container > /www/index.html'",
              "docker exec -d probe httpd -f -p 8081 -h /www",
          )
          for field in ["IPAddress", "GlobalIPv6Address"]:
              address = guard.succeed(
                  f"docker inspect -f '{{{{range .NetworkSettings.Networks}}}}{{{{.{field}}}}}{{{{end}}}}' probe"
              ).strip()
              url = f"http://[{address}]:8081/" if ":" in address else f"http://{address}:8081/"
              guard.wait_until_succeeds(f"${pkgs.busybox}/bin/wget -qO- {url} | grep -qx container", timeout=30)

      with subtest("IPv6 egress from subnet6 is dropped"):
          dropped(f"[{INTERNET6}]")
          # The packets reached the guard: the container resolved its gateway.
          guard.succeed(f"docker exec probe ip -6 neigh show {GATEWAY6} | grep -q lladdr")

      with subtest("a forged source address does not get past the guard"):
          # Forging needs only Docker's default CAP_NET_RAW; NET_ADMIN here just lets curl use it.
          count("forged", f"ip saddr {FORGED}")
          guard.succeed(
              "docker run -d --name forger --cap-add NET_ADMIN --network guarded egress-probe:latest",
              f"docker exec forger ip addr add {FORGED}/32 dev eth0",
          )
          # To the scope too, which a source in the subnet reaches.
          for address in [SITE["outside"], SITE["scope"]]:
              guard.execute(f"docker exec forger curl -sS --max-time 3 --interface {FORGED} http://{address}/")
              guard.wait_until_succeeds(
                  f"journalctl -k -o cat | grep -E '^ARTEX-EGRESS-spoofed .* SRC={FORGED} DST={address} '",
                  timeout=30,
              )
          leaked = counted("forged")
          assert leaked == 0, f"{leaked} packets from {FORGED} reached the internet host"
          guard.succeed("docker rm -f forger")

      with subtest("an allowed name that resolves to a private address gets no answer, and does not allow it"):
          out = guard.succeed(f"docker exec probe dig +short @{GATEWAY} rebind.example")
          assert out.strip() == "", f"rebind.example got an answer: {out}"
          # dnsmasq does not filter the answer to ANY; it must not fill the set with it either.
          guard.succeed(f"docker exec probe dig +short @{GATEWAY} rebind.example ANY")
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep -i 'DNS-rebind attack detected: rebind.example'")
          assert SITE["rebind"] not in allow_set(), "the private address was allowed"
          refused(SITE["rebind"])

      with subtest("the metadata service is refused, though its name is allowed"):
          refused("metadata.test")
          assert METADATA in allow_set(), "metadata.test's address did not enter the allow set"
          logged("never", METADATA)

      with subtest("a name does not open an address that is neither public nor private, and a scope CIDR does"):
          refused("benchmark.allowed.test")
          assert BENCHMARK in allow_set(), "benchmark.allowed.test's address did not enter the allow set"
          guard.succeed(f"nft add element inet artex-egress-guard scope '{{ {BENCHMARK} }}'")
          reaches(BENCHMARK, BENCHMARK)
          guard.succeed(f"nft delete element inet artex-egress-guard scope '{{ {BENCHMARK} }}'")

      with subtest("a client in CGNAT reaches a port the network publishes, and a request from the metadata service's address gets no reply"):
          guard.succeed(
              "docker run -d --name published -p 8083:8081 --network guarded egress-probe:latest"
              " sh -c 'mkdir /www && echo published > /www/index.html && httpd -f -p 8081 -h /www'"
          )
          internet.wait_until_succeeds(f"curl -sS --max-time 5 --interface {CGNAT} http://{GUARD}:8083/ | grep -x published", timeout=30)
          count("replies", f"ip saddr {GUARD} ip daddr {METADATA} tcp sport 8083")
          internet.fail(f"curl -sS --max-time 3 --interface {METADATA} http://{GUARD}:8083/")
          # The request did arrive: the guard refused the reply to it.
          guard.succeed(f"journalctl -k -o cat | grep -E '^ARTEX-EGRESS-never .* DST={METADATA} .* SPT=8081 '")
          assert counted("replies") == 0, "the container's reply to the metadata service's address got out"
          guard.succeed("docker rm -f published")

      with subtest("DNS sent to another server goes to the guard"):
          refused(SITE["api"])
          for transport in ["", "+tcp"]:
              out = guard.succeed(
                  f"docker exec probe dig +short {transport} +time=2 +tries=1 @{NOWHERE} api.allowed.test"
              )
              assert out.strip() == SITE["api"], f"unexpected answer: {out}"
          guard.succeed(f"docker exec probe dig +short +time=2 +tries=1 @{INTERNET} redirected.allowed.test")
          guard.succeed(
              "journalctl -u artex-egress-guard -o cat"
              " | grep -E 'query\\[A\\] redirected\\.allowed\\.test from 172\\.31\\.250\\.'"
          )
          # The redirected answer was for an allowed name, so its address is allowed.
          reaches(SITE["api"], SITE["api"])

      with subtest("an answer refreshes the expiry of the address"):
          guard.succeed(f"docker exec probe dig +short @{GATEWAY} allowed.test")
          first = expires(SITE["allowed"])
          guard.succeed("sleep 3")
          waited = expires(SITE["allowed"])
          assert waited < first, f"expiry does not count down: {first}s, then {waited}s"
          guard.succeed(f"docker exec probe dig +short @{GATEWAY} allowed.test")
          refreshed = expires(SITE["allowed"])
          assert refreshed > waited, f"expiry not refreshed: {waited}s before the answer, {refreshed}s after"

      with subtest("an answer from the resolver's cache still finds its address allowed"):
          answer = guard.succeed(f"docker exec probe dig +noall +answer @{GATEWAY} cached.test").split()
          assert int(answer[1]) <= TIMEOUT // 2, f"TTL handed out for cached.test: {answer}"
          reaches("cached.test", SITE["cached"])
          guard.wait_until_fails(
              f"nft list set inet artex-egress-guard allow | grep -qwF {SITE['cached']}",
              timeout=TIMEOUT + 10,
          )
          reaches("cached.test", SITE["cached"])

      with subtest("the scope files apply on restart, which drops the addresses allowed before"):
          # A stale address, as upstream's selftest seeds one.
          guard.succeed(f"nft add element inet artex-egress-guard allow '{{ {SITE['outside']} }}'")
          reaches(SITE["outside"], SITE["outside"])
          refused("runtime.test")
          refused(SITE["scopeRuntime"])
          guard.succeed(
              f"mkdir -p {SCOPE_DIR}",
              f"printf '# from export-scope.sh\\n*.Runtime.test\\n' > {SCOPE_DIR}/scope-domains.txt",
              f"printf '{SITE['scopeRuntime']}\\nfd00::/8\\n' > {SCOPE_DIR}/scope-cidrs.txt",
              "systemctl restart artex-egress-guard",
          )
          refused(SITE["outside"])
          reaches("runtime.test", SITE["runtime"])
          reaches(SITE["scopeRuntime"], SITE["scopeRuntime"])
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'skipped fd00::/8'")

      # Downloads from allowed.test: its address is allowed by a DNS answer, and a restart empties the
      # allow set, so a cut connection cannot come back.
      with subtest("a restart with the same scope keeps open connections"):
          download("allowed.test", SITE["allowed"], "same-scope")
          guard.succeed("systemctl restart artex-egress-guard")
          kept("same-scope")

      with subtest("a restart that only adds a scope entry keeps open connections"):
          download("allowed.test", SITE["allowed"], "added-entry")
          guard.succeed(f"echo 198.51.100.0/24 >> {SCOPE_DIR}/scope-cidrs.txt", "systemctl restart artex-egress-guard")
          kept("added-entry")

      with subtest("a restart that revokes a scope entry cuts the connections open to it"):
          download(SITE["scopeRuntime"], SITE["scopeRuntime"], "revoked")
          guard.succeed(f"printf 'fd00::/8\\n' > {SCOPE_DIR}/scope-cidrs.txt", "systemctl restart artex-egress-guard")
          cut_off("revoked")
          guard.succeed(
              f"journalctl -u artex-egress-guard -o cat | grep -F 'let more through: cidr {SITE['scopeRuntime']}'"
          )
          refused(SITE["scopeRuntime"])
          guard.succeed(
              f"printf '{SITE['scopeRuntime']}\\nfd00::/8\\n' > {SCOPE_DIR}/scope-cidrs.txt",
              "systemctl restart artex-egress-guard",
          )
          reaches(SITE["scopeRuntime"], SITE["scopeRuntime"])

      with subtest("a rebuild that only adds a scope entry keeps open connections, and one that removes it cuts them"):
          download("allowed.test", SITE["allowed"], "rebuild-added")
          switch("wider")
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'scope CIDRs: 3'")
          kept("rebuild-added")
          download("allowed.test", SITE["allowed"], "rebuild-removed")
          switch()
          cut_off("rebuild-removed")

      with subtest("a rebuild that changes only the guard's rules cuts open connections"):
          download("allowed.test", SITE["allowed"], "other-rules")
          switch("unfiltered-host")
          cut_off("other-rules")
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'let more through: rules '")
          switch()

      with subtest("a malformed scope file keeps egress closed"):
          guard.succeed(f"echo 'bad/entry' >> {SCOPE_DIR}/scope-domains.txt")
          guard.fail("systemctl restart artex-egress-guard")
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'FATAL: setup failed'")
          dropped(SITE["allowed"])
          dropped(SITE["scope"])
          guard.succeed(f"sed -i '/bad/d' {SCOPE_DIR}/scope-domains.txt", "systemctl restart artex-egress-guard")
          reaches("allowed.test", SITE["allowed"])

      with subtest("a start after one that failed with egress closed keeps open connections"):
          download("allowed.test", SITE["allowed"], "failed-start")
          guard.succeed(f"echo 'bad/entry' >> {SCOPE_DIR}/scope-domains.txt")
          guard.fail("systemctl restart artex-egress-guard")
          guard.succeed(f"sed -i '/bad/d' {SCOPE_DIR}/scope-domains.txt", "systemctl restart artex-egress-guard")
          kept("failed-start")

      with subtest("with the resolver down, nothing new gets out"):
          traffic_before = internet_traffic()
          guard.succeed("systemctl stop artex-egress-guard")
          dropped(SITE["allowed"])
          dropped(SITE["scope"])
          for server in [NOWHERE, INTERNET]:
              rc, out = run(f"dig +time=2 +tries=1 @{server} allowed.test")
              assert rc != 0, f"DNS through {server} answered with the resolver down: {out}"
          guard.succeed("systemctl restart nftables")
          guard.fail("systemctl is-active artex-egress-guard")
          dropped(SITE["allowed"])
          assert internet_traffic() == traffic_before, "the internet host got traffic while the resolver was down"
          guard.succeed("systemctl start artex-egress-guard")
          reaches("allowed.test", SITE["allowed"])

      with subtest("a start that revokes more entries than the log names succeeds"):
          guard.succeed(
              f"cp {SCOPE_DIR}/scope-domains.txt /tmp/scope-domains.txt",
              f"seq -f 'n%.0f.revoked.test' 40000 >> {SCOPE_DIR}/scope-domains.txt",
              "systemctl restart artex-egress-guard",
              f"cp /tmp/scope-domains.txt {SCOPE_DIR}/scope-domains.txt",
              "systemctl restart artex-egress-guard",
          )
          reaches("allowed.test", SITE["allowed"])

      with subtest("the guard closes egress even when the unit that closes it at boot fails"):
          dropin = "/run/systemd/system/artex-egress-guard-table.service.d"
          guard.succeed(
              "systemctl stop artex-egress-guard-table",
              f"mkdir -p {dropin}",
              f"printf '[Service]\\nExecStart=\\nExecStart=/run/current-system/sw/bin/false\\n' > {dropin}/fail.conf",
              "systemctl daemon-reload",
          )
          guard.fail("systemctl is-active artex-egress-guard")
          guard.fail("systemctl start artex-egress-guard-table")
          guard.succeed("systemctl start artex-egress-guard")
          reaches("allowed.test", SITE["allowed"])
          refused("blocked.test")
          guard.succeed(f"rm -r {dropin}", "systemctl daemon-reload", "systemctl start artex-egress-guard-table")
          guard.succeed("systemctl restart artex-egress-guard")

      with subtest("the rules survive a Docker restart"):
          guard.succeed("systemctl restart docker")
          guard.wait_until_succeeds("docker exec probe true", timeout=60)
          reaches("allowed.test", SITE["allowed"])
          refused("blocked.test")

      with subtest("the rules survive a firewall reload and restart"):
          for action in ["reload", "restart"]:
              guard.succeed(f"systemctl {action} nftables")
              guard.wait_for_unit("artex-egress-guard.service")
              reaches("allowed.test", SITE["allowed"])
              reaches(SITE["scopeRuntime"], SITE["scopeRuntime"])
              refused("blocked.test")

      with subtest("a firewall restart keeps open connections, unless egress went unguarded meanwhile"):
          download("allowed.test", SITE["allowed"], "firewall-restart")
          guard.succeed("systemctl restart nftables")
          guard.wait_for_unit("artex-egress-guard.service")
          kept("firewall-restart")
          download("allowed.test", SITE["allowed"], "unguarded")
          # As when the firewall stops while the guard is disabled: no lock holds egress.
          guard.succeed("systemctl stop artex-egress-guard", "nft delete table inet artex-egress-guard")
          guard.succeed("systemctl start artex-egress-guard")
          cut_off("unguarded")
          # The guard's stop puts a table back: it must not hide that there was none.
          download("allowed.test", SITE["allowed"], "table-lost")
          guard.succeed("nft delete table inet artex-egress-guard", "systemctl restart artex-egress-guard")
          cut_off("table-lost")

      with subtest("a firewall reload keeps the addresses allowed before"):
          # As for a client that keeps its answer: no new DNS query after the reload.
          guard.succeed(f"docker exec probe dig +short @{GATEWAY} allowed.test")
          before = expires(SITE["allowed"])
          guard.succeed("systemctl reload nftables")
          guard.wait_until_succeeds("nft list chain inet artex-egress-guard egress | grep -q ARTEX-EGRESS-enforce", timeout=30)
          after = expires(SITE["allowed"])
          assert after <= before, f"the expiry grew over the reload: {before}s, then {after}s"
          rc, out = get(SITE["allowed"])
          assert rc == 0, f"{SITE['allowed']} refused after a firewall reload: {rc}: {out}"

      with subtest("a firewall restart or stop does not open egress, even briefly"):
          count("syn", f"ip daddr {SITE['outside']} tcp dport 80 tcp flags syn")
          guard.succeed(
              "docker run -d --name syn-loop --network guarded egress-probe:latest sh -c"
              " 'for i in 1 2 3 4; do (while true; do curl -s --connect-timeout 0.01 --max-time 0.01"
              f" http://{SITE['outside']}/; done) & done; wait'",
              "sleep 2",
          )
          for _ in range(3):
              guard.succeed("systemctl restart nftables")
              guard.wait_for_unit("artex-egress-guard.service")
          guard.succeed("systemctl stop nftables", "sleep 2")
          guard.succeed("systemctl is-active artex-egress-guard", "systemctl restart artex-egress-guard", "sleep 1")
          syns = counted("syn")
          guard.succeed("systemctl start nftables", "docker rm -f syn-loop")
          assert syns == 0, f"{syns} SYNs to {SITE['outside']} reached the internet host"
          reaches("allowed.test", SITE["allowed"])

      with subtest("monitor mode logs but allows"):
          switch("monitor")
          guard.wait_for_unit("artex-egress-guard.service")
          reaches("blocked.test", SITE["blocked"])
          logged("monitor", SITE["blocked"])
          # What enforce refused is reachable, so the refusals above came from the guard.
          reaches(f"[{INTERNET6}]", INTERNET6)
          for address in HOST + [f"[{bridge_ll}%25eth0]"]:
              answers(f"{address}:{HOST_PORT}", "host")
          report = guard.succeed("artex-egress-guard-report")
          print(report)
          flagged, resolved = report.split("=== 2)")
          assert re.search(r"monitor\s+192\.168\.1\.20\s+TCP\s+80\s+blocked\.test", flagged), report
          names = resolved.split()
          assert "blocked.test" in names, report
          assert "allowed.test" not in names and "runtime.test" not in names, report
          # A burst of queries, over journald's limit on this host.
          guard.succeed(
              "docker exec probe sh -c 'for i in $(seq 300); do"
              f" echo @{GATEWAY} +short +tries=1 +time=2 flood-$i.blocked.test; done > /tmp/flood'",
              "docker exec probe dig -f /tmp/flood > /dev/null",
          )
          names = guard.succeed("artex-egress-guard-report").split("=== 2)")[1].split()
          missing = [f"flood-{i}.blocked.test" for i in range(1, 301) if f"flood-{i}.blocked.test" not in names]
          assert not missing, f"{len(missing)} names missing from the report, such as {missing[:3]}"
          rc, out = guard.execute("runuser -u nobody -- /run/current-system/sw/bin/artex-egress-guard-report 2>&1")
          assert rc != 0 and "cannot read the system journal" in out, f"report as nobody: {rc}: {out}"

      with subtest("in monitor mode, DNS is redirected only while the guard runs"):

          def resolves(server):
              guard.wait_until_succeeds(
                  f"docker exec probe dig +short +time=2 +tries=1 @{server} allowed.test | grep -qxF {SITE['allowed']}",
                  timeout=30,
              )

          resolves(NOWHERE)
          guard.succeed("systemctl stop artex-egress-guard")
          resolves(INTERNET)
          guard.succeed("systemctl reload nftables")
          resolves(INTERNET)
          guard.succeed("systemctl start artex-egress-guard")
          resolves(NOWHERE)

      with subtest("a connection to the host opened in monitor mode stops at the switch to enforce"):
          # From a link-local address, which the conntrack cut misses: the host filter must stop it.
          guard.succeed(
              "docker exec -d probe sh -c 'while true; do echo x; sleep 0.2; done"
              f" | curl -gsS -H Expect: -T - http://[{bridge_ll}%25eth0]:{HOLD_PORT}/'"
          )
          guard.wait_until_succeeds("test -s /tmp/held", timeout=30)
          switch()
          guard.wait_until_succeeds("nft list chain inet artex-egress-guard egress | grep -q ARTEX-EGRESS-enforce", timeout=30)
          held = guard.succeed("sleep 1; stat -c %s /tmp/held")
          guard.succeed("sleep 3")
          assert guard.succeed("stat -c %s /tmp/held") == held, "the connection opened in monitor mode still reaches the host"
          guard.execute("docker exec probe killall curl")

      with subtest("a connection opened in monitor mode is cut at the switch to enforce"):
          switch("monitor")
          download(SITE["outside"], SITE["outside"], "monitored")
          switch()
          cut_off("monitored")

      with subtest("a connection opened after a failed start in monitor mode is cut at the switch to enforce"):
          guard.succeed(f"echo 'bad/entry' >> {SCOPE_DIR}/scope-domains.txt")
          # The guard fails to start, so the switch reports an error; egress stays open meanwhile.
          switch("monitor", check=False)
          guard.fail(f"test -e {RECORD}")
          download(SITE["outside"], SITE["outside"], "failed-monitor")
          guard.succeed(f"sed -i '/bad/d' {SCOPE_DIR}/scope-domains.txt")
          switch()
          cut_off("failed-monitor")

      with subtest("a connection opened while the guard was disabled is cut when it is enabled again"):
          switch("disabled")
          guard.fail("nft list table inet artex-egress-guard")
          download(SITE["outside"], SITE["outside"], "disabled")
          switch()
          cut_off("disabled")

      with subtest("off mode installs no rules"):
          switch("off")
          guard.wait_for_unit("artex-egress-guard.service")
          guard.fail("nft list chain inet artex-egress-guard forward")
          reaches("blocked.test", SITE["blocked"])
          reaches(SITE["outside"], SITE["outside"])
          reaches(f"[{INTERNET6}]", INTERNET6)
          rc, out = run(f"dig +time=2 +tries=1 @{NOWHERE} allowed.test")
          assert rc != 0, f"DNS is still redirected in off mode: {out}"

      with subtest("with no scope entries and no mode, the guard only monitors"):
          switch("defaults")
          guard.wait_for_unit("artex-egress-guard.service")
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'mode not set and the scope lists are empty: monitor'")
          guard.fail("nft list chain inet artex-egress-guard input")
          reaches(SITE["outside"], SITE["outside"])
          logged("monitor", SITE["outside"])

      with subtest("enforce set explicitly, with the network matched by source address"):
          switch("enforce")
          guard.wait_for_unit("artex-egress-guard.service")
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'neither interface nor subnet6 is set'")
          guard.fail("nft list table inet artex-egress-guard | grep -q iifname")
          reaches("allowed.test", SITE["allowed"])
          refused("blocked.test")
          refused(SITE["scope"])
          answers(f"{GATEWAY}:{HOST_PORT}", "host")

      with subtest("a wrong interface name fails the start, and egress stays closed"):
          # The unit fails, so the switch reports an error.
          switch("wrong-interface", check=False)
          guard.wait_until_succeeds(
              f"journalctl -u artex-egress-guard -o cat | grep -q 'is on {BRIDGE}, not on the interface set, br-typo'",
              timeout=30,
          )
          guard.fail("systemctl is-active artex-egress-guard")
          dropped(SITE["allowed"])

      with subtest("at boot, a container that Docker starts by itself gets nothing out that the guard does not allow"):
          count("boot", f"ip daddr {SITE['outside']} tcp dport 80 tcp flags syn")
          guard.succeed(
              "docker run -d --name boot-loop --restart always --network guarded egress-probe:latest sh -c"
              f" 'while true; do curl -s --connect-timeout 0.01 --max-time 0.01 http://{SITE['outside']}/; done'"
          )
          guard.shutdown()
          guard.start()
          guard.wait_for_unit("artex-egress-guard.service")
          guard.wait_until_succeeds("docker exec boot-loop true", timeout=60)
          guard.succeed("docker start probe", "sleep 2")
          reaches("allowed.test", SITE["allowed"])
          refused(SITE["outside"])
          syns = counted("boot")
          assert syns == 0, f"{syns} SYNs to {SITE['outside']} reached the internet host"
          # They were tried: the guard saw them from Docker's start.
          logged("enforce", SITE["outside"])
    '';
}).overrideTestDerivation
  (old: {
    # Built first, so that the check fails when they do. Their outputs are
    # directories: stdenv sources an input that is a file.
    nativeBuildInputs = old.nativeBuildInputs ++ [
      ctlTests
      baseDomainsTest
      neverTest
    ];
  })
