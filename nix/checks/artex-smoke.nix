# Tests of services.artex: each option's effect, and a host whose stack boots on images that
# match upstream's Dockerfiles but for the differences listed here, with no secret in the Nix
# store or the journal.
{
  pkgs,
  flake,
  perSystem,
  ...
}:
let
  inherit (pkgs) lib;
  inherit (flake.lib) imageRef;
  inherit (perSystem.self)
    artex
    artex-egress-proxy-image
    artex-panel-image
    artex-runner-image
    artex-worker-image
    ;

  # Written into an environment file at run time: no build may contain it.
  marker = "artex-smoke-test-secret-4b1d9f27c08e";
  envFile = "/var/lib/artex-test/llm.env";

  evalWith =
    modules:
    (pkgs.nixos {
      imports = [ flake.nixosModules.artex ] ++ modules;
      boot.loader.grub.enable = false;
      fileSystems."/" = {
        device = "/dev/vda";
        fsType = "ext4";
      };
      system.stateVersion = lib.mkDefault lib.trivial.release;
      services.artex.enable = true;
    }).config;

  defaults = evalWith [ ];

  # Filter failing assertions first: some messages evaluate only when their assertion fails.
  refusalsOf =
    config:
    lib.filter (lib.hasPrefix "services.artex") (
      map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions)
    );
  refusals = modules: refusalsOf (evalWith modules);

  refused = modules: needle: lib.any (lib.hasInfix needle) (refusals modules);

  # Forcing an option's value runs its type's check.
  invalid =
    modules: option:
    !(builtins.tryEval (builtins.deepSeq (lib.getAttrFromPath option (evalWith modules)) true)).success;

  warned =
    address:
    lib.any (lib.hasPrefix "services.artex.bindAddress")
      (evalWith [ { services.artex.bindAddress = address; } ]).warnings;

  hasLicenses =
    image: licenses:
    lib.all (license: lib.licenses.containsLicenses [ license ] image.meta.license) licenses;

  inStore = "${pkgs.writeText "artex-secret" "secret"}";
  external.services.artex.database.createLocally = false;
  pool = {
    base = "10.200.0.0/16";
    size = 24;
  };
  fixedTagImage = pkgs.dockerTools.streamLayeredImage {
    name = "artex-test";
    tag = "fixed";
  };
  testSkills = pkgs.writeTextDir "artex-test/SKILL.md" "";

  # A value other than the default for each option, and its effect: on the configuration, or
  # on what each unit named runs, its scripts and the environment files they name.
  optionEffects = {
    bindAddress = {
      modules = [ { services.artex.bindAddress = "0.0.0.0"; } ];
      units.artex-panel.has = [ "--publish=0.0.0.0:8787:8787" ];
    };
    "bindAddress, IPv6" = {
      modules = [ { services.artex.bindAddress = "::1"; } ];
      units.artex-panel.has = [ "--publish=[::1]:8787:8787" ];
    };
    settings = {
      modules = [
        {
          services.artex.settings = {
            ARTEX_LLM_PROVIDER = "anthropic";
            ARTEX_SANDBOX = null;
          };
        }
      ];
      units.artex-panel = {
        has = [ "ARTEX_LLM_PROVIDER=anthropic" ];
        lacks = [ "ARTEX_SANDBOX=" ];
      };
    };
    environmentFiles = {
      modules = [ { services.artex.environmentFiles = [ "/run/secrets/artex.env" ]; } ];
      units.artex-panel.has = [ "/run/secrets/artex.env" ];
    };
    runnerTokenFile = {
      modules = [ { services.artex.runnerTokenFile = "/run/secrets/token"; } ];
      units = {
        artex-setup.lacks = [ "runner-token" ];
        artex-runner.has = [ "read_secret /run/secrets/token" ];
        artex-panel.has = [ "read_secret /run/secrets/token" ];
      };
    };
    "database.createLocally" = {
      modules = [ external ];
      eval = config: !config.services.postgresql.enable && !config.systemd.sockets ? artex-postgresql;
      units = {
        artex-setup.lacks = [ "ALTER ROLE" ];
        artex-panel.lacks = [
          "/run/artex-postgresql"
          "ARTEX_PG_DSN"
        ];
      };
    };
    "database.passwordFile" = {
      modules = [ { services.artex.database.passwordFile = "/run/secrets/password"; } ];
      units = {
        artex-setup = {
          has = [ "read_secret /run/secrets/password" ];
          lacks = [ "database-password" ];
        };
        artex-panel.has = [ "read_secret /run/secrets/password" ];
      };
    };
    "database.dsnFile" = {
      modules = [
        external
        { services.artex.database.dsnFile = "/run/secrets/dsn"; }
      ];
      units.artex-panel.has = [ "read_secret /run/secrets/dsn" ];
    };
    "network.bridgeName" = {
      modules = [ { services.artex.network.bridgeName = "br-test"; } ];
      units.artex-setup.has = [ "network artex_default false 172.31.250.0/24 172.31.250.1 br-test" ];
    };
    dockerAddressPools = {
      modules = [ { services.artex.dockerAddressPools = [ pool ]; } ];
      eval = config: config.virtualisation.docker.daemon.settings.default-address-pools == [ pool ];
    };
    "dockerAddressPools, past iptables' reverse-path filter" = {
      modules = [ { services.artex.dockerAddressPools = [ pool ]; } ];
      eval =
        config:
        lib.hasInfix "nixos-fw-rpfilter -i br-+ -s 10.200.0.0/16 -j RETURN" config.networking.firewall.extraCommands;
    };
    "dockerAddressPools, past nftables' reverse-path filter" = {
      modules = [
        {
          services.artex.dockerAddressPools = [ pool ];
          networking.nftables = {
            enable = true;
            flushRuleset = false;
          };
        }
      ];
      eval =
        config:
        lib.hasInfix ''iifname "br-*" ip saddr { 10.200.0.0/16 } accept'' config.networking.firewall.extraReversePathFilterRules;
    };
    "worker.extraPackages" = {
      modules = [
        (
          { pkgs, ... }:
          {
            services.artex.worker.extraPackages = with pkgs; [ hello ];
          }
        )
      ];
      eval =
        config:
        config.services.artex.images.worker.drvPath != defaults.services.artex.images.worker.drvPath;
    };
    "runner.settings" = {
      modules = [
        {
          services.artex.runner.settings = {
            ARTEX_WORKER_MEMORY_MIB = 4096;
            ARTEX_WORKER_EXTRA_BIND_ROOTS = "/srv/a, /srv/b";
            ARTEX_CAPTURE_UPSTREAM = null;
          };
        }
      ];
      units.artex-runner = {
        has = [
          "ARTEX_WORKER_MEMORY_MIB=4096"
          "--volume=/srv/a:/srv/a:ro"
          "--volume=/srv/b:/srv/b:ro"
        ];
        lacks = [ "ARTEX_CAPTURE_UPSTREAM=" ];
      };
    };
    images = {
      modules = [ { services.artex.images.egressProxy = fixedTagImage; } ];
      units = {
        artex-setup.has = [ "load egress-proxy artex-test fixed ${fixedTagImage}" ];
        artex-runner.has = [ "ARTEX_EGRESS_PROXY_IMAGE=artex-test:fixed" ];
      };
    };
    "images.panel" = {
      modules = [
        {
          services.artex.images.panel = fixedTagImage // {
            skills = testSkills;
          };
        }
      ];
      units.artex-setup.has = [
        "/bin/artex-skills-sync ${testSkills} /var/lib/artex/skills /var/lib/artex/skills-upstream"
      ];
    };
  };

  optionConfigs = lib.mapAttrs (_: effect: evalWith effect.modules) optionEffects;

  unitFiles =
    config: unit:
    let
      service = config.systemd.services.${unit}.serviceConfig;
    in
    lib.filter (lib.hasPrefix builtins.storeDir) (
      map toString (
        lib.concatMap (key: lib.toList (service.${key} or [ ])) [
          "ExecStartPre"
          "ExecStart"
          "ExecStartPost"
        ]
      )
    );

  optionEffectsCheck = pkgs.runCommand "artex-option-effects" { } ''
    failed=0
    # expect OPTION UNIT has|lacks TEXT FILE...: TEXT in the files, or in the environment
    # files they name.
    expect() {
      local option=$1 unit=$2 want=$3 text=$4 found=no file
      shift 4
      for file in "$@" $(grep -ohE '/nix/store/[0-9a-z]{32}-artex-[a-z-]+\.env' "$@" | sort -u); do
        if grep -qF -- "$text" "$file"; then
          found=yes
        fi
      done
      case $want-$found in
        has-yes | lacks-no) echo "ok   $option: $unit $want $text" ;;
        *) echo "FAIL $option: $unit $want $text" && failed=1 ;;
      esac
    }
    ${lib.concatStrings (
      lib.mapAttrsToList (
        option: effect:
        lib.concatStrings (
          lib.mapAttrsToList (
            unit: expected:
            lib.concatMapStrings
              (
                want:
                lib.concatMapStrings (text: ''
                  expect ${
                    lib.escapeShellArgs (
                      [
                        option
                        unit
                        want
                        text
                      ]
                      ++ unitFiles optionConfigs.${option} unit
                    )
                  }
                '') (expected.${want} or [ ])
              )
              [
                "has"
                "lacks"
              ]
          ) (effect.units or { })
        )
      ) optionEffects
    )}
    [ "$failed" = 0 ]
    mkdir $out
  '';

  evalChecks = {
    "the defaults are accepted" = refusals [ ] == [ ];
    "a bindAddress other than loopback warns that tasks can reach the panel" =
      lib.all warned [
        "0.0.0.0"
        "192.168.1.10"
      ]
      && !lib.any warned [
        "127.0.0.1"
        "::1"
      ];
    "the images' licenses count the CA bundle, and the runner's dash" =
      lib.all (image: hasLicenses image [ lib.licenses.mpl20 ]) [
        artex-egress-proxy-image
        artex-panel-image
        artex-runner-image
        artex-worker-image
      ]
      && hasLicenses artex-runner-image (
        with lib.licenses;
        [
          bsd3
          gpl2Plus
        ]
      );
    "secret files in the Nix store are refused" =
      lib.all
        (
          { modules, option }:
          invalid modules option
          && !invalid [ (lib.setAttrByPath option (lib.mkForce "/run/secrets/x")) ] option
        )
        [
          {
            modules = [ { services.artex.runnerTokenFile = inStore; } ];
            option = [
              "services"
              "artex"
              "runnerTokenFile"
            ];
          }
          {
            modules = [ { services.artex.database.passwordFile = inStore; } ];
            option = [
              "services"
              "artex"
              "database"
              "passwordFile"
            ];
          }
          {
            modules = [
              external
              { services.artex.database.dsnFile = inStore; }
            ];
            option = [
              "services"
              "artex"
              "database"
              "dsnFile"
            ];
          }
        ];
    "environment files in the Nix store are refused" =
      invalid
        [ { services.artex.environmentFiles = [ inStore ]; } ]
        [
          "services"
          "artex"
          "environmentFiles"
        ];
    "an external database's DSN with the local database is refused" = refused [
      { services.artex.database.dsnFile = "/run/secrets/dsn"; }
    ] "createLocally = false";
    "an external database with the DSN in a file is accepted" =
      refusals [
        external
        { services.artex.database.dsnFile = "/run/secrets/dsn"; }
      ] == [ ];
    "the local role's password without the local database is refused" = refused [
      external
      { services.artex.database.passwordFile = "/run/secrets/password"; }
    ] "passwordFile";
    "settings that the module sets are refused" =
      refused [ { services.artex.settings.ARTEX_RUNNER_TOKEN = "x"; } ] "ARTEX_RUNNER_TOKEN"
      && refused [ { services.artex.settings.ARTEX_PG_DSN = "x"; } ] "ARTEX_PG_DSN"
      && refused [ { services.artex.runner.settings.ARTEX_WORKER_IMAGE = "x"; } ] "ARTEX_WORKER_IMAGE";
    "address pools over the panel's network are refused" = refused [
      {
        services.artex.dockerAddressPools = [
          {
            base = "172.16.0.0/12";
            size = 24;
          }
        ];
      }
    ] "overlap";
    "a bridge name longer than Linux allows is refused" =
      invalid
        [ { services.artex.network.bridgeName = "br-artex-1234567"; } ]
        [
          "services"
          "artex"
          "network"
          "bridgeName"
        ];
    "address pools that another module adds, or docker0's address, over the stack's networks are refused" =
      refused [
        {
          virtualisation.docker.daemon.settings.default-address-pools = [
            {
              base = "172.31.0.0/16";
              size = 24;
            }
          ];
        }
      ] "overlap"
      && refused [ { virtualisation.docker.daemon.settings.bip = "172.24.0.1/24"; } ] "overlap";
    "empty address pools are refused" = refused [
      { services.artex.dockerAddressPools = [ ]; }
    ] "empty";
    "an ARTEX_TASK_DNS in the address pools is refused, and one outside them accepted" =
      refused [ { services.artex.runner.settings.ARTEX_TASK_DNS = "9.9.9.9, 172.24.0.1"; } ] "172.24.0.1"
      &&
        refusals [
          { services.artex.runner.settings.ARTEX_TASK_DNS = "172.31.252.1 2001:db8::53 172.024.0.1"; }
        ] == [ ];
    "address pools that are not IPv4, or Docker's networks on IPv6, are refused; docker0 on IPv6 is accepted" =
      refused [
        {
          virtualisation.docker.daemon.settings.default-address-pools = [
            {
              base = "fd00:a7e::/48";
              size = 64;
            }
          ];
        }
      ] "fd00:a7e::/48"
      && refused [
        {
          virtualisation.docker.daemon.settings.default-network-opts.bridge."com.docker.network.enable_ipv6" =
            "true";
        }
      ] "enable_ipv6"
      &&
        refusals [
          {
            virtualisation.docker.daemon.settings = {
              ipv6 = true;
              fixed-cidr-v6 = "fd00:a7e:1::/64";
            };
          }
        ] == [ ];
    "an address pool with a leading zero is refused" =
      invalid
        [
          {
            services.artex.dockerAddressPools = [
              {
                base = "172.024.0.0/14";
                size = 24;
              }
            ];
          }
        ]
        [
          "services"
          "artex"
          "dockerAddressPools"
        ];
    "an nftables firewall that flushes the whole rule set is refused" = refused [
      {
        networking.nftables = {
          enable = true;
          flushRuleset = true;
        };
      }
    ] "flushRuleset";
    # Forcing the value runs the type's check, and no more of the derivation.
    "images that are not streams are refused" =
      !(builtins.tryEval (
        builtins.seq
          (evalWith [
            { services.artex.images.worker = pkgs.dockerTools.buildLayeredImage { name = "artex-test"; }; }
          ]).services.artex.images.worker
          true
      )).success;
    "a panel image without its skills is refused" = refused [
      { services.artex.images.panel = fixedTagImage; }
    ] "passthru.skills";
  }
  // lib.concatMapAttrs (
    option: effect:
    {
      "option ${option}: the value is accepted" = refusalsOf optionConfigs.${option} == [ ];
    }
    // lib.optionalAttrs (effect ? eval) {
      "option ${option}: its effect on the configuration" = effect.eval optionConfigs.${option};
    }
  ) optionEffects;

  # The skills rule's whole table: each of the three digests is none (-) or one of a, b and c,
  # and rows that only rename the letters are left out.
  skillsRule = pkgs.runCommand "artex-skills-rule" { } ''
    failed=0
    while read -r installed base image want; do
      got=$(${lib.getExe (flake.lib.skillsDecide pkgs)} "$installed" "$base" "$image")
      if [ "$got" = "$want" ]; then
        echo "ok   $installed $base $image: $want"
      else
        echo "FAIL $installed $base $image: $got, not $want"
        failed=1
      fi
    done < ${pkgs.writeText "artex-skills-table" ''
      - - - own
      - - a follow
      - a - release
      - a a deleted
      - a b deleted
      a - - own
      a - a follow
      a - b report
      a a - drop
      a b - release
      a a a follow
      a a b follow
      a b a follow
      a b b keep
      a b c report
    ''}
    [ "$failed" = 0 ]
    mkdir $out
  '';

  # The sync stops at a rule that fails or gives a word it does not know, rather than skip
  # the skill.
  skillsSyncStops =
    let
      sync =
        rule:
        lib.getExe (
          flake.lib.skillsSync pkgs (
            pkgs.writeShellApplication {
              name = "artex-skills-decide";
              text = rule;
            }
          )
        );
    in
    pkgs.runCommand "artex-skills-sync-stops" { } ''
      mkdir -p image/a skills base
      # With a rule it knows, it copies the skill.
      ${sync "echo follow"} "$PWD/image" "$PWD/skills" "$PWD/base"
      test -d skills/a && test -d base/a
      ${lib.concatMapStrings
        (rule: ''
          if ${sync rule} "$PWD/image" "$PWD/skills" "$PWD/base"; then
            echo "FAIL the sync went on after a rule that ran '${rule}'"
            exit 1
          fi
          echo "ok   the sync stopped after a rule that ran '${rule}'"
        '')
        [
          "echo bogus"
          "exit 3"
        ]
      }
      mkdir $out
    '';

  failedEvalChecks = lib.attrNames (lib.filterAttrs (_: passed: !passed) evalChecks);

  upstreamImagesScript = pkgs.writeText "upstream-images.py" ''
    """Each image's configuration as upstream's Dockerfiles build it and docker shows it:
    the last stage's instructions over its base image's configuration."""

    import json
    import re
    import shlex
    import sys

    # The base images' configuration. None: a value about the base's own build, not compared.
    BASES = {
        "debian:bookworm-slim": {
            "Env": {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"},
            "Cmd": ["bash"],
        },
        "python:3.12-slim-bookworm": {
            "Env": {
                "PATH": "/usr/local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "LANG": "C.UTF-8",
                "GPG_KEY": None,
                "PYTHON_VERSION": None,
                "PYTHON_SHA256": None,
            },
            "Cmd": ["python3"],
        },
    }

    OPTIONS = {
        "-u": "uid",
        "--uid": "uid",
        "-g": "gid",
        "--gid": "gid",
        "-d": "home",
        "--home-dir": "home",
        "-s": "shell",
        "--shell": "shell",
    }


    def last_stage(path):
        instructions, current = [], ""
        with open(path) as dockerfile:
            for line in dockerfile:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                if line.endswith("\\"):
                    current += line[:-1] + " "
                    continue
                instructions.append(current + line)
                current = ""
        start = max(i for i, line in enumerate(instructions) if line.split()[0].upper() == "FROM")
        return instructions[start:]


    def substitute(value, scope):
        return re.sub(r"\$\{(\w+)\}|\$(\w+)", lambda m: scope.get(m.group(1) or m.group(2)) or "", value)


    def accounts(command):
        """The passwd and group lines of a RUN's useradd and groupadd calls."""
        passwd, group = [], []
        words = shlex.split(command)
        for i, word in enumerate(words):
            if word not in ("useradd", "groupadd"):
                continue
            options, rest, name = {}, iter(words[i + 1:]), None
            for arg in rest:
                if arg in OPTIONS:
                    options[OPTIONS[arg]] = next(rest)
                elif not arg.startswith("-"):
                    name = arg.rstrip(";")
                    break
            if name is None:
                sys.exit(f"{word} without a name: {command}")
            if word == "groupadd":
                group.append(f"{name}:x:{options['gid']}:")
            else:
                home = options.get("home", "/home/" + name)
                shell = options.get("shell", "/bin/sh")
                passwd.append(f"{name}:x:{options['uid']}:{options['gid']}::{home}:{shell}")
        return passwd, group


    def image(path, build_args):
        stage = last_stage(path)
        base = [word for word in stage[0].split()[1:] if not word.startswith("--")][0].split("@")[0]
        config = {
            "User": "",
            "WorkingDir": "",
            "Entrypoint": None,
            "Cmd": BASES[base]["Cmd"],
            "Env": dict(BASES[base]["Env"]),
            "ExposedPorts": [],
            "Volumes": [],
            "Labels": {},
        }
        args, cmd_set, passwd, group = {}, False, [], []
        for instruction in stage[1:]:
            keyword, _, rest = instruction.partition(" ")
            keyword, rest = keyword.upper(), rest.strip()
            scope = {**args, **{k: v for k, v in config["Env"].items() if v is not None}}
            if keyword == "ARG":
                name, _, default = rest.partition("=")
                args[name] = build_args.get(name, default)
            elif keyword in ("ENV", "LABEL"):
                for pair in shlex.split(rest):
                    name, _, value = pair.partition("=")
                    config["Env" if keyword == "ENV" else "Labels"][name] = substitute(value, scope)
            elif keyword == "USER":
                config["User"] = rest
            elif keyword == "WORKDIR":
                config["WorkingDir"] = rest
            elif keyword == "EXPOSE":
                config["ExposedPorts"] += [p if "/" in p else p + "/tcp" for p in rest.split()]
            elif keyword == "VOLUME":
                config["Volumes"] += json.loads(rest)
            elif keyword == "ENTRYPOINT":
                config["Entrypoint"] = json.loads(rest)
                # As docker build does: an entrypoint drops the base's command.
                if not cmd_set:
                    config["Cmd"] = None
            elif keyword == "CMD":
                config["Cmd"], cmd_set = json.loads(rest), True
            elif keyword == "RUN":
                if re.search(r"\b(useradd|groupadd)\b", rest):
                    users, groups = accounts(rest)
                    passwd += users
                    group += groups
            elif keyword not in ("COPY", "ADD"):
                sys.exit(f"{path}: {keyword} is not handled")
        return {"config": config, "passwd": passwd, "group": group}


    source, build_args = sys.argv[1], json.loads(sys.argv[2])
    images = {}
    for pair in sys.argv[3:]:
        name, _, dockerfile = pair.partition("=")
        images[name] = image(f"{source}/{dockerfile}", build_args)
    json.dump(images, sys.stdout, indent=2, sort_keys=True)
  '';

  upstreamImages = pkgs.runCommand "artex-upstream-images" { } ''
    mkdir $out
    ${lib.getExe pkgs.python3} -I ${upstreamImagesScript} ${artex.src} \
      "{\"ARTEX_VERSION\": \"${artex.version}\", \"ARTEX_REVISION\": \"$(< ${artex.src}/COMMIT)\"}" \
      artex=Dockerfile artex-runner=Dockerfile.runner artex-worker=Dockerfile.worker \
      artex-egress-proxy=Dockerfile.egress-proxy > $out/images.json
  '';

  # The commit is known only once the source is fetched: the label would need IFD.
  revisionLabel = "Labels org.opencontainers.image.revision";

  # Where each image differs from upstream's: the test fails on any other difference.
  differences = {
    artex = [
      # nuclei finds no templates through a link, so the variable names the store path
      # that /opt/nuclei-templates links to.
      "Env NUCLEI_TEMPLATES_DIR"
      # The python base image's description of its own CPython build.
      "Env GPG_KEY"
      "Env PYTHON_VERSION"
      "Env PYTHON_SHA256"
      revisionLabel
    ];
    artex-runner = [ revisionLabel ];
    artex-worker = [ revisionLabel ];
    artex-egress-proxy = [ revisionLabel ];
  };

  test = pkgs.testers.runNixOSTest {
    name = "artex-smoke";

    nodes.machine = {
      imports = [ flake.nixosModules.artex ];

      virtualisation = {
        memorySize = 4096;
        cores = 2;
        # The panel image is 4.2 GiB, stored twice by Docker's containerd image store.
        diskSize = 20480;
      };

      services.artex = {
        enable = true;
        environmentFiles = [ envFile ];
      };

      # Each logs a statement's text on its own.
      services.postgresql.settings = {
        log_statement = "all";
        log_min_duration_statement = 0;
        log_min_duration_sample = 0;
        log_transaction_sample_rate = 1;
      };

      # For the test to start docker-prune: without autoPrune.enable, it has no timer.
      virtualisation.docker.autoPrune.flags = [ "--all" ];

      environment.systemPackages = with pkgs; [ jq ];
    };

    testScript =
      { nodes, ... }:
      let
        inherit (nodes.machine.services.artex) images;
        refs = lib.mapAttrs (_: imageRef) {
          artex = images.panel;
          artex-runner = images.runner;
          artex-worker = images.worker;
          artex-egress-proxy = images.egressProxy;
        };
      in
      ''
        import json

        MARKER = "${marker}"
        ENV_FILE = "${envFile}"
        IMAGE_SKILLS = "${images.panel.skills}"
        UPSTREAM = json.load(open("${upstreamImages}/images.json"))
        DIFFERENCES = json.loads('${builtins.toJSON differences}')
        REFS = json.loads('${builtins.toJSON refs}')
        ABSENT = "(absent)"


        def docker_json(command):
            return json.loads(machine.succeed(command))


        def config_differences(upstream, config):
            """Each field of an image's configuration that differs from upstream's: (upstream, here)."""
            env = dict(entry.split("=", 1) for entry in config.get("Env") or [])
            labels = config.get("Labels") or {}
            triples = [
                *[(field, upstream[field], config.get(field) or "") for field in ["User", "WorkingDir"]],
                *[(field, upstream[field], config.get(field)) for field in ["Entrypoint", "Cmd"]],
                *[(field, sorted(upstream[field]), sorted(config.get(field) or {})) for field in ["ExposedPorts", "Volumes"]],
                # None upstream: a value of the base image's own build, compared only for its absence.
                *[
                    (f"Env {name}", upstream["Env"].get(name, ABSENT), env.get(name, ABSENT))
                    for name in sorted(set(env) | set(upstream["Env"]))
                    if not (upstream["Env"].get(name, ABSENT) is None and name in env)
                ],
                *[
                    (f"Labels {name}", upstream["Labels"].get(name, ABSENT), labels.get(name, ABSENT))
                    for name in sorted(set(labels) | set(upstream["Labels"]))
                ],
            ]
            return {key: (want, have) for key, want, have in triples if want != have}


        def image_accounts(ref):
            """The passwd and group lines of an image."""
            machine.succeed(f"docker create --name accounts {ref}")
            accounts = {table: machine.succeed(f"docker cp accounts:/etc/{table} - | tar -xO").splitlines() for table in ["passwd", "group"]}
            machine.succeed("docker rm -v accounts")
            return accounts


        def account_differences(upstream, accounts):
            """The users and groups upstream's Dockerfile adds that the image lacks."""
            return {
                f"{table} {line.split(':')[0]}": (line, ABSENT)
                for table in ["passwd", "group"]
                for line in upstream[table]
                if line not in accounts[table]
            }


        machine.start()
        machine.wait_for_unit("artex-setup.service", timeout=1800)

        with subtest("a missing environment file keeps the panel from starting"):
            machine.wait_until_succeeds(f"journalctl -u artex-panel -o cat | grep -F '{ENV_FILE}: No such file' > /dev/null", timeout=120)
            machine.fail("docker container inspect artex")
            machine.succeed(
                "install -d -m 0700 /var/lib/artex-test",
                f"(umask 077 && echo 'ANTHROPIC_API_KEY={MARKER}' > {ENV_FILE})",
            )

        machine.wait_for_unit("artex-runner.service")
        machine.wait_for_unit("artex-panel.service")

        with subtest("the panel answers on 8787"):
            machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8787/api/health | jq -e .ok", timeout=300)

        with subtest("the panel is connected to the database"):
            machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8787/api/ready | jq -e .ready", timeout=120)

        with subtest("the runner is healthy, and the panel reaches it with the token"):
            assert machine.succeed("docker inspect -f '{{.State.Health.Status}}' artex-runner").strip() == "healthy"
            machine.wait_until_succeeds("docker logs artex 2>&1 | grep 'connected to artex-runner' > /dev/null", timeout=60)

        with subtest("the runner's healthcheck keeps the token out of every command line"):
            # 30 s: six healthchecks, each a few milliseconds of curl. grep's status says nothing here:
            # 1 with no match, which would stop the driver's set -e shell, and 2 when a process exits
            # under it, match or not. Its output decides; the token is masked.
            found = machine.succeed(
                "end=$((SECONDS + 30)); while [ $SECONDS -lt $end ]; do"
                " grep -asHF -f /var/lib/artex/secrets/runner-token /proc/[0-9]*/cmdline > /tmp/found || true; [ -s /tmp/found ] && break;"
                " done; tr '\\0' ' ' < /tmp/found | sed \"s/$(cat /var/lib/artex/secrets/runner-token)/<token>/g\""
            )
            assert found == "", f"the token is in a command line:\n{found}"

        with subtest("the panel's isolation self-test passed"):
            machine.succeed("docker logs artex 2>&1 | grep 'self-test passed' > /dev/null")

        with subtest("in the panel, a rename from data/tasks to elsewhere in data, as a task's archive makes, succeeds"):
            machine.succeed(
                "docker exec artex python3 -I -c \""
                "import os; os.makedirs('/app/data/tasks/rename-probe'); "
                "os.rename('/app/data/tasks/rename-probe', '/app/data/rename-probe'); "
                "os.rename('/app/data/rename-probe', '/app/data/tasks/rename-probe'); "
                "os.rmdir('/app/data/tasks/rename-probe')\""
            )

        with subtest("the containers and networks are compose's"):
            panel = docker_json("docker inspect --format '{{json .}}' artex")
            runner = docker_json("docker inspect --format '{{json .}}' artex-runner")
            assert sorted(panel["NetworkSettings"]["Networks"]) == ["artex_default", "artex_runner-net", "capture-net"], panel["NetworkSettings"]["Networks"]
            assert sorted(runner["NetworkSettings"]["Networks"]) == ["artex_runner-net"], runner["NetworkSettings"]["Networks"]
            for field, names in [("CapDrop", ["ALL"]), ("CapAdd", ["CHOWN"])]:
                have = [name.removeprefix("CAP_") for name in runner["HostConfig"][field] or []]
                assert have == names, f"{field}: {have}"
            for container in [panel, runner]:
                assert "no-new-privileges=true" in container["HostConfig"]["SecurityOpt"], container["HostConfig"]["SecurityOpt"]
                log = container["HostConfig"]["LogConfig"]
                assert log == {"Type": "json-file", "Config": {"max-file": "3", "max-size": "10m"}}, log
            ports = {port: [(b["HostIp"], b["HostPort"]) for b in bindings] for port, bindings in panel["HostConfig"]["PortBindings"].items()}
            assert ports == {"8787/tcp": [("127.0.0.1", "8787")], "8788/tcp": [("127.0.0.1", "8788")]}, ports
            network = docker_json("docker network inspect --format '{{json .}}' artex_default")
            ipam = network["IPAM"]["Config"][0]
            assert (ipam["Subnet"], ipam["Gateway"]) == ("172.31.250.0/24", "172.31.250.1"), network["IPAM"]
            assert network["Options"]["com.docker.network.bridge.name"] == "br-artex", network["Options"]
            machine.succeed("ip -4 addr show br-artex | grep -F 172.31.250.1/24 > /dev/null")
            # Fixed, outside the address pools, which only the task networks take from.
            for name, internal, subnet in [
                ("artex_runner-net", True, "172.31.251.0/24"),
                ("egress-net", False, "172.31.252.0/24"),
                ("capture-net", True, "172.31.253.0/24"),
            ]:
                network = docker_json(f"docker network inspect --format '{{{{json .}}}}' {name}")
                assert network["Internal"] == internal, f"{name}: internal {network['Internal']}"
                assert network["IPAM"]["Config"][0]["Subnet"] == subnet, network["IPAM"]
            machine.succeed("ip -4 addr show docker0 | grep -F 172.17.0.1/16 > /dev/null")
            # The panel has data as one mount, with egress-audit read-only; the runner, binds of
            # data's tasks and egress-audit that the panel cannot reach. Both have the skills, which
            # the runner passes on to the workers, and only the panel has the keys.
            mounts = {
                name: {m["Destination"]: (m["Source"], m["RW"]) for m in container["Mounts"] if m["Destination"].startswith("/app/")}
                for name, container in [("panel", panel), ("runner", runner)]
            }
            assert mounts == {
                "panel": {
                    "/app/data": ("/var/lib/artex/data", True),
                    "/app/data/egress-audit": ("/var/lib/artex/data/egress-audit", False),
                    "/app/keys": ("/var/lib/artex/keys", True),
                    "/app/skills": ("/var/lib/artex/skills", True),
                },
                "runner": {
                    "/app/data/tasks": ("/var/lib/artex/runner/tasks", True),
                    "/app/data/egress-audit": ("/var/lib/artex/runner/egress-audit", True),
                    "/app/skills": ("/var/lib/artex/skills", False),
                },
            }, mounts
            for name in ["tasks", "egress-audit"]:
                machine.succeed(f"[ $(stat -c %d:%i /var/lib/artex/data/{name}) = $(stat -c %d:%i /var/lib/artex/runner/{name}) ]")

        # Where a task's egress proxy sends its requests while capture is on; only the panel holds the token.
        with subtest("on capture-net, artex:8788 is the panel's recording proxy, which refuses a capture marker without its token"):
            code = machine.succeed(
                f"docker run --rm --pull=never --network capture-net --entrypoint curl {REFS['artex-runner']}"
                " -s -o /dev/null -w '%{http_code}' --max-time 10 -x http://artex:8788 -U artex-capture:3129:not-the-token http://capture.test/"
            )
            assert code == "407", f"artex:8788 from capture-net: HTTP {code}"

        with subtest("the panel's database socket takes only the artex role, with its password"):
            password = machine.succeed("cat /var/lib/artex/secrets/database-password")
            rc, out = machine.execute("psql -h /run/artex-postgresql -U postgres -d postgres -c 'select 1' 2>&1")
            assert rc != 0 and 'Peer authentication failed for user "postgres"' in out, out
            rc, out = machine.execute("PGPASSWORD=wrong psql -h /run/artex-postgresql -U artex -d artex -c 'select 1' 2>&1")
            assert rc != 0 and 'password authentication failed for user "artex"' in out, out
            machine.succeed(f"PGPASSWORD={password} psql -h /run/artex-postgresql -U artex -d artex -Atc 'select 1' | grep -x 1 > /dev/null")
            machine.succeed("stat -c '%a %U' /run/artex-postgresql/.s.PGSQL.5432 | grep -x '600 root' > /dev/null")

        with subtest("the database password stays out of the journal, while PostgreSQL logs every statement"):
            machine.succeed("journalctl -u postgresql -o cat | grep -F 'duration:' > /dev/null")
            machine.fail(f"journalctl -o cat | grep -F -- '{password}'")

        with subtest("a restart of PostgreSQL, which removes its socket directory, keeps the panel running and connected"):
            started = "docker inspect -f '{{.State.StartedAt}}' artex artex-runner"
            before = machine.succeed(started)
            machine.succeed("systemctl restart postgresql")
            machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8787/api/ready | jq -e .ready", timeout=120)
            assert machine.succeed(started) == before, "a restart of PostgreSQL restarted the containers"

        # As for a backup of its data directory: stopped, then started within a second or two.
        with subtest("a connection to the database socket leaves PostgreSQL stopped by hand, and the socket passes connections once it starts"):
            psql = f"PGPASSWORD={password} timeout 10 psql -h /run/artex-postgresql -U artex -d artex -Atc 'select 1'"
            machine.succeed("systemctl stop postgresql.service")
            machine.fail(psql)
            machine.fail("systemctl is-active postgresql.service")
            # Then a connection right after the start, as the panel's retries make.
            machine.succeed("systemctl start postgresql.service")
            machine.execute(psql)
            # Past the panel's 1 s cache of its readiness (server/ready.go).
            machine.succeed("sleep 3")
            print(machine.execute("systemctl is-active artex-postgresql.socket artex-postgresql.service")[1])
            machine.succeed("systemctl is-active artex-postgresql.socket", f"{psql} | grep -x 1")
            machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8787/api/ready | jq -e .ready", timeout=30)
            assert machine.succeed(started) == before, "PostgreSQL's stop restarted the containers"

        with subtest("the secrets reach the containers, and stay out of the store"):
            for path, mode in [
                ("/var/lib/artex/secrets", "700"),
                ("/var/lib/artex/secrets/runner-token", "600"),
                ("/var/lib/artex/secrets/database-password", "600"),
                ("/run/artex-panel", "700"),
                ("/run/artex-runner", "700"),
            ]:
                machine.succeed(f"stat -c '%a %U' {path} | grep -x '{mode} root' > /dev/null")
            env = docker_json("docker inspect --format '{{json .Config.Env}}' artex")
            assert f"ANTHROPIC_API_KEY={MARKER}" in env, "the environment file did not reach the panel"
            token = machine.succeed("cat /var/lib/artex/secrets/runner-token")
            assert f"ARTEX_RUNNER_TOKEN={token}" in env, "the token did not reach the panel"
            # What this machine added to the Nix store is in the store's writable layer.
            machine.succeed("test -d /nix/.rw-store")
            for secret in [MARKER, token, password]:
                machine.fail(f"grep -rqF -- '{secret}' /nix/.rw-store")

        with subtest("the images match upstream's Dockerfiles, but for the differences listed"):
            for name, ref in REFS.items():
                config = docker_json(f"docker image inspect --format '{{{{json .Config}}}}' {ref}")
                found = {
                    **config_differences(UPSTREAM[name]["config"], config),
                    **account_differences(UPSTREAM[name], image_accounts(ref)),
                }
                for key, (want, have) in sorted(found.items()):
                    print(f"{name}: {key}: upstream {want!r}, here {have!r}")
                assert sorted(found) == sorted(DIFFERENCES[name]), f"{name}: differences {sorted(found)}, listed {sorted(DIFFERENCES[name])}"

        with subtest("artex-images loads an image again when its tag names another, and keeps tags it did not load"):
            egress = REFS["artex-egress-proxy"]
            layers = f"docker image inspect -f '{{{{json .RootFS.Layers}}}}' {egress}"
            want = machine.succeed(layers)
            machine.succeed(
                f"docker tag {REFS['artex-runner']} {egress}",
                f"docker tag {REFS['artex-runner']} artex-egress-proxy:local",
                "systemctl start artex-images",
            )
            assert machine.succeed(layers) == want, f"{egress} is not the egress proxy's image"
            machine.succeed("docker image inspect artex-egress-proxy:local > /dev/null")

        with subtest("after Docker's prune, artex-images loads the task images again"):
            worker = REFS["artex-worker"]
            machine.succeed("systemctl start docker-prune.service")
            # artex-images loads an image only when it is missing or stale.
            machine.wait_until_succeeds(f"journalctl -u artex-images -o cat | grep -F 'Loaded image: {worker}' > /dev/null", timeout=180)
            machine.wait_until_succeeds(f"docker image inspect {worker} {REFS['artex-egress-proxy']} > /dev/null", timeout=60)

        with subtest("artex-setup follows the panel image's skills, but for those edited or deleted here"):
            skills, base = "/var/lib/artex/skills", "/var/lib/artex/skills-upstream"
            stale, edited, deleted = machine.succeed(f"ls {IMAGE_SKILLS}").split()[:3]
            machine.succeed(
                # An older image's version of a skill, and a skill the image dropped since.
                f"echo old >> {skills}/{stale}/SKILL.md",
                f"echo old >> {base}/{stale}/SKILL.md",
                f"cp -r {skills}/{stale} {skills}/dropped",
                f"cp -r {skills}/{stale} {base}/dropped",
                # Changed here: a skill edited while the image's changed, one deleted, one created.
                f"echo mine >> {skills}/{edited}/SKILL.md",
                f"echo old >> {base}/{edited}/SKILL.md",
                f"rm -r {skills}/{deleted}",
                f"mkdir {skills}/own",
                "systemctl restart artex-setup",
            )
            machine.succeed(f"diff -r {IMAGE_SKILLS}/{stale} {skills}/{stale}", f"diff -r {IMAGE_SKILLS}/{stale} {base}/{stale}")
            machine.succeed(f"tail -n 1 {skills}/{edited}/SKILL.md | grep -x mine")
            machine.succeed(f"journalctl -u artex-setup -o cat | grep -F 'skills/{edited} is kept as edited here' > /dev/null")
            machine.fail(f"test -e {skills}/{deleted}")
            machine.fail(f"test -e {skills}/dropped || test -e {base}/dropped")
            machine.succeed(f"test -d {skills}/own")
            # The networks it found are the ones it makes.
            machine.fail("journalctl -u artex-setup -o cat | grep -F 'recreating it'")

        machine.succeed("df -h /var/lib/docker >&2", "docker system df >&2")
      '';
  };

  # The test writes the marker at run time; were it in the store, a build would have put it there.
  noSecretInStore =
    pkgs.runCommand "artex-no-secret-in-store"
      {
        closure = pkgs.closureInfo { rootPaths = [ test.nodes.machine.system.build.toplevel ]; };
      }
      ''
        xargs grep -rlsF -- ${lib.escapeShellArg marker} < $closure/store-paths > found || true
        if [ -s found ]; then
          echo "the test secret is in the system closure:" >&2
          cat found >&2
          exit 1
        fi
        mkdir $out
      '';
in
assert lib.assertMsg (
  failedEvalChecks == [ ]
) "artex evaluation checks failed: ${lib.concatStringsSep "; " failedEvalChecks}";
test.overrideTestDerivation (old: {
  # Built first, so that the test fails when they do. Their outputs are directories: stdenv
  # sources an input that is a file.
  nativeBuildInputs = old.nativeBuildInputs ++ [
    noSecretInStore
    optionEffectsCheck
    skillsRule
    skillsSyncStops
  ];
})
