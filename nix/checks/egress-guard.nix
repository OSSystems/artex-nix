# Tests of the egress-guard module.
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

  guardWarnings =
    modules: lib.filter (lib.hasPrefix "services.artex.egressGuard") (evalWith modules).warnings;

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

  # NixOS 25.11's, the last systemd without ExecReloadPost.
  oldSystemd.systemd.package = pkgs.systemd // {
    version = "258.7";
  };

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
    "a complete configuration gets no warning" = guardWarnings [ complete ] == [ ];
    "a systemd without ExecReloadPost warns in enforce and automatic mode, not in monitor or off" =
      lib.all
        (
          mode:
          lib.any (lib.hasInfix "ExecReloadPost") (guardWarnings [
            complete
            oldSystemd
            { services.artex.egressGuard.mode = mode; }
          ]) == (mode == null || mode == "enforce")
        )
        [
          null
          "enforce"
          "monitor"
          "off"
        ];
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
          # shellcheck source=/dev/null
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

          list=$(mktemp)
          printf '# from export-scope.sh\n*.Runtime.test\n .Example.ORG # a comment\n\n.dot.test\n' > "$list"
          expect "read_list" $'runtime.test\nexample.org\ndot.test' "$(read_list "$list")"
          expect "read_list, missing file" "" "$(read_list /nonexistent)"

          expect "scope_domain_lines" \
            $'nftset=/runtime.test/4#inet#artex-egress#allow\nnftset=/a_b.example.org/4#inet#artex-egress#allow' \
            "$(scope_domain_lines list <<< $'runtime.test\n\na_b.example.org')"
          for entry in bad/entry -dash.test 'two words' 'a#b'; do
            out=$(refuses scope_domain_lines list <<< $'ok.test\n'"$entry")
            [[ $out == *"malformed entry in list: $entry"* ]] || fail "scope_domain_lines, $entry: $out"
          done

          expect "scope_elements" $'192.0.2.0/24\n198.51.100.7' \
            "$(scope_elements list <<< $'192.0.2.0/24\nfd00::/8\n198.51.100.7' 2> /dev/null)"
          out=$(scope_elements list <<< 'fd00::/8' 2>&1 > /dev/null)
          [[ $out == *"skipped fd00::/8 from list"* ]] || fail "scope_elements, IPv6: $out"
          for entry in 999.1.1.1 10.0.0.0/33 10.0.0.0/ 10.0.0 example.com; do
            out=$(refuses scope_elements list <<< "$entry")
            [[ $out == *"malformed entry in list: $entry"* ]] || fail "scope_elements, $entry: $out"
          done

          expect "static enforce" enforce "$(resolve_mode enforce 0)"
          expect "static monitor, with scope" monitor "$(resolve_mode monitor 3)"
          expect "static off" off "$(resolve_mode off 3)"
          expect "static mode, no notice" "" "$(resolve_mode monitor 3 2>&1 > /dev/null)"
          expect "automatic, with scope" enforce "$(resolve_mode "" 1 2> /dev/null)"
          expect "automatic, with scope, notice" \
            "[egress-guard] mode not set and the scope lists have entries: enforce" \
            "$(resolve_mode "" 1 2>&1 > /dev/null)"
          expect "automatic, without scope" monitor "$(resolve_mode "" 0 2> /dev/null)"
          expect "automatic, without scope, notice" \
            "[egress-guard] WARNING: mode not set and the scope lists are empty: monitor (NO EGRESS BLOCKING)" \
            "$(resolve_mode "" 0 2>&1 > /dev/null)"

          expect "interface_problem, same name" "" "$(interface_problem br-artex br-artex 2>&1)"
          expect "interface_problem, other name" \
            "the gateway ${gateway} is on br-artex, not on the interface set, br-typo: traffic through the bridge is not matched by its name" \
            "$(interface_problem br-artex br-typo 2> /dev/null)"
          expect "interface_problem, no network yet" "" "$(interface_problem "" br-artex 2> /dev/null)"
          expect "interface_problem, no network yet, notice" \
            "[egress-guard] the gateway ${gateway} is on no interface yet: its interface is not checked" \
            "$(interface_problem "" br-artex 2>&1 > /dev/null)"

          listing='{"nftables": [{"metainfo": {"version": "1.1.7"}}, {"set": {"name": "allow", "elem": [
            {"elem": {"val": "192.0.2.1", "timeout": 20, "expires": 15}},
            {"elem": {"val": "192.0.2.2", "timeout": 20, "expires": 2}}]}}]}'
          expect "allow_listing" $'192.0.2.1 15\n192.0.2.2 2' "$(allow_listing <<< "$listing")"
          expect "allow_listing, empty set" "" "$(allow_listing <<< '{"nftables": [{"set": {"name": "allow"}}]}')"
          expect "allow_elements" "add element inet artex-egress allow { 192.0.2.1 expires 13s }" \
            "$(allow_elements 2 <<< $'192.0.2.1 15\n192.0.2.2 2\n192.0.2.3 null\n192.0.2.4/24 10\nexample.com 10')"

          state=$(render_state enforce 192.0.2.0/24 198.51.100.7)
          [[ $state == $'table inet artex-egress-lock\ndelete table inet artex-egress-lock\n'* ]] ||
            fail "render_state: the lock is not deleted first: $state"
          [[ $state == *"add element inet artex-egress scope-runtime { 192.0.2.0/24,198.51.100.7 }"* ]] ||
            fail "render_state, scope: $state"
          [[ $state == *"add rule inet artex-egress gate jump mode-enforce"* ]] || fail "render_state, enforce: $state"
          state=$(render_state monitor)
          [[ $state != *"add element"* && $state == *"gate jump mode-monitor"* ]] || fail "render_state, monitor: $state"
          [[ $state == *"add rule inet artex-egress dns "*" dnat ip to ${gateway}:53"* ]] ||
            fail "render_state, monitor: no DNS redirect: $state"
          state=$(render_state off)
          [[ $state != *"add rule"* ]] || fail "render_state, off: $state"
          out=$(refuses render_state Enforce)
          [[ $out == *"unknown mode: Enforce"* ]] || fail "render_state, unknown mode: $out"

          # A start in enforce on one network with one set of rules; the domains on stdin.
          enforcing() { state_record enforce "10.0.0.0/24 - -" rules-1 "$@"; }
          scope=$'runtime.test\napi.github.com'
          current=$(enforcing 192.0.2.0/24 198.51.100.7/32 198.51.100.7 <<< $'runtime.test\n\napi.github.com\nruntime.test')
          expect "state_record" \
            "$(printf '%s\n' "cidr 192.0.2.0/24" "cidr 198.51.100.7" "domain api.github.com" "domain runtime.test" \
              "mode enforce" "network 10.0.0.0/24 - -" "rules rules-1")" \
            "$current"

          # The reason to cut after a start that recorded $1, for one that records $current.
          since() { cut_reason "$1" "$current"; }
          gone="the previous start let more through"
          expect "cut_reason, no record" "no record of the previous start" "$(since "")"
          expect "cut_reason, no mode line" "no record of the previous start" "$(since "domain runtime.test")"
          expect "cut_reason, same state" "" "$(since "$current")"
          expect "cut_reason, entries added" "" "$(since "$(enforcing 198.51.100.7 <<< runtime.test)")"
          expect "cut_reason, an address written as a /32" "" \
            "$(cut_reason "$(enforcing 198.51.100.7/32 < /dev/null)" "$(enforcing 198.51.100.7 < /dev/null)")"
          expect "cut_reason, from monitor" "$gone: mode monitor" \
            "$(since "$(state_record monitor "10.0.0.0/24 - -" rules-1 192.0.2.0/24 <<< "$scope")")"
          expect "cut_reason, from off" "$gone: mode off" \
            "$(since "$(state_record off "10.0.0.0/24 - -" rules-1 192.0.2.0/24 <<< "$scope")")"
          expect "cut_reason, a CIDR removed" "$gone: cidr 203.0.113.0/24" \
            "$(since "$(enforcing 192.0.2.0/24 203.0.113.0/24 <<< "$scope")")"
          # runtime.test still matches its names: removed all the same.
          expect "cut_reason, a domain covered by a broader one" "$gone: domain a.runtime.test" \
            "$(since "$(enforcing <<< $'a.runtime.test\nruntime.test')")"
          expect "cut_reason, another network" "$gone: network 10.9.0.0/24 - -" \
            "$(since "$(state_record enforce "10.9.0.0/24 - -" rules-1 192.0.2.0/24 <<< "$scope")")"
          expect "cut_reason, other rules" "$gone: rules rules-0" \
            "$(since "$(state_record enforce "10.0.0.0/24 - -" rules-0 192.0.2.0/24 <<< "$scope")")"
          out=$(since "$(enforcing <<< $'g1.test\ng2.test\ng3.test\ng4.test\ng5.test\ng6.test\ng7.test')")
          [[ $out == "$gone: domain g1.test, domain g2.test, "*" and 2 more" ]] || fail "cut_reason, many gone: $out"
          # grep fails on the comparison only, then on the mode line only; cut_reason calls it.
          # shellcheck disable=SC2329
          out=$(grep() { if [ "$1" = -vxF ]; then return 2; fi; command grep "$@"; } && since "$current" 2> /dev/null)
          expect "cut_reason, grep fails" "cannot compare with the previous record (grep rc=2)" "$out"
          # shellcheck disable=SC2329
          out=$(grep() { if [ "$1" = -q ]; then return 2; fi; command grep "$@"; } && since "$current" 2> /dev/null)
          expect "cut_reason, grep fails on the mode line" "cannot compare with the previous record (grep rc=2)" "$out"

          # As nft -j list tables lists one table; an empty $3 leaves out the comment.
          listing_of() {
            jq -n --arg family "$1" --arg name "$2" --arg tag "$3" \
              '{nftables: [{metainfo: {}}, {table: ({family: $family, name: $name, handle: 1} + if $tag == "" then {} else {comment: $tag} end)}]}'
          }
          tag=''${closed_tag:?}
          listing_of inet artex-egress-lock "$tag" | guarded || fail "guarded, the tagged lock"
          listing_of inet artex-egress "$tag" | guarded || fail "guarded, the tagged table"
          if listing_of inet artex-egress "" | guarded; then fail "guarded, an untagged table"; fi
          if listing_of inet planted "$tag" | guarded; then fail "guarded, another table with the tag"; fi
          if listing_of ip artex-egress "$tag" | guarded; then fail "guarded, a table of another family"; fi
          if guarded <<< '{"nftables": [{"metainfo": {"version": "1.1.7"}}]}'; then fail "guarded, no table"; fi

          dir=$(mktemp -d)
          write_record "$dir/record" "mode enforce"
          expect "write_record" "mode enforce" "$(cat "$dir/record")"
          [ ! -e "$dir/record.new" ] || fail "write_record left $dir/record.new"
          out=$(write_record "$dir/missing/record" "mode enforce") || fail "write_record, cannot write: $out"
          [[ $out == *"WARN: cannot record this start"* ]] || fail "write_record, cannot write: $out"
          (umask 077 && replace_file "$dir/conf" <<< "listen-address=${gateway}")
          expect "replace_file, readable by the resolver under any umask" 644 "$(stat -c %a "$dir/conf")"
          # shellcheck disable=SC2329
          if (mv() { return 1; } && replace_file "$dir/conf" <<< "changed"); then fail "replace_file, mv fails: succeeded"; fi
          [ ! -e "$dir/conf.new" ] || fail "replace_file, mv fails: left $dir/conf.new"
          expect "replace_file, mv fails: the old file stays" "listen-address=${gateway}" "$(cat "$dir/conf")"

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
      pkgs.writeText "table" (evalWith [ ]).networking.nftables.tables.artex-egress.content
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
      CTL = "${lib.getExe nodes.guard.system.build.artexEgressGuardCtl}"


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
          listing = json.loads(guard.succeed("nft -j list set inet artex-egress allow"))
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


      def as_resolver(command):
          """Run a command in the resolver's mount namespace and as its user, as after an exploit."""
          pid = guard.succeed("systemctl show -P MainPID artex-egress-guard").strip()
          # Root's until it runs dnsmasq, right after a start: a plant as root would prove nothing.
          guard.wait_until_succeeds(f"[ $(stat -c %u /proc/{pid}) -ne 0 ]", timeout=30)
          uid, gid = guard.succeed(f"stat -c '%u %g' /proc/{pid}").split()
          return guard.execute(f"nsenter -t {pid} -m -S {uid} -G {gid} {command}")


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
      # From the control script, so that the checks follow the files wherever they are kept.
      RECORD, STATE, SAVED, LOCK = (
          guard.succeed(f"grep -oP '^{name}=\\K.*' {CTL}").strip()
          for name in ["record_file", "state_file", "saved_file", "lock_file"]
      )

      with subtest("Docker's rules and the guard's are separate nf_tables tables"):
          # Docker 29 on NixOS writes through iptables-nft, so DOCKER-USER is in table ip filter.
          print(guard.succeed("nft list tables"))
          print(guard.succeed("nft list chain ip filter DOCKER-USER"))
          guard.succeed("nft list table inet artex-egress")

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
          guard.succeed(f"nft add element inet artex-egress scope-runtime '{{ {BENCHMARK} }}'")
          reaches(BENCHMARK, BENCHMARK)
          guard.succeed(f"nft delete element inet artex-egress scope-runtime '{{ {BENCHMARK} }}'")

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
              f"nft list set inet artex-egress allow | grep -qwF {SITE['cached']}",
              timeout=TIMEOUT + 10,
          )
          reaches("cached.test", SITE["cached"])

      with subtest("the scope files apply on restart, which drops the addresses allowed before"):
          # A stale address, as upstream's selftest seeds one.
          guard.succeed(f"nft add element inet artex-egress allow '{{ {SITE['outside']} }}'")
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
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'scope CIDRs: 2 configured'")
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

      with subtest("a start that cannot write its record still applies its rules"):
          guard.succeed(f"mkdir {RECORD}.new", "systemctl restart artex-egress-guard")
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'WARN: cannot record this start'")
          refused("blocked.test")
          reaches("allowed.test", SITE["allowed"])
          guard.succeed(f"rmdir {RECORD}.new", "systemctl restart artex-egress-guard")

      with subtest("the resolver's user cannot redirect the record of a start"):
          # The start writes the record as root.
          as_resolver(f"ln -s /etc/planted {RECORD}.new")
          guard.succeed("systemctl restart artex-egress-guard")
          guard.fail("test -e /etc/planted")

      with subtest("the resolver's user cannot redirect the firewall's save or feed the guard's reload"):
          # Root saves the allow set on a firewall reload, and the guard's reload hands the state to nft.
          as_resolver(f"ln -s /etc/planted-save {SAVED}.new")
          as_resolver(f"sh -c 'echo add table inet planted > {STATE}.new && mv -f {STATE}.new {STATE}'")
          guard.succeed("systemctl reload nftables", "systemctl reload artex-egress-guard")
          guard.fail("test -e /etc/planted-save")
          guard.fail("nft list table inet planted")
          reaches("allowed.test", SITE["allowed"])
          refused("blocked.test")

      with subtest("the firewall's save waits for a step of the guard in progress"):
          # Held as a step of the guard holds it. Units get the manager's PATH, where flock finds no sleep.
          guard.succeed(f"systemd-run -E PATH=/run/current-system/sw/bin --unit=held-lock flock {LOCK} sleep 60")
          guard.wait_until_fails(f"flock -n {LOCK} true", timeout=30)
          rc, out = guard.execute(f"timeout 3 {CTL} save 2>&1")
          assert rc == 124, f"the save did not wait for the step in progress: {rc}: {out}"
          guard.succeed("systemctl stop held-lock", f"timeout 30 {CTL} save")

      with subtest("a start drops the allow set saved before it"):
          # As a firewall save that wrote after the guard's stop.
          guard.succeed(
              "systemctl stop artex-egress-guard",
              f"echo '{SITE['outside']} {TIMEOUT}' > {SAVED}",
              "systemctl start artex-egress-guard",
          )
          # Temporary: until a reload no longer kills a dnsmasq still starting (open, in the PR's findings).
          reaches("allowed.test", SITE["allowed"])
          guard.succeed("systemctl reload artex-egress-guard")
          refused(SITE["outside"])

      with subtest("a firewall reload while the guard starts leaves the guard's rules in place"):
          # Enough runtime entries for the start to last a few seconds.
          guard.succeed(
              f"seq -f 'slow-%g.test' 40000 >> {SCOPE_DIR}/scope-domains.txt",
              "systemctl stop artex-egress-guard",
              "systemctl start --no-block artex-egress-guard",
              "timeout 30 sh -c 'until [ $(systemctl show -P SubState artex-egress-guard) = start-pre ]; do sleep 0.1; done'",
              # Past the start's flock, so that the firewall's save waits for it.
              "sleep 0.5",
              "systemctl reload --no-block nftables",
          )
          state = guard.succeed("systemctl show -P ActiveState artex-egress-guard").strip()
          assert state == "activating", f"the start ended before the firewall's reload: {state}"
          guard.wait_until_succeeds('[ -z "$(systemctl list-jobs --no-legend)" ]', timeout=120)
          guard.succeed("systemctl is-active artex-egress-guard")
          gate = guard.succeed("nft list chain inet artex-egress gate")
          assert "jump mode-enforce" in gate, f"egress stays closed after the firewall's reload: {gate}"
          reaches(SITE["scopeRuntime"], SITE["scopeRuntime"])
          guard.succeed(f"sed -i '/^slow-/d' {SCOPE_DIR}/scope-domains.txt", "systemctl restart artex-egress-guard")

      with subtest("a start that fails after applying its rules leaves no state to apply again"):
          # A directory where the start removes the saved allow set makes it fail after the apply.
          guard.succeed("systemctl stop artex-egress-guard", f"mkdir {SAVED}")
          guard.fail(f"{CTL} start")
          guard.fail(f"test -e {STATE}")
          guard.succeed(f"rmdir {SAVED}", "systemctl start artex-egress-guard")
          reaches("allowed.test", SITE["allowed"])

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
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'rules re-applied'")

      with subtest("a firewall restart keeps open connections, unless egress went unguarded meanwhile"):
          download("allowed.test", SITE["allowed"], "firewall-restart")
          guard.succeed("systemctl restart nftables")
          guard.wait_for_unit("artex-egress-guard.service")
          kept("firewall-restart")
          download("allowed.test", SITE["allowed"], "unguarded")
          # As when the firewall stops while the guard is disabled: no lock holds egress.
          guard.succeed("systemctl stop nftables", "nft delete table inet artex-egress-lock")
          guard.succeed("systemctl start artex-egress-guard")
          cut_off("unguarded")

      with subtest("a table without the guard's comment does not vouch for the record"):
          download("allowed.test", SITE["allowed"], "untagged")
          # As a guard from before the record creates it, or anyone else.
          guard.succeed("nft delete table inet artex-egress", "nft add table inet artex-egress")
          guard.succeed("systemctl reload nftables", "systemctl restart artex-egress-guard")
          cut_off("untagged")

      with subtest("a firewall reload keeps the addresses allowed before"):
          # As for a client that keeps its answer: no new DNS query after the reload.
          guard.succeed(f"docker exec probe dig +short @{GATEWAY} allowed.test")
          before = expires(SITE["allowed"])
          guard.succeed("systemctl reload nftables")
          guard.wait_until_succeeds("nft list chain inet artex-egress gate | grep -q mode-enforce", timeout=30)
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
          guard.fail("systemctl is-active artex-egress-guard")
          syns = counted("syn")
          guard.succeed("systemctl start artex-egress-guard", "docker rm -f syn-loop")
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
          guard.wait_until_succeeds("nft list chain inet artex-egress gate | grep -q mode-enforce", timeout=30)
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
          guard.fail("nft list table inet artex-egress")
          download(SITE["outside"], SITE["outside"], "disabled")
          switch()
          cut_off("disabled")

      with subtest("off mode installs no rules"):
          switch("off")
          guard.wait_for_unit("artex-egress-guard.service")
          guard.fail("nft list chain inet artex-egress forward")
          reaches("blocked.test", SITE["blocked"])
          reaches(SITE["outside"], SITE["outside"])
          reaches(f"[{INTERNET6}]", INTERNET6)
          rc, out = run(f"dig +time=2 +tries=1 @{NOWHERE} allowed.test")
          assert rc != 0, f"DNS is still redirected in off mode: {out}"

      with subtest("with no scope entries and no mode, the guard only monitors"):
          switch("defaults")
          guard.wait_for_unit("artex-egress-guard.service")
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'mode not set and the scope lists are empty: monitor'")
          guard.fail("nft list chain inet artex-egress input")
          reaches(SITE["outside"], SITE["outside"])
          logged("monitor", SITE["outside"])

      with subtest("enforce set explicitly, with the network matched by source address"):
          switch("enforce")
          guard.wait_for_unit("artex-egress-guard.service")
          guard.succeed("journalctl -u artex-egress-guard -o cat | grep 'neither interface nor subnet6 is set'")
          guard.fail("nft list table inet artex-egress | grep -q iifname")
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
