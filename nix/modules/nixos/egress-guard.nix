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
  tableFamily = "inet";
  tableName = "artex-egress";
  table = "${tableFamily} ${tableName}";
  lockTableName = "${tableName}-lock";
  lockTable = "${tableFamily} ${lockTableName}";
  # Directly in /run, which only root can write: root writes these and reads them while the
  # resolver runs, and the resolver's user would own any directory of the unit.
  recordFile = "/run/${unit}.record";
  confFile = "/run/${unit}.dnsmasq.conf";
  lockFile = "/run/${unit}.lock";
  stateFile = "/run/${unit}.state.nft";
  savedFile = "/run/${unit}.allow.saved";
  # Only on the tables and locks that keep egress closed while the guard is stopped.
  closedTag = "artex-egress-guard: closed unless the guard runs";

  # Automatic mode too: it is resolved only at start. Upstream's bootstrap deny is enforce-only.
  failsClosed = cfg.mode == null || cfg.mode == "enforce";

  hasHooks = cfg.mode != "off";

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

  # `open` is monitor while the guard is not running: no DNS redirect, since no resolver answers.
  verdicts = {
    closed = "drop";
    enforce = "jump mode-enforce";
    monitor = "jump mode-monitor";
    open = "jump mode-monitor";
  };

  gateRules =
    state:
    let
      blocks = state == "closed" || state == "enforce";
    in
    {
      gate = verdicts.${state};
      gate6 = lib.optionalString blocks "drop";
      gate-host = lib.optionalString (blocks && cfg.filterHost) "jump host-filter";
      gate-spoofed = lib.optionalString blocks "jump mode-spoofed";
      dns = lib.optionalString (state != "open") dnsRedirect;
    };

  gateText =
    state:
    lib.concatStrings (
      lib.mapAttrsToList (
        chain: rule:
        ''
          flush chain ${table} ${chain}
        ''
        + lib.optionalString (rule != "") ''
          add rule ${table} ${chain} ${rule}
        ''
      ) (gateRules state)
    );

  gateFile = state: pkgs.writeText "${unit}-${state}.nft" (gateText state);

  idleState = if failsClosed then "closed" else "open";
  initialGate = gateRules idleState;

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
    ip daddr @scope-runtime return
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

  hooks = ''
    chain dns {
      type nat hook prerouting priority dstnat - 10; policy accept;
      ${initialGate.dns}
    }

    ${filterChain "forward" (
      rules "jump gate" network.ip.egress + rules "jump gate6" network.ip6.egress
    )}
  ''
  + lib.optionalString cfg.filterHost (filterChain "input" (rules "jump gate-host" toHost))
  # Before connection tracking, or a forged packet could pass for a reply.
  + lib.optionalString (cfg.interface != null) ''
    chain prerouting {
      type filter hook prerouting priority raw; policy accept;
      iifname "${cfg.interface}" meta nfproto ipv4 ip saddr != ${cfg.subnet} jump gate-spoofed
    }
  '';

  tableContentWith = scopeCidrs: ''
    ${lib.optionalString failsClosed ''comment "${closedTag}"''}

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
      ${lib.optionalString (scopeCidrs != [ ]) "elements = { ${lib.concatStringsSep ", " scopeCidrs} }"}
    }

    set scope-runtime {
      type ipv4_addr
      flags interval
      auto-merge
    }

    ${lib.optionalString hasHooks hooks}

    chain gate {
      ${initialGate.gate}
    }

    chain gate6 {
      ${initialGate.gate6}
    }

    chain gate-host {
      ${initialGate.gate-host}
    }

    chain gate-spoofed {
      ${initialGate.gate-spoofed}
    }

    chain mode-spoofed {
      ${logRule "spoofed"}
      drop
    }

    chain mode-enforce {
      ${modeRules "enforce"}
      meta l4proto tcp reject with tcp reset
      reject
    }

    chain mode-monitor {
      ${modeRules "monitor"}
    }

    # Replies, not established: connections the network opened in monitor stop at enforce,
    # also from link-local addresses, which the conntrack cut misses.
    chain host-filter {
      ct direction reply return
      ct state related return
      ip daddr ${cfg.gateway} ${dnsMatch} return
      icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } return
      reject
    }
  '';

  tableContent = tableContentWith cfg.scopeCidrs;

  lockText = ''
    table ${lockTable}
    delete table ${lockTable}
    table ${lockTable} {
      comment "${closedTag}"
      ${filterChain "forward" (rules "drop" (network.ip.egress ++ network.ip6.egress))}
      ${lib.optionalString cfg.filterHost (filterChain "input" (rules "drop" toHost))}
    }
  '';

  lockRuleset = pkgs.writeText "${unit}-lock.nft" lockText;

  # How the guard enforces, not what it lets through: a start after a change cuts. Not the resolver
  # or the control script, whose store paths change with most nixpkgs updates.
  rulesHash = builtins.hashString "sha256" (
    lib.concatStrings (
      [
        (tableContentWith [ ])
        lockText
      ]
      ++ map gateText (lib.attrNames verdicts)
    )
  );

  nftsetLine = domain: "nftset=/${domain}/4#${tableFamily}#${tableName}#allow";

  staticDomains = lib.unique (cfg.baseDomains ++ cfg.scopeDomains);

  staticDomainsList = pkgs.writeText "${unit}-domains.txt" (
    lib.concatMapStrings (domain: "${domain}\n") staticDomains
  );

  # dnsmasq fills the set only from upstream answers, not its cache: cap TTLs at half the timeout.
  cacheTtl = toString (lib.max 1 (cfg.timeout / 2));

  # In a start's record: an answer that a start allows and the next refuses is a reason to cut.
  rebindRecord = pkgs.writeText "${unit}-rebind.txt" (
    if cfg.dnsRebindProtection then
      lib.concatMapStrings (domain: "rebind ${domain}\n") cfg.rebindDomains
    else
      "rebind any\n"
  );

  staticConf = pkgs.writeText "${unit}-dnsmasq.conf" (
    ''
      listen-address=${cfg.gateway}
      bind-dynamic
      except-interface=lo
      no-hosts
      cache-size=10000
      max-cache-ttl=${cacheTtl}
      max-ttl=${cacheTtl}
      log-queries=extra
      pid-file=
    ''
    + lib.optionalString cfg.dnsRebindProtection (
      "stop-dns-rebind\n"
      + lib.concatMapStrings (domain: "rebind-domain-ok=/${domain}/\n") cfg.rebindDomains
    )
    + lib.optionalString (cfg.upstreamServers != [ ]) (
      "no-resolv\n" + lib.concatMapStrings (server: "server=${server}\n") cfg.upstreamServers
    )
    + lib.concatMapStrings (domain: "${nftsetLine domain}\n") staticDomains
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
      gnugrep
      iproute2
      jq
      nftables
      resolver
      util-linux
    ];
    text = ''
      shopt -s inherit_errexit
      ${listsLib}
      static_mode=${lib.escapeShellArg (if cfg.mode == null then "" else cfg.mode)}
      static_scope_entries=${toString (lib.length cfg.scopeDomains + lib.length cfg.scopeCidrs)}
      conf_file=${confFile}
      lock_file=${lockFile}
      state_file=${stateFile}
      saved_file=${savedFile}
      record_file=${recordFile}
      closed_tag=${lib.escapeShellArg closedTag}
      network=${lib.escapeShellArg "${cfg.subnet} ${lib.defaultTo "-" cfg.subnet6} ${lib.defaultTo "-" cfg.interface}"}
      rules_hash=${rulesHash}
      static_cidrs=(${lib.escapeShellArgs cfg.scopeCidrs})
      interface=${lib.escapeShellArg (if cfg.interface == null then "" else cfg.interface)}
      domain_re=${lib.escapeShellArg "^${domainRegex}$"}
      cidr_re=${lib.escapeShellArg "^${cidrRegex}$"}
      address_re=${lib.escapeShellArg "^${ipv4Regex}$"}
      fails_closed=${lib.boolToString failsClosed}
      has_hooks=${lib.boolToString hasHooks}

      log() { echo "[egress-guard] $*"; }
      die() { log "$*"; exit 1; }

      on_exit() {
        local rc=$?
        [ "$rc" -eq 0 ] && return 0
        # Or a reapply before the stop puts back the rules of a start that failed.
        rm -f "$state_file"
        if "$fails_closed"; then
          log "FATAL: setup failed (rc=$rc); egress from ${cfg.subnet} stays closed until the guard starts cleanly"
        else
          log "FATAL: setup failed (rc=$rc)"
        fi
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

      # A write that stops half way leaves the old file whole. 0644 whatever the unit's UMask: the
      # resolver's user reads dnsmasq's configuration.
      replace_file() {
        (umask 022 && cat > "$1.new") && mv "$1.new" "$1" && return 0
        rm -f "$1.new" 2> /dev/null || true
        return 1
      }

      # Best effort: the record only spares the next start a cut, and without it that start cuts.
      write_record() {
        local err
        err=$(replace_file "$1" <<< "$2" 2>&1) ||
          log "WARN: cannot record this start, so the next one in enforce cuts the open connections: $err"
      }

      # The pure steps, for the tests: result on stdout, messages on stderr, no side effects.

      scope_domain_lines() {
        local entry
        while IFS= read -r entry; do
          [ -n "$entry" ] || continue
          if ! [[ $entry =~ $domain_re ]]; then
            log "malformed entry in $1: $entry" >&2
            return 1
          fi
          printf ${lib.escapeShellArg "${nftsetLine "%s"}\\n"} "$entry"
        done
      }

      scope_elements() {
        local entry
        while IFS= read -r entry; do
          [ -n "$entry" ] || continue
          if [[ $entry == *:* ]]; then
            log "WARN: skipped $entry from $1: the allowlist is IPv4 only" >&2
          elif [[ $entry =~ $cidr_re ]]; then
            echo "$entry"
          else
            log "malformed entry in $1: $entry" >&2
            return 1
          fi
        done
      }

      resolve_mode() {
        if [ -n "$1" ]; then
          echo "$1"
        elif [ "$2" -gt 0 ]; then
          log "mode not set and the scope lists have entries: enforce" >&2
          echo enforce
        else
          log "WARNING: mode not set and the scope lists are empty: monitor (NO EGRESS BLOCKING)" >&2
          echo monitor
        fi
      }

      allow_listing() {
        jq -r '.nftables[].set? // empty | .elem[]?.elem? // empty | "\(.val) \(.expires)"'
      }

      allow_elements() {
        local address left
        while read -r address left; do
          [[ $address =~ $address_re && $left =~ ^[0-9]+$ ]] || continue
          [ "$left" -gt "$1" ] || continue
          echo "add element ${table} allow { $address expires $((left - $1))s }"
        done
      }

      render_state() {
        local mode=$1
        shift
        # Remove the lock a firewall stop leaves, in the same transaction that opens the gate.
        echo "table ${lockTable}"
        echo "delete table ${lockTable}"
        echo "flush set ${table} scope-runtime"
        if [ "$#" -gt 0 ]; then
          echo "add element ${table} scope-runtime { $(IFS=,; echo "$*") }"
        fi
        case $mode in
          enforce) cat ${gateFile "enforce"} ;;
          monitor) cat ${gateFile "monitor"} ;;
          off) ;;
          *)
            log "unknown mode: $mode" >&2
            return 1
            ;;
        esac
      }

      interface_problem() {
        if [ -z "$1" ]; then
          log "the gateway ${cfg.gateway} is on no interface yet: its interface is not checked" >&2
        elif [ "$1" != "$2" ]; then
          echo "the gateway ${cfg.gateway} is on $1, not on the interface set, $2: traffic through the bridge is not matched by its name"
        fi
      }

      # The domains come on stdin.
      state_record() {
        local mode=$1 network=$2 rules=$3 entry
        shift 3
        {
          echo "mode $mode"
          echo "network $network"
          echo "rules $rules"
          while IFS= read -r entry; do
            [ -z "$entry" ] || echo "domain $entry"
          done
          for entry in "$@"; do
            echo "cidr ''${entry%/32}"
          done
        } | LC_ALL=C sort -u
      }

      cut_reason() {
        local gone rc=0
        grep -q '^mode ' <<< "$1" || rc=$?
        if [ "$rc" -eq 1 ]; then
          echo "no record of the previous start"
          return 0
        elif [ "$rc" -eq 0 ]; then
          gone=$(grep -vxF -f <(echo "$2") <<< "$1") || rc=$?
        fi
        case $rc in
          0) echo "the previous start let more through: $(awk 'NR <= 5 { printf "%s%s", (NR > 1 ? ", " : ""), $0 } END { if (NR > 5) printf " and %d more", NR - 5 }' <<< "$gone")" ;;
          1) ;;
          *) echo "cannot compare with the previous record (grep rc=$rc)" ;;
        esac
      }

      # Whether one of the guard's tables in the listing on stdin carries the tag.
      guarded() {
        jq -e --arg tag "$closed_tag" '
          any(.nftables[].table // empty;
            .family == "${tableFamily}" and (.name == "${tableName}" or .name == "${lockTableName}") and .comment == $tag)
        ' > /dev/null
      }

      start() {
        trap on_exit EXIT
        local previous
        previous=$(cat "$record_file" 2> /dev/null) || true
        # Close first, so that a setup that fails half way leaves egress closed: the record of the
        # last start holds until the new rules apply. Without the close, egress may open before.
        if ! "$fails_closed"; then
          rm -f "$record_file"
        elif ! nft -f ${gateFile "closed"}; then
          rm -f "$record_file"
          die "cannot close egress from ${cfg.subnet}"
        fi
        # A wrong bridge name leaves forged and IPv6 link-local sources unmatched.
        if "$has_hooks" && [ -n "$interface" ]; then
          local device problem
          device=$(ip -o -4 addr show to ${cfg.gateway} | awk '{ sub(/@.*/, "", $2); print $2; exit }')
          problem=$(interface_problem "$device" "$interface")
          if [ -n "$problem" ]; then
            if "$fails_closed"; then
              die "$problem"
            fi
            log "WARN: $problem"
          fi
        fi

        local domains="" cidrs="" n_domains=0 n_cidrs=0 domain_lines scope mode conf state current reason
        local -a elements=()
        if [ -n "$lists_dir" ]; then
          domains=$(read_list "$lists_dir/scope-domains.txt")
          cidrs=$(read_list "$lists_dir/scope-cidrs.txt")
        fi
        [ -z "$domains" ] || n_domains=$(wc -l <<< "$domains")
        [ -z "$cidrs" ] || n_cidrs=$(wc -l <<< "$cidrs")
        domain_lines=$(scope_domain_lines "$lists_dir/scope-domains.txt" <<< "$domains")
        scope=$(scope_elements "$lists_dir/scope-cidrs.txt" <<< "$cidrs")
        [ -z "$scope" ] || mapfile -t elements <<< "$scope"

        mode=$(resolve_mode "$static_mode" $((static_scope_entries + n_domains + n_cidrs)))
        if [ "$mode" != enforce ]; then
          log "WARNING: mode $mode: outbound traffic is NOT blocked. Add scope entries or set services.artex.egressGuard.mode = \"enforce\"."
        fi
        ${lib.optionalString (cfg.subnet6 == null && cfg.interface == null) ''
          if [ "$mode" = enforce ]; then
            log "WARN: neither interface nor subnet6 is set: IPv6 egress is NOT filtered (keep the network IPv4-only)"
          fi
        ''}

        conf=$(cat ${staticConf}; [ -z "$domain_lines" ] || echo "$domain_lines")
        dnsmasq --test --conf-file=- <<< "$conf"
        replace_file "$conf_file" <<< "$conf"

        state=$(render_state "$mode" "''${elements[@]}")
        replace_file "$state_file" <<< "$state"
        rm -f "$record_file"
        # Flush allow, or a name taken out of the scope stays reachable until its address expires.
        { echo "flush set ${table} allow"; cat "$state_file"; } | nft -f -
        # The allow set is empty now: no reload may put back what a save kept before.
        rm -f "$saved_file"

        current=$(
          { cat ${staticDomainsList}; echo "$domains"; } |
            state_record "$mode" "$network" "$rules_hash" "''${static_cidrs[@]}" "''${elements[@]}"
          cat ${rebindRecord}
        )
        if [ "$mode" = enforce ]; then
          reason=$(cut_reason "$previous" "$current")
          if [ -n "$reason" ]; then
            log "$reason"
            ${cutConnections}
          else
            log "open connections kept: the previous start let no more through"
          fi
        fi
        write_record "$record_file" "$current"

        log "rules applied (mode=$mode, subnet=${cfg.subnet}, domain suffixes: ${toString (lib.length staticDomains)} configured + $n_domains from the scope file, scope CIDRs: ${toString (lib.length cfg.scopeCidrs)} configured + ''${#elements[@]} from the scope file)"
      }

      # Before the firewall creates the table: without a tagged table or lock, as while the guard is
      # disabled or an older one runs, egress may have gone unguarded.
      forget_if_unguarded() {
        nft -j list tables | guarded || rm -f "$record_file"
      }

      save() {
        local listing
        [ -e "$state_file" ] || return 0
        listing=$(nft -j list set ${table} allow | allow_listing)
        replace_file "$saved_file" <<< "$listing"
      }

      # After the firewall's rules, which recreate the table as at boot. Only a started guard has a state.
      reapply() {
        local restore="" age put_back=""
        [ -e "$state_file" ] || return 0
        if [ -e "$saved_file" ]; then
          age=$(($(date +%s) - $(stat -c %Y "$saved_file")))
          restore=$(allow_elements "$age" < "$saved_file")
          put_back=", allowed addresses put back: $(grep -c . <<< "$restore" || true)"
        fi
        { cat "$state_file"; [ -z "$restore" ] || echo "$restore"; } | nft -f -
        rm -f "$saved_file"
        log "rules re-applied$put_back"
      }

      reload() {
        reapply
        kill -HUP "$MAINPID"
        log "resolver cache cleared"
      }

      stop() {
        # A run's files go with it: while the guard is stopped a save finds no state, and no reload
        # puts back addresses saved in an earlier run.
        rm -f "$conf_file" "$state_file" "$saved_file"
        "$has_hooks" || return 0
        nft list table ${table} > /dev/null 2>&1 || return 0
        nft -f ${gateFile idleState}
        if "$fails_closed"; then
          log "egress from ${cfg.subnet} closed until the guard starts again"
        else
          log "DNS from ${cfg.subnet} no longer redirected until the guard starts again"
        fi
      }

      # The tests source this script: run a step only when it is executed.
      if [[ ''${BASH_SOURCE[0]} == "$0" ]]; then
        # One step at a time: the firewall's save runs in its own unit, unordered with the guard's
        # steps. Root's alone, or the resolver's user could open the lock and hold it.
        (umask 077 && : >> "$lock_file")
        exec 9< "$lock_file"
        flock 9
        case "''${1:-}" in
          start) start ;;
          save) save ;;
          reload) reload ;;
          reapply) reapply ;;
          stop) stop ;;
          forget-if-unguarded) forget_if_unguarded ;;
          *)
            echo "usage: ${unit}-ctl start|save|reload|reapply|stop|forget-if-unguarded" >&2
            exit 2
            ;;
        esac
      fi
    '';
  };

  forgetIfUnguarded = "-${lib.getExe ctl} forget-if-unguarded";

  reportProgram = pkgs.writeText "${unit}-report.awk" ''
    ARGIND == 1 {
      mode = $1; sub(/^ARTEX-EGRESS-/, "", mode); dst = ""; proto = ""; port = "-"
      for (i = 2; i <= NF; i++) {
        if ($i ~ /^DST=/) dst = substr($i, 5)
        else if ($i ~ /^PROTO=/) proto = substr($i, 7)
        else if ($i ~ /^DPT=/) port = substr($i, 5)
      }
      if (dst != "") flagged[mode, dst, proto, port]++
      next
    }
    ARGIND == 2 {
      for (i = 1; i < NF; i++) {
        if (($i == "reply" || $i == "cached") && $NF ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { name_of[$NF] = $(i + 1); break }
        if ($i ~ /^query\[(A|AAAA)\]$/) { queried[tolower($(i + 1))]++; break }
      }
      next
    }
    ARGIND == 3 { allowed[$0] = 1 }

    function is_allowed(name) {
      for (;;) {
        if (name in allowed) return 1
        if (!sub(/^[^.]*\./, "", name)) return 0
      }
    }

    END {
      PROCINFO["sorted_in"] = "@val_num_desc"
      print "=== 1) Connections flagged by the firewall (since: " since ") ==="
      for (key in flagged) {
        split(key, f, SUBSEP)
        printf "%6s  %-8s %-16s %-5s %-6s %s\n", flagged[key], f[1], f[2], f[3], f[4], (f[2] in name_of) ? name_of[f[2]] : "(no DNS: direct address)"
      }
      print ""
      print "=== 2) Resolved names outside the allowlist (candidates to allow or investigate) ==="
      for (name in queried)
        if (!is_allowed(name)) printf "%6s  %s\n", queried[name], name
    }
  '';

  report = pkgs.writeShellApplication {
    name = "${unit}-report";
    runtimeInputs = with pkgs; [
      gawk
      systemd
    ];
    text = ''
      # Calibration report, as upstream's egress-guard/report.sh.
      ${listsLib}
      since=''${1:-24 hours ago}

      # Without system journal access, journalctl silently shows only the caller's messages.
      if [ -z "$(journalctl --system --lines=1 --quiet 2> /dev/null)" ]; then
        echo "${unit}-report: cannot read the system journal; run it as root or as a member of the systemd-journal group" >&2
        exit 1
      fi

      gawk -v since="$since" -f ${reportProgram} \
        <(journalctl --dmesg --since="$since" --output=cat --no-pager --quiet --grep='^ARTEX-EGRESS-' || true) \
        <(journalctl --unit=${unit}.service --output=cat --no-pager --quiet || true) \
        <(
          read_list ${staticDomainsList}
          if [ -n "$lists_dir" ]; then read_list "$lists_dir/scope-domains.txt"; fi
        )
    '';
  };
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
        it, DNS to the gateway aside) until the guard has built the
        allowlist, and closed again when the guard stops or fails, or the
        firewall stops or restarts. With `monitor`, DNS is redirected to the
        resolver only while the guard runs. To turn the guard off, set `off`
        or disable it.

        A start in `enforce` cuts the connections the network opened
        before when the previous start let more through: it ran in
        `monitor` or `off`, it allowed a domain or CIDR that this start does
        not list (one that a broader entry covers counts too), it guarded
        another subnet or interface, or it applied other nftables rules, as
        after an update of this module. It also cuts them when it cannot
        tell what the network could reach meanwhile: after a boot or a start
        that failed after applying its rules, or when egress went unguarded,
        as while the guard was disabled with the nftables firewall still on.
        Other starts keep open connections, such as a restart with the same
        scope, a firewall restart, a start after one that failed with egress
        closed, or a start after a disable that also turned the firewall
        off, since the firewall's stop kept egress closed. To cut them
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

    # The race fails closed, so a warning, not a refusal. Monitor and off boot with egress open.
    warnings =
      lib.optional (failsClosed && lib.versionOlder config.systemd.package.version "259")
        "services.artex.egressGuard: systemd ${config.systemd.package.version} ignores nftables.service's ExecReloadPost, so a firewall reload during a guard start can leave egress closed until the guard's next start or reload.";

    networking.nftables.enable = true;
    networking.nftables.tables.${tableName} = {
      family = tableFamily;
      content = tableContent;
    };

    systemd.services.nftables.serviceConfig = {
      # systemd drops the reload it propagates to a guard that is starting, and the save below waits
      # for the start: put the guard's state back after the firewall's rules. systemd 259 or later.
      ExecReloadPost = [ "-${lib.getExe ctl} reapply" ];
      # A firewall stop, which a restart does, deletes the table: lock the network first.
      ExecStop = lib.mkIf failsClosed (
        lib.mkBefore [ "${lib.getExe' pkgs.nftables "nft"} -f ${lockRuleset}" ]
      );
      # The record matters only to a guard that can start in enforce.
      ExecStartPre = lib.mkIf failsClosed [ forgetIfUnguarded ];
      # A reload recreates the table with the allow set empty: save it first for the guard's reload.
      ExecReload = lib.mkBefore (
        lib.optional failsClosed forgetIfUnguarded ++ [ "-${lib.getExe ctl} save" ]
      );
    };

    networking.firewall.extraInputRules = ''
      ip saddr ${cfg.subnet} ip daddr ${cfg.gateway} ${dnsMatch} accept comment "artex-egress-guard resolver"
    '';

    environment.systemPackages = [ report ];

    # For the tests.
    system.build.artexEgressGuardCtl = ctl;

    systemd.services.${unit} = {
      description = "ARTEX egress guard";
      # One system for every host: only the version is read.
      documentation = [
        "https://github.com/BaaRai/ARTEX/blob/v${flake.packages.x86_64-linux.artex.version}/egress-guard/README.md"
      ];
      wantedBy = [ "multi-user.target" ];
      requires = [ "nftables.service" ];
      # After Docker, so the bridge of a network it creates at start exists for the interface check.
      after = [
        "nftables.service"
        "docker.service"
      ];
      # On a firewall reload: clear the resolver's cache, and before systemd 259 put the state back.
      unitConfig.ReloadPropagatedFrom = [ "nftables.service" ];
      # The mode can depend on the configured lists: restart to recompute it.
      restartTriggers = [ tableContent ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        ExecStartPre = "+${lib.getExe ctl} start";
        ExecStart = "${lib.getExe resolver} --keep-in-foreground --conf-file=${confFile}";
        ExecReload = "+${lib.getExe ctl} reload";
        ExecStopPost = "+${lib.getExe ctl} stop";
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
