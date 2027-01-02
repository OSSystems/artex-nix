# Helpers for this flake's packages and checks, exposed as flake.lib; not a stable interface.
{ ... }:
let
  programsOf =
    pkgs: name: pkg: programs:
    pkgs.runCommand "${name}-${pkg.version}"
      {
        pname = name;
        inherit (pkg) version;
        meta = {
          inherit (pkg.meta) description license platforms;
        }
        // pkgs.lib.optionalAttrs (pkgs.lib.length programs == 1) {
          mainProgram = pkgs.lib.head programs;
        };
      }
      ''
        mkdir -p $out/bin
        for program in ${pkgs.lib.escapeShellArgs programs}; do
          test -x ${pkgs.lib.getBin pkg}/bin/$program
          ln -s ${pkgs.lib.getBin pkg}/bin/$program $out/bin/$program
        done
      '';

  # Links in /bin, such as Debian's /bin/sh to dash; above the toolsets' bash, which has a
  # bin/sh too.
  debianAlternatives =
    pkgs: links:
    pkgs.lib.meta.setPrio (-20) (
      pkgs.runCommand "debian-alternatives" { } ''
        mkdir -p $out/bin
        ${pkgs.lib.concatStrings (
          pkgs.lib.mapAttrsToList (name: target: "ln -s ${target} $out/bin/${name}\n") links
        )}
      ''
    );
in
{
  inherit debianAlternatives;

  imageRef = image: "${image.imageName}:${image.imageTag}";

  # services.artex's skills rule, pure: what to do with a skill, from the digests of its copy
  # in skills, of the version that copy came from in skills-upstream, and of the panel
  # image's; - for none.
  skillsDecide =
    pkgs:
    pkgs.writeShellApplication {
      name = "artex-skills-decide";
      text = ''
        installed=$1 base=$2 image=$3
        if [ "$image" = - ]; then
          if [ "$base" = - ]; then
            echo own
          elif [ "$installed" = "$base" ]; then
            echo drop
          else
            echo release
          fi
        elif [ "$installed" = - ]; then
          if [ "$base" = - ]; then echo follow; else echo deleted; fi
        elif [ "$installed" = "$base" ] || [ "$installed" = "$image" ]; then
          echo follow
        elif [ "$base" = "$image" ]; then
          echo keep
        else
          echo report
        fi
      '';
    };

  # artex-skills-sync IMAGE SKILLS BASE: applies decide's rule to each skill of IMAGE, the
  # panel image's, and of BASE, which keeps the version each skill of SKILLS came from. It
  # follows no link, as the panel writes in SKILLS.
  skillsSync =
    pkgs: decide:
    pkgs.writeShellApplication {
      name = "artex-skills-sync";
      runtimeInputs = with pkgs; [
        coreutils
        gnutar
      ];
      text = ''
        image_root=$1 skills=$2 base_root=$3
        temp=$(dirname -- "$skills")/.copy
        digest() {
          if [ -e "$1" ] || [ -L "$1" ]; then
            tar --create --file=- --directory="''${1%/*}" --sort=name --format=gnu --hard-dereference \
              --mtime=@0 --owner=0 --group=0 --numeric-owner --mode=a+rwX -- "''${1##*/}" |
              sha256sum | cut -d ' ' -f 1
          else
            echo -
          fi
        }
        copy() {
          rm -rf -- "$temp"
          cp -r -- "$1" "$temp"
          chmod -R u+w -- "$temp"
          rm -rf -- "$2"
          # -T: should $2 be back as a link, or a directory with entries, this fails rather
          # than move into it.
          mv -T -- "$temp" "$2"
        }
        shopt -s nullglob
        declare -A names=()
        for dir in "$image_root"/*/ "$base_root"/*/; do
          dir=''${dir%/}
          names[''${dir##*/}]=1
        done
        for name in "''${!names[@]}"; do
          installed=$skills/$name base=$base_root/$name image=$image_root/$name
          i=$(digest "$installed")
          b=$(digest "$base")
          u=$(digest "$image")
          action=$(${pkgs.lib.getExe decide} "$i" "$b" "$u")
          case $action in
            own | keep | deleted) ;;
            follow)
              [ "$i" = "$u" ] || copy "$image" "$installed"
              [ "$b" = "$u" ] || copy "$image" "$base"
              ;;
            report) echo "skills/$name is kept as edited here; the panel image's is $image" ;;
            drop) rm -rf -- "$installed" "$base" ;;
            release) rm -rf -- "$base" ;;
            *)
              echo "skills/$name: the rule gave '$action'" >&2
              exit 1
              ;;
          esac
        done
      '';
    };

  # Debian packages of the upstream images that ship part of a nixpkgs package: the programs
  # each puts on PATH in bookworm (packages.debian.org file list), less those nixpkgs lacks.
  debianSubsets =
    pkgs: with pkgs; {
      inetutils-telnet = programsOf pkgs "inetutils-telnet" inetutils [ "telnet" ];
      iputils-ping = programsOf pkgs "iputils-ping" iputils [ "ping" ];
      net-tools = programsOf pkgs "net-tools" nettools [
        "arp"
        "ifconfig"
        "mii-tool"
        "nameif"
        "netstat"
        "plipconfig"
        "rarp"
        "route"
        "slattach"
      ];
      nfs-common = programsOf pkgs "nfs-common" nfs-utils [
        "mount.nfs"
        "mount.nfs4"
        "mountstats"
        "nfsconf"
        "nfsidmap"
        "nfsiostat"
        "nfsstat"
        "rpc.gssd"
        "rpc.idmapd"
        "rpc.statd"
        "rpc.svcgssd"
        "rpcctl"
        "rpcdebug"
        "showmount"
        "sm-notify"
        "start-statd"
        "umount.nfs"
        "umount.nfs4"
      ];
      nmap = programsOf pkgs "nmap" nmap [
        "nmap"
        "nping"
      ];
      openssh-client = programsOf pkgs "openssh-client" openssh [
        "scp"
        "sftp"
        "ssh"
        "ssh-add"
        "ssh-agent"
        "ssh-copy-id"
        "ssh-keygen"
        "ssh-keyscan"
      ];
    };

  # passthru.packages is for the images to reuse.
  toolset =
    pkgs:
    {
      name,
      description,
      packages,
      passthru ? { },
    }:
    pkgs.buildEnv {
      inherit name;
      paths = packages;
      passthru = passthru // {
        inherit packages;
      };
      meta = {
        inherit description;
        platforms = pkgs.lib.platforms.linux;
      };
    };

  # Runs `commands`, each with text that it must print, and `tests`, with only the toolset and
  # coreutils on PATH. No version that `pinFiles` pin may be newer than the package here, but for
  # those in `older`, while they are, and in `unchecked`. `aliases` has the packages that upstream
  # names otherwise.
  toolsCheck =
    pkgs:
    {
      name,
      tools,
      commands,
      tests,
      pinFiles,
      older ? [ ],
      unchecked ? [ ],
      aliases ? { },
    }:
    let
      inherit (pkgs) lib;
      versions =
        lib.concatMapStrings (p: "${lib.getName p} ${lib.getVersion p}\n") (
          lib.concatMap (p: [ p ] ++ p.paths or [ ] ++ p.bundled or [ ]) tools.packages
        )
        + lib.concatStrings (lib.mapAttrsToList (name: p: "${name} ${p.version}\n") aliases);
    in
    pkgs.runCommand name { inherit versions; } ''
      failed=0
      fail() {
        echo "FAIL $*"
        failed=1
      }

      # ARG NAME_VERSION=v1, FROM python:3, name==1, and a bbot module's version option.
      sed -nE \
        -e 's/^ARG (\w+)_VERSION=v?([0-9.]+)$/\L\1 \2/p' \
        -e 's/^FROM python:([0-9.]+).*/python3 \1/p' \
        -e 's/^([a-z0-9-]+)==([0-9.]+) .*/\1 \2/p' \
        -e '/^ +version: VersionStr = Field\("([^"]+)".*/{s//\1/;F;p}' \
        ${toString pinFiles} | sed -E '/^\//{N;s|.*/(\w+)\.py\n|\1 |};:a;s/^(\S*)_/\1-/;ta' | sort -u >pins
      while read -r name pin; do
        version=$(awk -v name="$name" '$1 == name { print $2; exit }' <<<"$versions")
        if [[ -z $version ]]; then
          relation=missing
        elif [[ $(printf '%s\n' "$pin" "$version" | sort -V | head -n 1) == "$pin" ]]; then
          relation=current
        else
          relation=older
        fi
        case " ${toString older} : ${toString unchecked} " in
          *" $name "*:*) want=older ;;
          *:*" $name "*) want=$relation ;;
          *) want=current ;;
        esac
        echo "$name ''${version:-none}: $relation, upstream pins $pin"
        [[ $relation == "$want" ]] || fail "$name is $relation, not $want"
      done <pins
      [[ -s pins ]] || fail "no pins"
      for name in ${toString (older ++ unchecked)}; do
        grep -q "^$name " pins || fail "upstream has no pin of $name"
      done
      # ARTEX's own version is dev until it is built.
      if grep -hE '^ARG \w+_VERSION=' ${toString pinFiles} | grep -vE '=(dev|v?[0-9.]+)$'; then
        fail "pins of a form not read"
      fi

      export HOME=$TMPDIR/home LANG=C PATH=${tools}/bin:${tools}/sbin:${pkgs.coreutils}/bin
      mkdir -p "$HOME"
      check() {
        local out
        out=$("$BASH" -c "$1" 2>&1 </dev/null) || fail "$1: exit status $?, $out"
        if [[ $out == *"$2"* ]]; then echo "ok   $1: $2"; else fail "$1: no '$2' in $out"; fi
      }
      ${lib.concatStrings (
        lib.mapAttrsToList (
          cmd: expect:
          "check ${
            lib.escapeShellArgs [
              cmd
              expect
            ]
          }\n"
        ) commands
      )}
      ${lib.concatMapStrings (test: "check ${lib.escapeShellArg test} ''\n") tests}
      [ "$failed" = 0 ]
      touch $out
    '';

  # The programs of Debian bookworm's essential packages, which upstream's panel and worker
  # images get from their base, less hostname; /bin/sh and awk are dash and mawk, as in Debian.
  debianBase =
    pkgs: with pkgs; [
      bashInteractive
      coreutils
      dash
      diffutils
      findutils
      getent
      gnugrep
      gnused
      gnutar
      gzip
      mawk
      ncurses
      perl
      util-linux
      which
      (debianAlternatives pkgs {
        sh = lib.getExe dash;
        awk = lib.getExe mawk;
      })
    ];

  # The configuration and the users are those of `dockerfile`, in ARTEX's source, but for `env`.
  image =
    pkgs: artex:
    {
      name,
      dockerfile,
      packages,
      env ? { },
      extraCommands ? "",
      fakeRootCommands ? "",
      meta ? { },
      passthru ? { },
    }:
    let
      inherit (pkgs) lib;
      usr = pkgs.buildEnv {
        name = "${name}-usr";
        paths = map lib.getBin packages;
        pathsToLink = [
          "/bin"
          "/sbin"
        ];
        extraPrefix = "/usr";
      };
      upstream =
        pkgs.runCommand "${name}-upstream"
          { nativeBuildInputs = with pkgs; [ (python3.withPackages (ps: [ ps.dockerfile-parse ])) ]; }
          ''
            mkdir $out
            python3 ${./image-config.py} ${artex.src}/${dockerfile} \
              "{\"ARTEX_VERSION\": \"${artex.version}\", \"ARTEX_REVISION\": \"$(< ${artex.src}/COMMIT)\"}" $out
          '';
      stream = pkgs.dockerTools.streamLayeredImage {
        inherit name fakeRootCommands passthru;
        contents = with pkgs; [
          usr
          dockerTools.caCertificates
        ];
        extraCommands = ''
          ln -s usr/bin bin
          ln -s usr/sbin sbin
          mkdir -p -m 1777 tmp var/tmp
          {
            echo root:x:0:0:root:/root:/bin/bash
            cat ${upstream}/passwd
            echo nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin
          } > etc/passwd
          {
            echo root:x:0:
            cat ${upstream}/group
            echo nogroup:x:65534:
          } > etc/group
          echo 'hosts: files dns' > etc/nsswitch.conf
        ''
        + extraCommands;
        meta = {
          platforms = [ "x86_64-linux" ];
        }
        // meta;
      };
      # dockerTools takes the configuration at evaluation, and this one is known once the source is.
      conf = stream.conf.overrideAttrs (old: {
        env = (old.env or { }) // {
          ours = builtins.toJSON (
            { PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"; } // env
          );
        };
        buildCommand = old.buildCommand + ''
          jq --slurpfile upstream ${upstream}/config.json --argjson ours "$ours" '
            .config = $upstream[0]
            | .config.Env = ($upstream[0].Env + $ours | to_entries | map("\(.key)=\(.value)"))
          ' $out > conf
          cp conf $out
        '';
      });
    in
    stream.overrideAttrs (old: {
      inherit conf;
      passthru = old.passthru // {
        inherit conf;
        # As dockerTools names it, from the configuration.
        imageTag = lib.head (
          lib.splitString "-" (baseNameOf (builtins.unsafeDiscardStringContext conf.outPath))
        );
      };
    });
}
