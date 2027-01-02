# The stack of upstream's docker-compose.yml on one NixOS host, but with PostgreSQL on the host.
{ flake, ... }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.artex;
  # The egress guard is a module of its own: it may not be imported, or may guard another network.
  guarded = cfg.egressGuard.enable or false && cfg.egressGuard.gateway == networks.default.gateway;

  inherit (pkgs.stdenv.hostPlatform) system;
  inherit (flake.lib) imageRef;
  artexPackages = flake.packages.${system} or { };

  docker = lib.getExe' config.virtualisation.docker.package "docker";
  nft = lib.getExe' pkgs.nftables "nft";

  # The skills the panel reads, from its image, so that they match the image's ARTEX.
  inherit (cfg.images.panel) skills;
  skillsSync = flake.lib.skillsSync pkgs (flake.lib.skillsDecide pkgs);

  stateDir = "/var/lib/artex";
  dataDir = "${stateDir}/data";
  runnerDir = "${stateDir}/runner";
  secretsDir = "${stateDir}/secrets";
  pgSocketDir = "/run/artex-postgresql";

  # The panel mounts data, keys and skills; the runner, data's tasks and egress-audit through
  # their binds in runner, which the panel cannot reach.
  stateDirs = {
    ${stateDir} = "0755";
    ${dataDir} = "0755";
    "${dataDir}/tasks" = "0755";
    "${dataDir}/egress-audit" = "0755";
    "${stateDir}/keys" = "0700";
    "${stateDir}/skills" = "0755";
    "${stateDir}/skills-upstream" = "0755";
    ${runnerDir} = "0755";
    ${secretsDir} = "0700";
  };

  # Upstream's service names: the panel and the runner reach each other by them.
  panel = "artex";
  runner = "artex-runner";

  # Compose's names for a project called artex, and the two names upstream fixes. The subnets
  # are fixed, outside the address pools, which keeps the pools to the task networks; the
  # panel's is where upstream's docker-compose.egress.yml, and the egress guard, expect it.
  networks = {
    default = {
      name = "artex_default";
      internal = false;
      subnet = "172.31.250.0/24";
      gateway = "172.31.250.1";
      bridge = cfg.network.bridgeName;
    };
    runner = {
      name = "artex_runner-net";
      internal = true;
      subnet = "172.31.251.0/24";
      gateway = "172.31.251.1";
    };
    egress = {
      name = "egress-net";
      internal = false;
      subnet = "172.31.252.0/24";
      gateway = "172.31.252.1";
    };
    capture = {
      name = "capture-net";
      internal = true;
      subnet = "172.31.253.0/24";
      gateway = "172.31.253.1";
    };
  };

  # docker0's address without address pools; with them, it would take the first.
  bridgeIp = "172.17.0.1/16";

  # What Docker gets, with the pools other modules add: the task networks are taken from them.
  daemonSettings = config.virtualisation.docker.daemon.settings;
  poolsByIpv4 = lib.partition isIpv4Cidr (
    map (pool: pool.base) (daemonSettings.default-address-pools or [ ])
  );
  pools = poolsByIpv4.right;
  poolsNotIpv4 = poolsByIpv4.wrong;
  poolsOverlap = lib.filter (subnet: lib.any (pool: overlaps pool subnet) pools) (
    map (network: network.subnet) (lib.attrValues networks)
    ++ lib.optional (daemonSettings ? bip) daemonSettings.bip
  );
  # daemon/network.go (moby 29): a network the runner creates, which sets no EnableIPv6, takes
  # it from these options, read as strconv.ParseBool does. The daemon's ipv6 is docker0's alone.
  networksIpv6 =
    lib.elem
      (toString (daemonSettings.default-network-opts.bridge."com.docker.network.enable_ipv6" or false))
      [
        "1"
        "t"
        "T"
        "true"
        "TRUE"
        "True"
      ];

  taskDnsInPools =
    lib.filter (address: isIpv4 address && lib.any (pool: overlaps pool "${address}/32") pools)
      (
        lib.filter lib.isString (
          builtins.split "[,[:space:]]+" (toString (cfg.runner.settings.ARTEX_TASK_DNS or ""))
        )
      );

  tokenFile =
    if cfg.runnerTokenFile != null then cfg.runnerTokenFile else "${secretsDir}/runner-token";
  passwordFile =
    if cfg.database.passwordFile != null then
      cfg.database.passwordFile
    else
      "${secretsDir}/database-password";

  settingsType = lib.types.attrsOf (
    lib.types.nullOr (
      lib.types.oneOf [
        lib.types.singleLineStr
        lib.types.int
        lib.types.bool
      ]
    )
  );

  toEnv =
    settings:
    lib.mapAttrs (_: value: if lib.isBool value then lib.boolToString value else toString value) (
      lib.filterAttrs (_: value: value != null) settings
    );

  envFile =
    name: env:
    pkgs.writeText "artex-${name}.env" (
      lib.concatStrings (lib.mapAttrsToList (key: value: "${key}=${value}\n") env)
    );

  # Set by the module, after the settings and the environment files.
  panelManaged = {
    ARTEX_JWT_KEY_DIR = "/app/keys";
    ARTEX_RUNNER_URL = "http://${runner}:8789";
  };
  panelSecretNames = [
    "ARTEX_RUNNER_TOKEN"
  ]
  ++ lib.optional (cfg.database.createLocally || cfg.database.dsnFile != null) "ARTEX_PG_DSN";

  runnerManaged = {
    DOCKER_SOCK = "/var/run/docker.sock";
    ARTEX_WORKER_IMAGE = imageRef cfg.images.worker;
    ARTEX_EGRESS_PROXY_IMAGE = imageRef cfg.images.egressProxy;
    ARTEX_WORKSPACE_ROOT = "/app/data/tasks";
    ARTEX_HOST_WORKSPACE_ROOT = "${runnerDir}/tasks";
    ARTEX_AUDIT_ROOT = "/app/data/egress-audit";
    ARTEX_HOST_AUDIT_ROOT = "${runnerDir}/egress-audit";
    ARTEX_HOST_KEYS_ROOT = "${stateDir}/keys";
    ARTEX_EGRESS_NET = networks.egress.name;
    ARTEX_CAPTURE_NET = networks.capture.name;
  };
  runnerSecretNames = [ "ARTEX_RUNNER_TOKEN" ];

  managedIn =
    settings: managed: secretNames:
    lib.intersectLists (lib.attrNames settings) (lib.attrNames managed ++ secretNames);

  # The runner needs each root at the same path as the host has it.
  extraBindRoots = lib.filter (root: root != "") (
    map lib.trim (
      lib.splitString "," (toString (cfg.runner.settings.ARTEX_WORKER_EXTRA_BIND_ROOTS or ""))
    )
  );

  publish =
    address: port:
    "${if lib.hasInfix ":" address then "[${address}]" else address}:${toString port}:${toString port}";

  isLoopback = address: lib.hasPrefix "127." address || address == "::1";

  # The x-logging anchor of upstream's compose file.
  logging = [
    "--log-driver=json-file"
    "--log-opt=max-size=10m"
    "--log-opt=max-file=3"
  ];

  # Dotted quads without leading zeros, which lib.toInt refuses.
  octetPattern = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  ipv4Pattern = "${octetPattern}(\\.${octetPattern}){3}";
  ipv4CidrPattern = "${ipv4Pattern}/(3[0-2]|[12]?[0-9])";
  isIpv4 = address: builtins.match ipv4Pattern address != null;
  isIpv4Cidr = cidr: builtins.match ipv4CidrPattern cidr != null;

  ipv4 = address: lib.foldl (sum: octet: sum * 256 + lib.toInt octet) 0 (lib.splitString "." address);
  overlaps =
    a: b:
    let
      parse =
        cidr:
        let
          parts = lib.splitString "/" cidr;
        in
        {
          start = ipv4 (lib.head parts);
          bits = lib.toInt (lib.last parts);
        };
      pa = parse a;
      pb = parse b;
      block = lib.foldl (size: _: size * 2) 1 (lib.range 1 (32 - lib.min pa.bits pb.bits));
    in
    isIpv4Cidr a && isIpv4Cidr b && pa.start / block == pb.start / block;

  # The files in order, the last value of each variable winning: docker keeps every
  # duplicate, and Go and glibc read the first.
  writeEnv = ''
    write_env() {
      local out=$1 file
      shift
      for file in "$@"; do
        cat -- "$file"
        echo
      done > "$out.all"
      tac "$out.all" \
        | awk '/^[[:space:]]*(#|$)/ { next } { key = $0; sub(/=.*/, "", key); sub(/^[[:space:]]+/, "", key) } !seen[key]++' \
        | tac > "$out"
      rm "$out.all"
    }
  '';

  urlEncode = ''
    url_encode() {
      local LC_ALL=C string=$1 out="" char i
      for ((i = 0; i < ''${#string}; i++)); do
        char=''${string:i:1}
        case $char in
          [A-Za-z0-9._~-]) out+=$char ;;
          *) printf -v char '%%%02X' "'$char" && out+=$char ;;
        esac
      done
      printf %s "$out"
    }
  '';

  dockerScript =
    name: extra: text:
    pkgs.writeShellApplication {
      name = "artex-${name}";
      runtimeInputs =
        with pkgs;
        [
          config.virtualisation.docker.package
          coreutils
        ]
        ++ extra;
      # Each script has both helpers, used or not.
      excludeShellChecks = [ "SC2329" ];
      text = ''
        read_secret() {
          local value
          value=$(< "$1")
          if [[ -z $value || $value == *$'\n'* ]]; then
            echo "$1 must hold one non-empty line" >&2
            return 1
          fi
          printf %s "$value"
        }

        # A link where a state directory goes is refused, rather than followed.
        state_dir() {
          if [ -L "$1" ]; then
            echo "$1 is a link: refusing it" >&2
            return 1
          fi
          install -d -m "$2" "$1"
        }
      ''
      + text;
    };

  # Drops new connections from the task networks to this host, ahead of the NixOS firewall.
  tasksFirewall = pkgs.writeText "artex-tasks.nft" ''
    table inet artex-tasks
    delete table inet artex-tasks
    table inet artex-tasks {
      set pools {
        type ipv4_addr
        flags interval
        auto-merge
        elements = { ${lib.concatStringsSep ", " pools} }
      }
      chain input {
        type filter hook input priority filter - 10; policy accept;
        # Docker's bridges, br-<id>: the host's own connections to a gateway come in on lo.
        iifname "br-*" ip saddr @pools ct state != { established, related } drop
      }
    }
  '';
  tasksFirewallStop = pkgs.writeText "artex-tasks-stop.nft" ''
    table inet artex-tasks
    delete table inet artex-tasks
  '';
  # Reads the set back, in nft's syntax, when Docker does not answer. An element of a form
  # it does not know fails the read, rather than drop out of the set.
  tasksFirewallElements = pkgs.writeText "artex-tasks-elements.jq" ''
    .nftables[].set.elem[]?
    | if type == "string" then .
      elif .prefix then "\(.prefix.addr)/\(.prefix.len)"
      elif .range then "\(.range[0])-\(.range[1])"
      else error("an element of unknown form: \(tojson)") end
  '';

  # The rule set, and the subnets of the runner's task networks: each stays until its task is
  # deleted, in the pools it came from.
  loadTasksFirewall = pkgs.writeShellApplication {
    name = "artex-tasks-firewall";
    runtimeInputs = with pkgs; [
      config.virtualisation.docker.package
      coreutils
      findutils
      gawk
      jq
      nftables
    ];
    text = ''
      status=0 subnets="" kept=""
      if ids=$(docker network ls --quiet --filter label=artex.managed_by=artex-runner); then
        # This fails on a network deleted since, which needs no rule, or on Docker gone silent.
        subnets=$(xargs -r docker network inspect --format '{{if index .Labels "artex.task"}}{{range .IPAM.Config}}{{println .Subnet}}{{end}}{{end}}' <<< "$ids") \
          || docker info > /dev/null 2>&1 || status=1
      else
        status=1
      fi
      if [ "$status" != 0 ]; then
        # A switch that changes the pools or Docker's package reloads this with Docker stopped.
        echo "Docker did not answer: the rule keeps the task networks it had" >&2
        # No table, nothing to keep; a set that cannot be read stops this before the load.
        if nft list table inet artex-tasks > /dev/null 2>&1; then
          kept=$(nft -j list set inet artex-tasks pools | jq -r -f ${tasksFirewallElements})
        fi
      fi
      elements=$(printf '%s\n' "$subnets" "$kept" | awk 'NF && !/:/' | paste -sd, -)
      {
        cat ${tasksFirewall}
        [ -z "$elements" ] || echo "add element inet artex-tasks pools { $elements }"
      } | nft -f -
      # Without Docker, a reload succeeds, so that the switch does, and a start fails.
      [ "''${1-}" = reload ] || exit "$status"
    '';
  };
  stopTasks = dockerScript "stop-tasks" (with pkgs; [ findutils ]) ''
    docker ps --quiet --filter label=artex.managed_by=artex-runner | xargs -r docker stop
  '';

  # The runner refuses a task network without isolated gateways, which it made before v0.7.3,
  # while containers are on it. A task's workspace is on this host, and its next command makes its
  # network and containers again.
  dropOldTaskNetworks = dockerScript "drop-old-task-networks" (with pkgs; [ findutils ]) ''
    docker network ls --quiet --filter label=artex.managed_by=artex-runner --filter label=artex.task \
      | xargs -r docker network inspect --format '{{.Id}} {{.Name}} {{index .Labels "artex.task"}} {{with index .Options "com.docker.network.bridge.gateway_mode_ipv4"}}{{.}}{{end}}' \
      | while read -r id name task mode; do
        [ -z "$mode" ] || continue
        echo "$name is from ARTEX before v0.7.3: removing it and its task's containers"
        docker ps --all --quiet --filter label=artex.managed_by=artex-runner --filter "label=artex.task=$task" \
          | xargs -r docker rm --force > /dev/null
        docker network rm "$id" > /dev/null || echo "cannot remove $name: task $task fails until it is gone" >&2
      done
  '';

  setup =
    dockerScript "setup"
      (
        with pkgs;
        [ util-linux ] ++ lib.optional cfg.database.createLocally config.services.postgresql.finalPackage
      )
      ''
        umask 022
        ${lib.concatStrings (lib.mapAttrsToList (dir: mode: "state_dir ${dir} ${mode}\n") stateDirs)}
        # bind_dir SOURCE TARGET: TARGET becomes a bind of the directory at SOURCE, in this
        # host's mount namespace, where Docker sees it. The bind keeps that directory should
        # SOURCE be renamed, until the next run binds what is at SOURCE then.
        bind_dir() {
          state_dir "$2" 0755
          [ "$(stat -c %d:%i -- "$1")" = "$(stat -c %d:%i -- "$2")" ] && return 0
          while mountpoint -q -- "$2"; do
            umount --lazy -- "$2"
          done
          mount --bind -- "$1" "$2"
        }
        bind_dir ${dataDir}/tasks ${runnerDir}/tasks
        bind_dir ${dataDir}/egress-audit ${runnerDir}/egress-audit

        generate() {
          [ -s "$1" ] && return 0
          (umask 077 && head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$1.new")
          mv "$1.new" "$1"
        }
        ${lib.optionalString (cfg.runnerTokenFile == null) "generate ${tokenFile}"}
        ${lib.optionalString cfg.database.createLocally ''
          ${lib.optionalString (cfg.database.passwordFile == null) "generate ${passwordFile}"}
          password=$(read_secret ${lib.escapeShellArg passwordFile})
          # psql's \password sends the server a SCRAM verifier, never the password; without a
          # terminal (setsid), it reads stdin. The settings keep the verifier out of the log.
          printf '%s\n%s\n' "$password" "$password" |
            PGPORT=${toString config.services.postgresql.settings.port} setsid --wait \
              runuser -u postgres -- psql -X -q -v ON_ERROR_STOP=1 -d postgres \
              -c "SET log_statement = 'none'" \
              -c "SET log_min_error_statement = 'panic'" \
              -c "SET log_min_duration_statement = -1" \
              -c "SET log_min_duration_sample = -1" \
              -c "SET log_transaction_sample_rate = 0" \
              -c "SET password_encryption = 'scram-sha-256'" \
              -c 'ALTER ROLE artex LOGIN' \
              -c '\password artex'
        ''}

        # Each of the panel image's skills follows the image until it is edited or deleted here.
        # The workers get these too, in place of their image's.
        ${lib.getExe skillsSync} ${skills} ${stateDir}/skills ${stateDir}/skills-upstream

        # network NAME INTERNAL SUBNET GATEWAY [BRIDGE]: created, or recreated when it differs.
        network() {
          local name=$1 want="$2 $3 $4 ''${5:-}" have options=()
          if have=$(docker network inspect --format '{{.Internal}} {{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{end}} {{index .Options "com.docker.network.bridge.name"}}' "$name" 2> /dev/null); then
            [ "$have" = "$want" ] && return 0
            echo "network $name is '$have', not '$want': recreating it"
            docker network rm "$name"
          fi
          [ -z "''${5:-}" ] || options=(--opt "com.docker.network.bridge.name=$5")
          docker network create --internal="$2" --subnet "$3" --gateway "$4" "''${options[@]}" "$name"
        }
        ${lib.concatMapStrings (
          network:
          "network ${
            lib.escapeShellArgs [
              network.name
              (lib.boolToString network.internal)
              network.subnet
              network.gateway
              (network.bridge or "")
            ]
          }\n"
        ) (lib.attrValues networks)}
      '';

  images = {
    runner = cfg.images.runner;
    worker = cfg.images.worker;
    egress-proxy = cfg.images.egressProxy;
    panel = cfg.images.panel;
  };

  loadImages = dockerScript "images" [ ] ''
    state_dir ${stateDir}/images 0755
    # load ROLE NAME TAG STREAM: the stamp holds the stream and the image it loaded last, as a
    # tag can stay while its image changes.
    load() {
      local stamp=${stateDir}/images/$1 name=$2 tag=$3 stream=$4 id old_stream="" old_id="" other
      id=$(docker image inspect --format '{{.Id}}' "$name:$tag" 2> /dev/null || true)
      read -r old_stream old_id 2> /dev/null < "$stamp" || true
      if [ -z "$id" ] || [ "$stream $id" != "$old_stream $old_id" ]; then
        "$stream" | docker load
        id=$(docker image inspect --format '{{.Id}}' "$name:$tag")
        echo "$stream $id" > "$stamp"
        if [ -n "$old_id" ] && [ "$old_id" != "$id" ]; then
          docker image rm "$old_id" > /dev/null 2>&1 || true
        fi
      fi
      # Earlier builds, tagged with dockerTools' hash, unless a container still uses them.
      docker image ls --format '{{.Tag}}' "$name" | while read -r other; do
        if [ "$other" != "$tag" ] && [[ $other =~ ^[0-9a-df-np-sv-z]{32}$ ]]; then
          docker image rm "$name:$other" > /dev/null 2>&1 || true
        fi
      done
    }
    ${lib.concatStrings (
      lib.mapAttrsToList (
        role: image:
        "load ${
          lib.escapeShellArgs [
            role
            image.imageName
            image.imageTag
            image
          ]
        }\n"
      ) images
    )}
  '';

  prepare =
    {
      name,
      container,
      files,
      writeSecrets,
    }:
    dockerScript "${name}-prepare" (with pkgs; [ gawk ]) ''
      ${writeEnv}
      ${urlEncode}
      umask 077
      secret_env=/run/artex-${name}/secrets
      trap 'rm -f "$secret_env"' EXIT
      token=$(read_secret ${lib.escapeShellArg tokenFile})
      echo "ARTEX_RUNNER_TOKEN=$token" > "$secret_env"
      ${writeSecrets}
      write_env /run/artex-${name}/env ${lib.escapeShellArgs files} "$secret_env"
      docker rm -f ${container} > /dev/null 2>&1 || true
    '';

  runnerPrepare = prepare {
    name = "runner";
    container = runner;
    files = [
      (envFile "runner-settings" (toEnv cfg.runner.settings))
      (envFile "runner" runnerManaged)
    ];
    writeSecrets = "";
  };

  panelPrepare = prepare {
    name = "panel";
    container = panel;
    files = [
      (envFile "panel-settings" (toEnv cfg.settings))
    ]
    ++ cfg.environmentFiles
    ++ [ (envFile "panel" panelManaged) ];
    writeSecrets =
      lib.optionalString cfg.database.createLocally ''
        password=$(read_secret ${lib.escapeShellArg passwordFile})
        password=$(url_encode "$password")
        echo "ARTEX_PG_DSN=postgres://artex:$password@/artex?host=/run/postgresql&sslmode=disable" >> "$secret_env"
      ''
      + lib.optionalString (cfg.database.dsnFile != null) ''
        dsn=$(read_secret ${lib.escapeShellArg cfg.database.dsnFile})
        echo "ARTEX_PG_DSN=$dsn" >> "$secret_env"
      '';
  };

  runnerArgs = [
    "--name=${runner}"
    "--network=${networks.runner.name}"
    "--security-opt=no-new-privileges=true"
    "--cap-drop=ALL"
    "--cap-add=CHOWN"
    "--volume=/run/docker.sock:/var/run/docker.sock"
    "--volume=${runnerDir}/tasks:/app/data/tasks"
    "--volume=${runnerDir}/egress-audit:/app/data/egress-audit"
    # The runner passes this mount on to every worker.
    "--volume=${stateDir}/skills:/app/skills:ro"
  ]
  ++ map (root: "--volume=${root}:${root}:ro") extraBindRoots
  ++ [
    "--env-file=/run/artex-runner/env"
    # The token reaches curl on stdin, from the shell's own printf.
    ''--health-cmd=printf 'Authorization: Bearer %s\n' "$ARTEX_RUNNER_TOKEN" | curl -fsS -H @- http://127.0.0.1:8789/v1/health''
    "--health-interval=5s"
    "--health-timeout=3s"
    "--health-retries=10"
  ]
  ++ logging
  ++ [ (imageRef cfg.images.runner) ];

  panelArgs = [
    "--name=${panel}"
    "--network=${networks.default.name}"
    "--network=${networks.runner.name}"
    "--network=${networks.capture.name}"
    "--add-host=host.docker.internal:host-gateway"
  ]
  # The guard allows the addresses that its own resolver gives. Docker asks a resolver on loopback
  # from the host's network, past the guard's redirect.
  ++ lib.optional guarded "--dns=${networks.default.gateway}"
  ++ [
    "--security-opt=no-new-privileges=true"
    "--publish=${publish cfg.bindAddress 8787}"
    "--publish=${publish "127.0.0.1" 8788}"
    "--volume=${dataDir}:/app/data"
    # The panel only reads the audit logs.
    "--volume=${dataDir}/egress-audit:/app/data/egress-audit:ro"
    "--volume=${stateDir}/keys:/app/keys"
    "--volume=${stateDir}/skills:/app/skills"
  ]
  ++ lib.optional cfg.database.createLocally "--volume=${pgSocketDir}:/run/postgresql:ro"
  ++ [ "--env-file=/run/artex-panel/env" ]
  ++ logging
  ++ [ (imageRef cfg.images.panel) ];

  # A script, as systemd would expand the healthcheck's variable.
  start =
    name: args:
    pkgs.writeShellScript "artex-${name}-start" ''
      exec ${docker} run --rm --pull=never ${lib.escapeShellArgs args}
    '';

  # The runner's start ends once its health check passes, and the panel's start follows it.
  runnerHealthy = dockerScript "runner-healthy" [ ] ''
    for _ in $(seq 120); do
      case $(docker inspect --format '{{.State.Health.Status}}' ${runner} 2> /dev/null || true) in
        healthy) exit 0 ;;
        unhealthy) echo "${runner} is unhealthy" >&2 && exit 1 ;;
      esac
      sleep 1
    done
    echo "${runner} is not healthy after 120 s" >&2
    exit 1
  '';

  containerService = {
    after = [
      "docker.service"
      "artex-setup.service"
    ];
    requires = [
      "docker.service"
      "artex-setup.service"
    ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      RuntimeDirectoryMode = "0700";
      Restart = "always";
      RestartSec = 5;
    };
  };

  secretPath = lib.types.nullOr lib.types.externalPath;

  # The module runs the package, which streams the image into docker load. buildLayeredImage's
  # tarball carries its stream's passthru, isExe too, and the stream itself as `stream`.
  imageType =
    lib.types.addCheck lib.types.package (image: image.isExe or false && !(image ? stream))
    // {
      description = "dockerTools.streamLayeredImage";
    };

  imageOption =
    name: package: extra:
    lib.mkOption {
      type = imageType;
      default = artexPackages.${package};
      defaultText = lib.literalMD "this flake's `${package}`${extra}";
      description = "The ${name} image, a `dockerTools.streamLayeredImage`.";
    };
in
{
  options.services.artex = {
    enable = lib.mkEnableOption "ARTEX, the panel and its sandbox runner, in Docker";

    bindAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      example = "0.0.0.0";
      description = ''
        Host address that the panel's port 8787 is published on, as upstream's
        `ARTEX_BIND_ADDR`. Docker publishes it past the NixOS firewall. On an
        address other than loopback, a task whose scope includes that address
        reaches the panel through its egress proxy. The recording proxy's port
        8788 is published on 127.0.0.1 only.
      '';
    };

    settings = lib.mkOption {
      type = settingsType;
      default = { };
      example = {
        ARTEX_LLM_PROVIDER = "anthropic";
        ARTEX_TRUSTED_PROXIES = "172.31.250.1/32";
      };
      description = ''
        Environment of the panel, without secrets: they would enter the Nix
        store. See upstream's `.env.example`. `null` unsets a variable. The
        defaults are compose's, `ARTEX_SANDBOX = "required"` and
        `ARTEX_STATEFUL_GUARD`, `ARTEX_PUCT_SCHEDULER` and
        `ARTEX_EXPGRAPH = "on"`, and `ARTEX_UPDATE_CHECK = "0"`, as
        updates come through this flake. The module sets the database, the
        runner's address and token, and `ARTEX_JWT_KEY_DIR` itself. A
        reverse proxy on this host reaches the panel through Docker, from
        the gateway of the panel's network, 172.31.250.1: that is the
        address for `ARTEX_TRUSTED_PROXIES`.
      '';
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.externalPath;
      default = [ ];
      example = [ "/run/secrets/artex.env" ];
      description = ''
        Files with secret environment of the panel, such as
        `ANTHROPIC_API_KEY`, `OPENAI_API_KEY` or `ARTEX_SECRET_KEY`, in
        docker's `--env-file` format: `NAME=value` lines, without quotes.
        They override {option}`services.artex.settings`. A missing file stops
        the panel from starting.
      '';
    };

    runnerTokenFile = lib.mkOption {
      type = secretPath;
      default = null;
      example = "/run/secrets/artex-runner-token";
      description = ''
        File with the token the panel and the runner share. When null, one is
        generated at the first start in {file}`${secretsDir}/runner-token`.
      '';
    };

    database = {
      createLocally = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Run the database on this host's PostgreSQL
          ({option}`services.postgresql`), as database and role `artex`. The
          panel reaches it through a Unix socket that a proxy owns, so peer
          authentication never sees the panel's user IDs, and logs in with a
          SCRAM password.
        '';
      };

      passwordFile = lib.mkOption {
        type = secretPath;
        default = null;
        description = ''
          File with the password of the local role `artex`. When null, one is
          generated at the first start in
          {file}`${secretsDir}/database-password`.
        '';
      };

      dsnFile = lib.mkOption {
        type = secretPath;
        default = null;
        example = "/run/secrets/artex-dsn";
        description = ''
          File with the DSN of an external database, for
          {option}`services.artex.database.createLocally` = false. The panel
          reaches it from its Docker network. Without it, set `ARTEX_PG_DSN`
          or the `ARTEX_PG_*` variables in an environment file.
        '';
      };
    };

    network = {
      bridgeName = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9_.-]{1,15}";
        default = "br-artex";
        description = ''
          Name of the bridge of the panel's network, so that the host's
          firewall, such as {option}`services.artex.egressGuard.interface`,
          can match it.
        '';
      };

      subnet = lib.mkOption {
        type = lib.types.str;
        default = networks.default.subnet;
        readOnly = true;
        description = "Subnet of the panel's network, as upstream's egress overlay sets it.";
      };

      gateway = lib.mkOption {
        type = lib.types.str;
        default = networks.default.gateway;
        readOnly = true;
        description = "Gateway of the panel's network.";
      };
    };

    dockerAddressPools = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            base = lib.mkOption {
              type = lib.types.strMatching ipv4CidrPattern;
              description = "Range the networks are taken from.";
            };
            size = lib.mkOption {
              type = lib.types.ints.between 1 32;
              description = "Prefix length of each network.";
            };
          };
        }
      );
      default = [
        {
          base = "172.24.0.0/14";
          size = 24;
        }
      ];
      description = ''
        Docker's default address pools, IPv4, which the task networks are
        taken from: the runner creates one per task and keeps it until the
        task is deleted, so Docker's own pools, of 31 networks, run out. On
        Docker's bridges, `br-*`, the module drops new connections to this
        host from the pools, and from the task networks of earlier pools:
        another Docker network on this host whose containers reach it needs a
        subnet of its own. Keep the pools clear of the stack's networks,
        172.31.250.0/24 to 172.31.253.0/24, of docker0's, ${bridgeIp} by
        default, and of this host's own networks: on a bridge of this host
        named `br-…`, those would lose new connections too. Each task's
        egress proxy also joins `egress-net`, a /24, which limits them to
        253.
      '';
    };

    worker.extraPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "with pkgs; [ w3m ]";
      description = ''
        Programs added to the worker image, in its /usr/bin. The programs of
        /usr/local/bin come first: its nmap is upstream's artex-nmap. A task
        reaches the network through its egress proxy, which the
        `http_proxy`, `https_proxy` and `all_proxy` variables name.
      '';
    };

    runner.settings = lib.mkOption {
      type = settingsType;
      default = { };
      example = {
        ARTEX_WORKER_MEMORY_MIB = 4096;
        ARTEX_TASK_DNS = "9.9.9.9";
      };
      description = ''
        Environment of the runner. `null` unsets a variable. The defaults are
        compose's, `ARTEX_TASK_NET_PREFIX = "artex-task-"`,
        `ARTEX_CAPTURE_UPSTREAM = "artex:8788"`,
        `ARTEX_LANDLOCK = "enforce"` and
        `ARTEX_DOCKER_MEMORY_OBSERVE = "false"`. Each root in
        `ARTEX_WORKER_EXTRA_BIND_ROOTS` is mounted read-only into the runner,
        as upstream requires. The module sets the images, paths and networks
        itself.
      '';
    };

    images = {
      panel = imageOption "panel" "artex-panel-image" "" // {
        description = ''
          The panel image, a `dockerTools.streamLayeredImage`, with the
          skills it carries as `passthru.skills`: artex-setup keeps those in
          {file}`${stateDir}/skills`, which the panel reads.
        '';
      };
      runner = imageOption "runner" "artex-runner-image" "";
      egressProxy = imageOption "per-task egress proxy" "artex-egress-proxy-image" "";
      worker =
        imageOption "per-task worker" "artex-worker-image"
          ", with {option}`services.artex.worker.extraPackages`"
        // {
          default = artexPackages.artex-worker-image.override { inherit (cfg.worker) extraPackages; };
        };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = system == "x86_64-linux";
        message = "services.artex runs on x86_64-linux only.";
      }
      {
        assertion = cfg.database.createLocally -> cfg.database.dsnFile == null;
        message = "services.artex.database.dsnFile is for an external database: set services.artex.database.createLocally = false.";
      }
      {
        assertion = !cfg.database.createLocally -> cfg.database.passwordFile == null;
        message = "services.artex.database.passwordFile is the local role's: with an external database, the password is in the DSN.";
      }
      {
        assertion = managedIn cfg.settings panelManaged panelSecretNames == [ ];
        message = "services.artex.settings sets ${
          toString (managedIn cfg.settings panelManaged panelSecretNames)
        }, which the module sets.";
      }
      {
        assertion = managedIn cfg.runner.settings runnerManaged runnerSecretNames == [ ];
        message = "services.artex.runner.settings sets ${
          toString (managedIn cfg.runner.settings runnerManaged runnerSecretNames)
        }, which the module sets.";
      }
      {
        assertion = pools != [ ];
        message = "services.artex.dockerAddressPools is empty: the task networks would take Docker's own pools, which the module's firewall rule does not cover.";
      }
      {
        assertion = poolsNotIpv4 == [ ];
        message = "services.artex keeps the task networks on IPv4, which its firewall rule covers: Docker's address pools include ${lib.concatStringsSep ", " poolsNotIpv4}, not IPv4.";
      }
      {
        assertion = !networksIpv6;
        message = "services.artex keeps the task networks on IPv4, which its firewall rule covers: virtualisation.docker.daemon.settings.default-network-opts.bridge.\"com.docker.network.enable_ipv6\" would give them IPv6.";
      }
      {
        assertion = poolsOverlap == [ ];
        message = "services.artex.dockerAddressPools, with the pools other modules add, overlap ${lib.concatStringsSep ", " poolsOverlap}: only the task networks may be in them, as the module keeps those off this host.";
      }
      {
        assertion = taskDnsInPools == [ ];
        message = "services.artex.runner.settings.ARTEX_TASK_DNS has ${lib.concatStringsSep ", " taskDnsInPools}, in Docker's address pools: only the task networks are there, which the egress proxies reach no resolver of this host through.";
      }
      {
        assertion = config.networking.nftables.enable -> !config.networking.nftables.flushRuleset;
        message = "services.artex needs networking.nftables.flushRuleset = false, or every firewall reload deletes the rule that keeps the task networks off this host, and Docker's rules.";
      }
      {
        assertion = cfg.images.panel ? skills;
        message = "services.artex.images.panel has no passthru.skills, the skills its panel reads.";
      }
    ];

    warnings =
      lib.optional (!isLoopback cfg.bindAddress)
        "services.artex.bindAddress is ${cfg.bindAddress}, not a loopback address: tasks whose scope covers this host can reach the panel.";

    services.artex.settings = lib.mapAttrs (_: lib.mkDefault) {
      ARTEX_SANDBOX = "required";
      ARTEX_STATEFUL_GUARD = "on";
      ARTEX_PUCT_SCHEDULER = "on";
      ARTEX_EXPGRAPH = "on";
      ARTEX_UPDATE_CHECK = "0";
    };
    services.artex.runner.settings = lib.mapAttrs (_: lib.mkDefault) {
      ARTEX_TASK_NET_PREFIX = "artex-task-";
      ARTEX_CAPTURE_UPSTREAM = "${panel}:8788";
      ARTEX_LANDLOCK = "enforce";
      ARTEX_DOCKER_MEMORY_OBSERVE = "false";
    };

    virtualisation.docker.enable = true;
    virtualisation.docker.daemon.settings = {
      default-address-pools = cfg.dockerAddressPools;
      bip = lib.mkDefault bridgeIp;
    };

    systemd.services.artex-tasks-firewall = {
      description = "ARTEX firewall: the task networks reach nothing on this host";
      wantedBy = [ "multi-user.target" ];
      # Not Requires=: with live-restore, the containers outlive Docker's stop. After= keeps
      # Docker up while this stops, at shutdown too.
      wants = [ "docker.service" ];
      after = [ "docker.service" ];
      # A reload replaces the table in one transaction; a restart stops the task containers.
      reloadIfChanged = true;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe loadTasksFirewall;
        ExecReload = "${lib.getExe loadTasksFirewall} reload";
        # The task containers stop first, so that none runs on without the rule; the runner
        # starts each again at its task's next command. The table goes even without Docker.
        ExecStop = [
          "-${lib.getExe stopTasks}"
          "${nft} -f ${tasksFirewallStop}"
        ];
      };
    };

    # The task networks are isolated bridges: this host has no address on them, so no route
    # back to their addresses, and its reverse-path filter, which also sees bridged packets,
    # would drop those between a worker and its egress proxy.
    networking.firewall = lib.mkIf (config.networking.firewall.checkReversePath != false) (
      if config.networking.nftables.enable then
        {
          extraReversePathFilterRules = ''
            iifname "br-*" ip saddr { ${lib.concatStringsSep ", " pools} } accept comment "ARTEX task networks"
          '';
        }
      else
        {
          extraCommands = lib.concatMapStrings (pool: ''
            iptables -w -t mangle -I nixos-fw-rpfilter -i br-+ -s ${pool} -j RETURN
          '') pools;
        }
    );

    # dhcpcd would configure each container's veth.
    networking.dhcpcd.denyInterfaces = [ "veth*" ];

    services.postgresql = lib.mkIf cfg.database.createLocally {
      enable = true;
      ensureDatabases = [ "artex" ];
      ensureUsers = [
        {
          name = "artex";
          ensureDBOwnership = true;
        }
      ];
      # postgres too: the panel connects to it to create artex.
      authentication = "local artex,postgres artex scram-sha-256";
    };

    # Root in the panel container could take postgres's user ID; behind this proxy, peer
    # authentication sees the proxy's.
    systemd.sockets.artex-postgresql = lib.mkIf cfg.database.createLocally {
      description = "PostgreSQL socket of the ARTEX panel";
      wantedBy = [ "sockets.target" ];
      socketConfig = {
        ListenStream = "${pgSocketDir}/.s.PGSQL.5432";
        SocketMode = "0600";
      };
    };
    systemd.services.artex-postgresql = lib.mkIf cfg.database.createLocally {
      description = "PostgreSQL proxy of the ARTEX panel";
      # Ordered only: a connection never starts PostgreSQL, and while it is stopped, the proxy
      # runs on and closes each connection, which keeps the socket up.
      after = [ "postgresql.target" ];
      serviceConfig = {
        ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd /run/postgresql/.s.PGSQL.${toString config.services.postgresql.settings.port}";
        DynamicUser = true;
        PrivateNetwork = true;
        CapabilityBoundingSet = "";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateDevices = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        ProtectSystem = "strict";
        RestrictAddressFamilies = [ "AF_UNIX" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" ];
      };
    };

    systemd.services.artex-setup = {
      description = "ARTEX setup: state, secrets, Docker networks and images";
      after = [ "docker.service" ] ++ lib.optional cfg.database.createLocally "postgresql.target";
      requires = [ "docker.service" ];
      # For the role's password, its start starts PostgreSQL, as a switch does anyway. Not
      # Requires=: a restart of PostgreSQL would restart this, and the containers with it.
      wants = lib.optional cfg.database.createLocally "postgresql.target";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = [
          (lib.getExe setup)
          (lib.getExe loadImages)
        ];
        # Loading the panel image, some GiB, the first time.
        TimeoutStartSec = "30min";
      };
    };

    # The runner never pulls, and a prune with --all removes the task images
    # while no task runs.
    systemd.services.artex-images = {
      description = "ARTEX images, loaded again after Docker's prune";
      after = [
        "docker.service"
        "docker-prune.service"
        "artex-setup.service"
      ];
      requires = [ "docker.service" ];
      wantedBy = [ "docker-prune.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe loadImages;
        TimeoutStartSec = "30min";
      };
    };

    systemd.services.artex-runner = lib.mkMerge [
      containerService
      {
        description = "ARTEX sandbox runner";
        after = [ "artex-tasks-firewall.service" ];
        requires = [ "artex-tasks-firewall.service" ];
        serviceConfig = {
          RuntimeDirectory = "artex-runner";
          SyslogIdentifier = "artex-runner";
          ExecStartPre = [
            (lib.getExe dropOldTaskNetworks)
            # A switch that changes Docker reloads the rule while Docker is stopped; the runner
            # starts again after Docker, and before any worker: the rule gets the networks here.
            (lib.getExe loadTasksFirewall)
            (lib.getExe runnerPrepare)
          ];
          ExecStart = start "runner" runnerArgs;
          ExecStartPost = lib.getExe runnerHealthy;
          ExecStop = "-${docker} stop ${runner}";
        };
      }
    ];

    systemd.services.artex-panel = lib.mkMerge [
      containerService
      {
        description = "ARTEX panel";
        after = [ "artex-runner.service" ] ++ lib.optional guarded "artex-egress-guard.service";
        wants = [ "artex-runner.service" ];
        serviceConfig = {
          RuntimeDirectory = "artex-panel";
          SyslogIdentifier = "artex-panel";
          ExecStartPre = lib.getExe panelPrepare;
          ExecStart = start "panel" panelArgs;
          ExecStop = "-${docker} stop ${panel}";
        };
      }
      (lib.mkIf cfg.database.createLocally {
        after = [ "artex-postgresql.socket" ];
        requires = [ "artex-postgresql.socket" ];
      })
    ];
  };
}
