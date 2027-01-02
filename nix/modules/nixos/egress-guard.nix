# The ARTEX egress guard reimplemented in native nftables, in place of upstream's egress-guard
# container (AGPL-3.0). Its log prefix, mode and setup-failure phrases and report layout are
# upstream's word for word, to match its docs.
{ flake, ... }:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.artex.egressGuard;

  unit = "artex-egress-guard";
  nft = lib.getExe pkgs.nftables;
  tableFamily = "inet";
  tableName = unit;
  table = "${tableFamily} ${tableName}";
  # Directly in /run, which only root can write: the resolver's user would own any directory of
  # the unit.
  recordFile = "/run/${unit}.record";
  confFile = "/run/${unit}.dnsmasq.conf";

  # Automatic mode too: it is resolved only at start. Upstream's bootstrap deny is enforce-only.
  failsClosed = cfg.mode == null || cfg.mode == "enforce";

  # Domains as upstream's export-scope.sh accepts them; addresses IPv4 only, like upstream's ipsets.
  domainRegex = "[a-z0-9_]([a-z0-9_.-]*[a-z0-9_])?";
  octetRegex = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  ipv4Regex = "${octetRegex}(\\.${octetRegex}){3}";
  prefixRegex = "(3[0-2]|[12]?[0-9])";
  cidrRegex = "${ipv4Regex}(/${prefixRegex})?";

  domainType = lib.types.strMatching domainRegex;
  cidrType = lib.types.strMatching cidrRegex;

  upstreamBaseDomains = [
    "api.deepseek.com"
    "api.anthropic.com"
    "api.openai.com"
    "crt.sh"
    "rapiddns.io"
    "api.certspotter.com"
    "api.hackertarget.com"
    "api.threatminer.org"
    "web.archive.org"
    "archive.org"
    "otx.alienvault.com"
    "urlscan.io"
    "services.nvd.nist.gov"
    "api.osv.dev"
    "github.com"
    "api.github.com"
    "raw.githubusercontent.com"
    "objects.githubusercontent.com"
    "release-assets.githubusercontent.com"
    "codeload.github.com"
    "gist.githubusercontent.com"
    "pypi.org"
    "files.pythonhosted.org"
    "registry.npmjs.org"
    "proxy.golang.org"
    "deb.debian.org"
    "oast.pro"
    "oast.live"
    "oast.site"
    "oast.online"
    "oast.fun"
    "oast.me"
  ];

  # Upstream's artex_never: loopback, unspecified, link-local with the clouds' metadata service,
  # CGNAT with Alibaba Cloud's, and Azure's and Oracle Cloud's. No scope opens them.
  neverCidrs = [
    "0.0.0.0/8"
    "127.0.0.0/8"
    "169.254.0.0/16"
    "100.64.0.0/10"
    "168.63.129.16"
    "192.0.0.192"
  ];

  # Not public either, and not in dnsmasq's private_net: a DNS answer does not open these, only a
  # scope CIDR. Nor the private ranges, should an answer with one get past the resolver.
  notByName = [
    "192.0.0.0/24"
    "198.18.0.0/15"
    "224.0.0.0/4"
    "240.0.0.0/4"
  ]
  ++ lib.optionals (cfg.dnsRebindProtection && cfg.rebindDomains == [ ]) [
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
  ];

  # Replies to CGNAT first, where a published port's clients may be, as Tailscale's are. To the
  # rest of @never not even those: a forged request from a metadata service's address would
  # otherwise open the way to it. 100.100.100.200 is Alibaba Cloud's. Then @never, for open
  # connections too. Upstream has no return for the network's own open connections, to end those
  # to revoked scope; here a start that revokes cuts them (cut_reason).
  modeRules = mode: ''
    ct direction reply ct state established,related ip daddr 100.64.0.0/10 ip daddr != 100.100.100.200 return
    ip daddr @never ${logRule "never"}
    ${lib.optionalString (mode == "enforce") ''
      ip daddr @never meta l4proto tcp reject with tcp reset
      ip daddr @never reject
    ''}
    ct state established,related return
    ip daddr != @not-by-name ip daddr @allow return
    ip daddr @scope return
    ${logRule mode}
  '';

  logRule =
    mode: ''limit rate 30/minute burst 60 packets log prefix "ARTEX-EGRESS-${mode} " level warn'';

  families = {
    ip = {
      subnet = cfg.subnet;
      nfproto = "ipv4";
    };
    ip6 = {
      subnet = cfg.subnet6;
      nfproto = "ipv6";
    };
  };

  fromNetwork =
    family:
    let
      inherit (families.${family}) subnet nfproto;
      iface = ''"${cfg.interface}"'';
      match = lib.concatStringsSep " ";
      viaBridge = lib.optional (cfg.interface != null) "iifname ${iface} meta nfproto ${nfproto}";
      fromSubnet = lib.optional (subnet != null) (
        match (
          lib.optional (cfg.interface != null) "iifname != ${iface}" ++ [ "${family} saddr ${subnet}" ]
        )
      );
    in
    {
      egress =
        map (m: "${m} oifname != ${iface}") viaBridge
        ++ map (m: "${m} ${family} daddr != ${subnet}") fromSubnet;
      toHost = viaBridge ++ fromSubnet;
    };

  network = lib.mapAttrs (family: _: fromNetwork family) families;
  toHost = network.ip.toHost ++ network.ip6.toHost;

  cutConnections = lib.concatMapStrings (
    family:
    lib.optionalString (family.subnet != null) "cut_connections ${family.nfproto} ${family.subnet}\n"
  ) (lib.attrValues families);

  rules = verdict: matches: lib.concatMapStrings (match: "${match} ${verdict}\n") matches;

  # Before the NixOS firewall's and Docker's chains, which are at priority filter.
  filterChain = hook: body: ''
    chain ${hook} {
      type filter hook ${hook} priority filter - 10; policy accept;
      ${body}
    }
  '';

  dnsMatch = "meta l4proto { tcp, udp } th dport 53";

  dnsRedirect = "ip saddr ${cfg.subnet} ip daddr != ${cfg.gateway} ${dnsMatch} dnat ip to ${cfg.gateway}:53";

  # As NixOS checks its firewall's: rules that do not load would leave egress open from boot.
  checkedRules =
    name: text:
    pkgs.writeTextFile {
      inherit name text;
      checkPhase = ''
        LD_PRELOAD=${pkgs.buildPackages.lklWithFirewall.lib}/lib/liblkl-hijack.so \
          ${lib.getExe pkgs.buildPackages.nftables} --check --file $out
      '';
    };

  # The guard's own table, not one of networking.nftables.tables: a firewall reload, restart or stop
  # leaves it alone. Each state replaces it in one transaction. `off` keeps the sets for the resolver.
  tableFile =
    state:
    let
      blocks = state == "closed" || state == "enforce";
      verdict = if state == "closed" then "drop" else "jump egress";
      verdict6 = if blocks then "drop" else "accept";
    in
    checkedRules "${unit}-${state}.nft" ''
      table ${table}
      delete table ${table}
      table ${table} {
        set never {
          type ipv4_addr
          flags interval
          elements = { ${lib.concatStringsSep ", " neverCidrs} }
        }

        set not-by-name {
          type ipv4_addr
          flags interval
          elements = { ${lib.concatStringsSep ", " notByName} }
        }

        set allow {
          type ipv4_addr
          flags timeout
          timeout ${toString cfg.timeout}s
        }

        set scope {
          type ipv4_addr
          flags interval
          auto-merge
        }
      ${lib.optionalString (state == "enforce" || state == "monitor") ''
        chain dns {
          type nat hook prerouting priority dstnat - 10; policy accept;
          ${dnsRedirect}
        }

        chain egress {
          ${modeRules state}
          ${lib.optionalString blocks ''
            meta l4proto tcp reject with tcp reset
            reject
          ''}
        }
      ''}
      ${lib.optionalString (state != "off") (
        filterChain "forward" (rules verdict network.ip.egress + rules verdict6 network.ip6.egress)
      )}
      ${lib.optionalString (blocks && cfg.filterHost) ''
        # Replies, not established: connections the network opened in monitor stop at enforce,
        # also from link-local addresses, which the conntrack cut misses.
        chain host-filter {
          ct direction reply return
          ct state related return
          ip daddr ${cfg.gateway} ${dnsMatch} return
          icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } return
          reject
        }
        ${filterChain "input" (rules "jump host-filter" toHost)}
      ''}
      ${lib.optionalString (blocks && cfg.interface != null) ''
        chain spoofed {
          ${logRule "spoofed"}
          drop
        }

        # Before connection tracking, or a forged packet could pass for a reply.
        chain prerouting {
          type filter hook prerouting priority raw; policy accept;
          iifname "${cfg.interface}" meta nfproto ipv4 ip saddr != ${cfg.subnet} jump spoofed
        }
      ''}
      }
    '';

  # While the guard is not running: no DNS redirect, since no resolver answers.
  stoppedTable = tableFile (if failsClosed then "closed" else "off");

  # Without the table, egress went unguarded since the record.
  forgetIfUnguarded = pkgs.writeShellScript "${unit}-forget-if-unguarded" ''
    ${nft} list table ${table} > /dev/null 2>&1 || ${lib.getExe' pkgs.coreutils "rm"} -f ${recordFile}
  '';

  listFile = name: entries: pkgs.writeText "${unit}-${name}.txt" (lib.concatLines entries);
  domainsList = listFile "domains" (cfg.baseDomains ++ cfg.scopeDomains);
  cidrsList = listFile "cidrs" cfg.scopeCidrs;

  # dnsmasq fills the set only from upstream answers, not its cache: cap TTLs at half the timeout.
  cacheTtl = toString (lib.max 1 (cfg.timeout / 2));

  rebindConf =
    if cfg.dnsRebindProtection then
      [ "stop-dns-rebind" ] ++ map (domain: "rebind-domain-ok=/${domain}/") cfg.rebindDomains
    else
      [ ];

  # In a start's record: an answer that a start allows and the next refuses is a reason to cut.
  rebindRecord = listFile "rebind" (
    if cfg.dnsRebindProtection then
      map (domain: "rebind ${domain}") cfg.rebindDomains
    else
      [ "rebind any" ]
  );

  staticConf = listFile "dnsmasq" (
    [
      "listen-address=${cfg.gateway}"
      "bind-dynamic"
      "except-interface=lo"
      "no-hosts"
      "cache-size=10000"
      "max-cache-ttl=${cacheTtl}"
      "max-ttl=${cacheTtl}"
      "log-queries=extra"
      "pid-file="
    ]
    ++ rebindConf
    ++ lib.optional (cfg.upstreamServers != [ ]) "no-resolv"
    ++ map (server: "server=${server}") cfg.upstreamServers
  );

  # dnsmasq's nftset= does not refresh an address's timeout, as its ipset= does. Temporary: until
  # nixpkgs has a dnsmasq release with upstream's commit 1a51218, which fixes it.
  resolver = pkgs.dnsmasq.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace src/nftset.c \
        --replace-fail '"add element %s { %s }"' '"add element %s { %s expires ${toString cfg.timeout}s }"'
    '';
  });

  listsLib = ''
    lists_dir=${
      lib.escapeShellArg (if cfg.scopeListsDir == null then "" else toString cfg.scopeListsDir)
    }

    # As upstream's entrypoint.sh reads its lists.
    read_list() {
      [ -e "$1" ] || return 0
      awk '{ sub(/#.*/, ""); gsub(/[[:space:]]/, ""); $0 = tolower($0); sub(/^\*\./, ""); sub(/^\./, ""); if ($0 != "") print }' "$1"
    }
  '';

  ctl = pkgs.writeShellApplication {
    name = "${unit}-ctl";
    runtimeInputs = with pkgs; [
      conntrack-tools
      coreutils
      gawk
      iproute2
      nftables
      resolver
    ];
    text = ''
      shopt -s inherit_errexit
      ${listsLib}
      domain_re=${lib.escapeShellArg "^${domainRegex}$"}
      cidr_re=${lib.escapeShellArg "^${cidrRegex}$"}

      log() { echo "[egress-guard] $*"; }
      die() { log "$*"; exit 1; }

      on_exit() {
        local rc=$?
        [ "$rc" -eq 0 ] || log "FATAL: setup failed (rc=$rc)${lib.optionalString failsClosed "; egress from ${cfg.subnet} stays closed until the guard starts cleanly"}"
      }

      # Open connections skip the rules, even to revoked scope or opened in monitor: cut them.
      # conntrack also exits 1 when nothing matched.
      cut_connections() {
        local out
        out=$(conntrack -D -f "$1" -s "$2" 2>&1 > /dev/null) || true
        [[ $out == *" flow entries have been deleted." ]] || die "cannot cut the open connections from $2: $out"
        out=''${out##*: }
        log "open connections from $2 cut: ''${out%% *}"
      }

      scope_file() {
        [ -z "$lists_dir" ] || read_list "$lists_dir/$1"
      }

      # Print the options' entries, then those read from a scope file, which must match the pattern.
      entries() {
        local entry
        cat "$1"
        while IFS= read -r entry; do
          if [[ $2 == scope-cidrs.txt && $entry == *:* ]]; then
            log "WARN: skipped $entry from $lists_dir/$2: the allowlist is IPv4 only" >&2
          elif [[ $entry =~ $3 ]]; then
            echo "$entry"
          elif [ -n "$entry" ]; then
            log "malformed entry in $lists_dir/$2: $entry" >&2
            return 1
          fi
        done <<< "$4"
      }

      start() {
        trap on_exit EXIT
        local previous current gone scope_domains scope_cidrs domains cidrs rules mode=${lib.escapeShellArg (lib.defaultTo "" cfg.mode)}
        ${forgetIfUnguarded}
        previous=$(cat ${recordFile} 2> /dev/null) || true
        # A start that fails keeps the record only when egress is closed meanwhile.
        ${if failsClosed then "nft -f ${tableFile "closed"}" else "rm -f ${recordFile}"}
        ${lib.optionalString (cfg.mode != "off" && cfg.interface != null) ''
          # A wrong bridge name leaves forged and IPv6 link-local sources unmatched.
          local device problem
          device=$(ip -o -4 addr show to ${cfg.gateway} | awk '{ sub(/@.*/, "", $2); print $2; exit }')
          if [ -z "$device" ]; then
            log "the gateway ${cfg.gateway} is on no interface yet: its interface is not checked"
          elif [ "$device" != ${cfg.interface} ]; then
            problem="the gateway ${cfg.gateway} is on $device, not on the interface set, ${cfg.interface}: traffic through the bridge is not matched by its name"
            ${if failsClosed then ''die "$problem"'' else ''log "WARN: $problem"''}
          fi
        ''}
        # Read once: the mode and the rules must come from the same lists.
        scope_domains=$(scope_file scope-domains.txt)
        scope_cidrs=$(scope_file scope-cidrs.txt)
        domains=$(entries ${domainsList} scope-domains.txt "$domain_re" "$scope_domains")
        cidrs=$(entries ${cidrsList} scope-cidrs.txt "$cidr_re" "$scope_cidrs")

        if [ -n "$mode" ]; then
          :
        elif ${
          lib.boolToString (cfg.scopeDomains != [ ] || cfg.scopeCidrs != [ ])
        } || [ -n "$scope_domains$scope_cidrs" ]; then
          mode=enforce
          log "mode not set and the scope lists have entries: enforce"
        else
          mode=monitor
          log "WARNING: mode not set and the scope lists are empty: monitor (NO EGRESS BLOCKING)"
        fi
        case $mode in
          enforce) rules=${tableFile "enforce"} ;;
          monitor) rules=${tableFile "monitor"} ;;
          off) rules=${tableFile "off"} ;;
        esac
        if [ "$mode" != enforce ]; then
          log "WARNING: mode $mode: outbound traffic is NOT blocked. Add scope entries or set services.artex.egressGuard.mode = \"enforce\"."
        ${lib.optionalString (cfg.subnet6 == null && cfg.interface == null) ''
          else
            log "WARN: neither interface nor subnet6 is set: IPv6 egress is NOT filtered (keep the network IPv4-only)"
        ''}
        fi

        # The resolver's user reads it.
        (umask 022 && { cat ${staticConf}; awk 'NF { print "nftset=/" $0 "/4#${tableFamily}#${tableName}#allow" }' <<< "$domains"; } > ${confFile})
        dnsmasq --test --conf-file=${confFile}

        # What this start lets through: with a line of the last record gone, the last let more through.
        current=$({
          echo "rules $rules"
          cat ${rebindRecord}
          awk 'NF { print "domain " $0 }' <<< "$domains"
          awk 'NF { sub(/\/32$/, ""); print "cidr " $0 }' <<< "$cidrs"
        } | LC_ALL=C sort -u)
        gone=$(LC_ALL=C comm -23 --nocheck-order <(echo "$previous") <(echo "$current") | awk 'NR <= 5')

        rm -f ${recordFile}
        {
          cat "$rules"
          [ -z "$cidrs" ] || echo "add element ${table} scope { ''${cidrs//$'\n'/, } }"
        } | nft -f -
        if [ "$mode" = enforce ]; then
          if [ -z "$previous" ] || [ -n "$gone" ]; then
            log "the previous start let more through: ''${gone:-no record of it}"
            ${cutConnections}
          else
            log "open connections kept: the previous start let no more through"
          fi
        fi
        echo "$current" > ${recordFile}.new
        mv ${recordFile}.new ${recordFile}
        log "rules applied (mode=$mode, subnet=${cfg.subnet}, domain suffixes: $(wc -w <<< "$domains"), scope CIDRs: $(wc -w <<< "$cidrs"))"
      }

      # The tests source this script.
      if [[ ''${BASH_SOURCE[0]} == "$0" ]]; then
        start
      fi
    '';
  };

  # Upstream's report.sh, on the journal in place of its log file.
  report = pkgs.writeShellApplication {
    name = "${unit}-report";
    runtimeInputs = with pkgs; [
      coreutils
      gawk
      gnugrep
      gnused
      systemd
    ];
    text = ''
      # Without system journal access, journalctl silently shows only the caller's messages.
      if [ -z "$(journalctl --system --lines=1 --quiet 2> /dev/null)" ]; then
        echo "${unit}-report: cannot read the system journal; run it as root or as a member of the systemd-journal group" >&2
        exit 1
      fi

      dir=$(mktemp -d)
      trap 'rm -rf "$dir"' EXIT
      mkdir "$dir/logs" "$dir/lists"
      cp ${reportScript} "$dir/report.sh"
      cp ${domainsList} "$dir/lists/base-domains.txt"
      cat ${
        lib.escapeShellArg (
          if cfg.scopeListsDir == null then "/dev/null" else "${cfg.scopeListsDir}/scope-domains.txt"
        )
      } > "$dir/lists/scope-domains.txt" || true
      journalctl --unit=${unit}.service --output=cat --no-pager --quiet > "$dir/logs/dnsmasq.log" || true
      # It exits with 1 when the last name it looks at is in the allowlist. Temporary: until an
      # ARTEX release has https://github.com/BaaRai/ARTEX/pull/1991.
      bash "$dir/report.sh" "$@" || [ "$?" -eq 1 ]
    '';
  };
  reportScript = pkgs.runCommand "report.sh" { } ''
    cp ${flake.packages.${pkgs.stdenv.hostPlatform.system}.artex.src}/egress-guard/report.sh $out
  '';
in
{
  options.services.artex.egressGuard = {
    enable = lib.mkEnableOption "the ARTEX egress guard, a DNS-driven allowlist for the outbound traffic of one Docker network";

    mode = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.enum [
          "enforce"
          "monitor"
          "off"
        ]
      );
      default = null;
      description = ''
        - `enforce`: new connections from the network to a destination outside
          the allowlist are logged (kernel log prefix `ARTEX-EGRESS-enforce`)
          and rejected.
        - `monitor`: they are logged (`ARTEX-EGRESS-monitor`) and let through.
        - Whatever the allowlist and the scope say, connections to loopback,
          link-local and CGNAT addresses and to the clouds' metadata services
          are logged as `ARTEX-EGRESS-never`, and rejected in `enforce`.
        - `off`: no rules at all. The resolver still answers and logs queries.
        - `null`: `enforce` when a scope list
          ({option}`services.artex.egressGuard.scopeDomains`,
          {option}`services.artex.egressGuard.scopeCidrs` or a file in
          {option}`services.artex.egressGuard.scopeListsDir`) has an entry
          when the guard starts, else `monitor`, as upstream does when
          `EGRESS_MODE` is unset.

        With `enforce` or `null`, egress from the network is closed (all of
        it, DNS to the gateway aside) from boot until the guard has built the
        allowlist, and closed again when the guard stops or fails. A reload,
        restart or stop of the firewall changes nothing: the guard has an
        nftables table of its own. With `monitor`, the guard logs, and
        redirects DNS to the resolver, only while it runs. To turn the guard
        off, set `off` or disable it.

        A start in `enforce` cuts the connections the network opened
        before when the previous start let more through: it ran in
        `monitor` or `off`, it allowed a domain or CIDR that this start does
        not list (one that a broader entry covers counts too), it guarded
        another subnet or interface, or it applied other nftables rules, as
        after an update of this module. It also cuts them when it cannot
        tell what the network could reach meanwhile: after a boot, or when
        the guard was disabled. Other starts keep open connections, such as
        a restart with the same scope, or a start after one that failed with
        egress closed. To cut them
        anyway, remove {file}`${recordFile}`, then restart
        `artex-egress-guard.service`.

        To calibrate the lists, run `monitor` for a while, then
        `artex-egress-guard-report [SINCE]` as root: it lists the flagged
        destinations with the names they were resolved from, and the names
        resolved outside the allowlist, as upstream's `report.sh` does. The
        resolver's query log is exempt from journald's rate limit, so a flood
        of queries also fills the journal, within journald's size limits.
      '';
    };

    subnet = lib.mkOption {
      type = lib.types.strMatching "${ipv4Regex}/${prefixRegex}";
      default = "172.31.250.0/24";
      description = "IPv4 subnet of the guarded Docker network. The default is the one upstream's compose file gives it.";
    };

    gateway = lib.mkOption {
      type = lib.types.strMatching ipv4Regex;
      default = "172.31.250.1";
      description = ''
        Gateway address of the guarded network. The resolver listens on it,
        so make it the containers' DNS server. DNS sent from the network to
        any other address is redirected to it, except in `off`, and in
        `monitor` while the guard is not running.
      '';
    };

    interface = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9_.-]{1,15}");
      default = null;
      example = "br-artex";
      description = ''
        Name of the guarded network's bridge. Docker names it `br-` and the
        start of the network ID, unless the network is created with the
        driver option `com.docker.network.bridge.name`: set that option, and
        the same name here.

        With it, the rules cover all traffic that comes in through the
        bridge: IPv6 link-local addresses too, and IPv6 even without
        {option}`services.artex.egressGuard.subnet6`.
        In `enforce`, IPv4 packets from the bridge with a source address
        outside the subnet are logged (`ARTEX-EGRESS-spoofed`) and dropped.
        When the guard starts, after Docker, and the gateway address is on
        an interface, that interface must have this name: otherwise the
        start fails in `enforce` and automatic mode, and egress stays
        closed; in `monitor` it logs a warning.
        Without it, they match source addresses only. A container can forge
        those, so then, in `enforce` and automatic mode, the firewall's
        reverse-path filter must be strict
        (`networking.firewall.checkReversePath = "strict"`; the NixOS default
        is `"loose"`), and {option}`services.artex.egressGuard.filterHost`
        does not cover IPv6.
      '';
    };

    subnet6 = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[0-9a-fA-F:]+/[0-9]{1,3}");
      default = null;
      example = "fd00:a7e::/64";
      description = ''
        IPv6 subnet of the guarded network, if it has one. The allowlist is
        IPv4 only, so in `enforce` all IPv6 traffic from the network to
        elsewhere is dropped; with {option}`services.artex.egressGuard.interface`
        set, that holds without this option too. When both are null, IPv6
        egress is not filtered: keep the network IPv4-only.
      '';
    };

    baseDomains = lib.mkOption {
      type = lib.types.listOf domainType;
      default = upstreamBaseDomains;
      description = ''
        Domain suffixes always allowed, each with its subdomains. The default
        is upstream's `lists/base-domains.txt`: LLM APIs, passive recon
        sources, code hosting, package registries and the Interactsh (OAST)
        servers. Keep only the LLM provider you use. The OAST servers accept
        arbitrary data, so they are also a way out for it: drop them if you
        do not run OAST checks.
      '';
    };

    scopeDomains = lib.mkOption {
      type = lib.types.listOf domainType;
      default = [ ];
      example = [ "example.com" ];
      description = ''
        Engagement scope: domain suffixes allowed with all their subdomains,
        so that assets found later keep working.
      '';
    };

    scopeCidrs = lib.mkOption {
      type = lib.types.listOf cidrType;
      default = [ ];
      example = [ "203.0.113.0/24" ];
      description = "Engagement scope: IPv4 addresses and CIDRs reached directly, without DNS.";
    };

    scopeListsDir = lib.mkOption {
      type = lib.types.nullOr lib.types.externalPath;
      default = null;
      example = "/var/lib/artex/egress-scope";
      description = ''
        Directory with `scope-domains.txt` and `scope-cidrs.txt`, one entry
        per line and `#` for comments, as upstream's
        `export-scope.sh --lists DIR` writes them. Their entries add to
        {option}`services.artex.egressGuard.scopeDomains` and
        {option}`services.artex.egressGuard.scopeCidrs`, so the scope changes
        without a rebuild; a path in the Nix store is refused for that
        reason. The guard reads them when it starts: restart
        `artex-egress-guard.service` to apply a change. A restart also drops
        the addresses allowed before, so new connections need a fresh DNS
        answer. In `enforce`, a restart that removes an entry also cuts the
        connections open from the network, so a revoked target is cut off.
        One that only adds entries keeps them if the previous start was in
        `enforce` too; `mode` lists when a start cuts.

        A missing file counts as empty. IPv6 CIDRs are skipped with a
        warning. Any other malformed entry stops the guard, which leaves
        egress closed; in `monitor` and `off`, egress stays open and DNS is
        not redirected.
      '';
    };

    dnsRebindProtection = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Drop DNS answers from the upstream servers that give a private,
        loopback or link-local address, so that an allowed name cannot open a
        way into the host's own networks. An internal target then needs its
        address in {option}`services.artex.egressGuard.scopeCidrs`, or its
        domain in {option}`services.artex.egressGuard.rebindDomains`. Turning
        this off is upstream's `EGRESS_ALLOW_DNS_REBIND=1`.

        With or without it, a name never opens multicast, benchmarking and
        reserved addresses: only a scope CIDR does.
      '';
    };

    rebindDomains = lib.mkOption {
      type = lib.types.listOf domainType;
      default = [ ];
      example = [ "corp.example.com" ];
      description = ''
        Domain suffixes that may resolve to private addresses, for internal
        targets: upstream's `EGRESS_REBIND_DOMAINS`. This does not allow a
        domain: list it in the scope too. Whoever controls the DNS of such a
        domain can open any private address, so list only your own.
      '';
    };

    upstreamServers = lib.mkOption {
      type = lib.types.listOf lib.types.singleLineStr;
      default = [ ];
      example = [ "9.9.9.9" ];
      description = ''
        DNS servers the resolver forwards to, in dnsmasq's `server=` syntax.
        When empty, the servers in {file}`/etc/resolv.conf`.
      '';
    };

    filterHost = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        In `enforce`, also reject traffic from the network to the host
        itself, except DNS to the gateway, IPv6 neighbour discovery and
        replies to connections the host opened. Traffic to the host does not
        go through the allowlist, so without this a service on the host,
        such as a forward proxy, is a way around it. Upstream's
        `EGRESS_FILTER_GATEWAY`, which covers the gateway address only; this
        covers every host address, and IPv6 when
        {option}`services.artex.egressGuard.interface` is set. With
        {option}`services.artex.egressGuard.subnet6` it needs the interface:
        the containers' IPv6 link-local addresses are outside that subnet.
      '';
    };

    timeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 21600;
      description = ''
        Seconds an address stays allowed after the last DNS answer that gave
        it for an allowed name. The resolver caches answers, and tells
        clients to cache them, for at most half of this, so that an address
        in use is answered again, and allowed again, before it expires.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.networking.firewall.enable -> config.networking.firewall.backend == "nftables";
        message = "services.artex.egressGuard needs the nftables firewall backend, which it uses to let the guarded network reach the resolver.";
      }
      # Linux 6.12 refreshes a re-added element's expiry: nf_tables_api.c, NFT_TRANS_UPD_EXPIRATION.
      {
        assertion =
          cfg.mode != "off" -> lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.12";
        message = "services.artex.egressGuard needs Linux 6.12 or later, unless its mode is off: older kernels keep the expiry an address got when it entered the allow set, so an address in use expires `timeout` seconds after its first answer, however often it is resolved again.";
      }
      {
        assertion = !config.networking.nftables.flushRuleset;
        message = "services.artex.egressGuard needs networking.nftables.flushRuleset = false, or every firewall reload also deletes Docker's rules. NixOS turns the flush on for system.stateVersion before 23.11, and when networking.nftables.ruleset or rulesetFile is set.";
      }
      # `monitor` and `off` block nothing: they stay a fallback however the network is matched.
      {
        assertion =
          failsClosed && cfg.interface == null
          ->
            config.networking.firewall.enable
            && lib.elem config.networking.firewall.checkReversePath [
              true
              "strict"
            ];
        message = ''services.artex.egressGuard matches the network by source address while its interface is not set, and a container can forge its source address unless the firewall's reverse-path filter is strict. Set services.artex.egressGuard.interface to the network's bridge name (Docker option com.docker.network.bridge.name), or networking.firewall.checkReversePath = "strict".'';
      }
      {
        assertion = failsClosed && cfg.filterHost && cfg.subnet6 != null -> cfg.interface != null;
        message = "services.artex.egressGuard.filterHost with subnet6 needs services.artex.egressGuard.interface: the containers' IPv6 link-local addresses are outside subnet6, so only the bridge's name catches their traffic to the host.";
      }
    ];

    networking.nftables.enable = true;
    # Temporary: until no host upgrades from the version whose table was the firewall's. This reload
    # deletes that table, so the new one closes egress before it.
    systemd.services.nftables.serviceConfig.ExecReload = lib.mkBefore [
      (pkgs.writeShellScript "${unit}-before-reload" ''
        ${nft} list table ${table} > /dev/null 2>&1 && exit
        ${forgetIfUnguarded}
        ${nft} -f ${stoppedTable}
      '')
    ];

    networking.firewall.extraInputRules = ''
      ip saddr ${cfg.subnet} ip daddr ${cfg.gateway} ${dnsMatch} accept comment "artex-egress-guard resolver"
    '';

    environment.systemPackages = [ report ];

    # For the tests.
    system.build.artexEgressGuardCtl = ctl;

    # Closes egress from boot until the guard runs. Its stop, when the guard is disabled, opens it.
    systemd.services."${unit}-table" = {
      description = "ARTEX egress guard's nftables table";
      wantedBy = [ "multi-user.target" ];
      before = [
        "network-pre.target"
        "docker.service"
      ];
      wants = [ "network-pre.target" ];
      unitConfig.DefaultDependencies = false;
      after = [ "sysinit.target" ];
      conflicts = [ "shutdown.target" ];
      # A restart would open egress. The guard's own start applies a change.
      reloadIfChanged = true;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = [
          "${nft} -f ${stoppedTable}"
          # Temporary, as the firewall's ExecReload: that version's lock.
          "${nft} destroy table ${tableFamily} artex-egress-lock"
        ];
        ExecReload = lib.getExe' pkgs.coreutils "true";
        ExecStop = [
          "${nft} destroy table ${table}"
          "${lib.getExe' pkgs.coreutils "rm"} -f ${recordFile}"
        ];
      };
    };

    systemd.services.${unit} = {
      description = "ARTEX egress guard";
      # One system for every host: only the version is read.
      documentation = [
        "https://github.com/BaaRai/ARTEX/blob/v${flake.packages.x86_64-linux.artex.version}/egress-guard/README.md"
      ];
      wantedBy = [ "multi-user.target" ];
      # Not Requires=: should that unit fail, this one closes egress itself.
      wants = [ "${unit}-table.service" ];
      partOf = [ "${unit}-table.service" ];
      # After Docker, so the bridge of a network it creates at start exists for the interface check.
      after = [
        "${unit}-table.service"
        "nftables.service"
        "docker.service"
      ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        ExecStartPre = "+${lib.getExe ctl}";
        ExecStart = "${lib.getExe resolver} --keep-in-foreground --conf-file=${confFile}";
        ExecStopPost = [
          "-+${forgetIfUnguarded}"
          "+${nft} -f ${stoppedTable}"
        ];
        Restart = "always";
        RestartSec = 5;
        # The report needs every query; a zero limit means journald's default, so set a huge burst.
        # journald scales it up to 12x by free space, in 32 bits: keep it under 90 million.
        LogRateLimitIntervalSec = "1s";
        LogRateLimitBurst = 1000000;

        DynamicUser = true;
        AmbientCapabilities = [
          "CAP_NET_ADMIN"
          "CAP_NET_BIND_SERVICE"
        ];
        CapabilityBoundingSet = [
          "CAP_NET_ADMIN"
          "CAP_NET_BIND_SERVICE"
        ];
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        PrivateDevices = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
          "AF_NETLINK"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" ];
      };
    };
  };
}
