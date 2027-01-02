# Helpers for this flake's packages and checks, exposed as flake.lib; not a stable interface.
{ ... }:
let
  licensesOf =
    pkg:
    let
      license = pkg.meta.license or [ ];
    in
    if builtins.isList license then license else [ license ];

  # Counts what packages carry too: a Python env's modules (`paths`) and
  # passthru.bundled. Libraries that programs link are not counted.
  licenseOf =
    pkgs: packages:
    let
      inherit (pkgs) lib;
      contents = pkg: [ pkg ] ++ pkg.paths or [ ] ++ pkg.bundled or [ ];
    in
    lib.licenses.AND (lib.unique (lib.concatMap licensesOf (lib.concatMap contents packages)));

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
  inherit licensesOf debianAlternatives;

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
        license = licenseOf pkgs packages;
        platforms = pkgs.lib.platforms.linux;
      };
    };

  # Only the toolset and coreutils on PATH, so a missing tool cannot come from the build env.
  # `pins`: packages that must not be older than the version after `prefix` in `file` of
  # `upstream`; `older` marks the ones that nixpkgs has only in an older version, while it does.
  toolsCheck =
    pkgs:
    {
      name,
      tools,
      commands,
      absent ? [ ],
      missingModules ? [ ],
      upstream ? null,
      pins ? [ ],
      assertions ? [ ],
    }:
    let
      inherit (pkgs) lib;
      allCommands =
        commands
        ++ map (program: { cmd = "! command -v ${lib.escapeShellArg program}"; }) absent
        ++ map (module: {
          cmd = "python3 -c 'import ${module}'";
          status = 1;
          expect = "No module named '${module}'";
        }) missingModules;
      report =
        ok: message:
        if ok then
          ''
            echo ${lib.escapeShellArg "ok   ${message}"}
          ''
        else
          ''
            fail ${lib.escapeShellArg message}
          '';
    in
    pkgs.runCommand name { } ''
      export HOME=$TMPDIR/home LANG=C
      mkdir -p "$HOME"
      export PATH=${tools}/bin:${tools}/sbin:${pkgs.coreutils}/bin

      failed=0
      check() {
        local cmd=$1 expect=$2 status=''${3:-0} out rc=0
        out=$("$BASH" -c "$cmd" 2>&1 </dev/null) || rc=$?
        if [ "$rc" != "$status" ]; then
          printf 'FAIL %s: exit status %s, not %s\n%s\n' "$cmd" "$rc" "$status" "$out"
          failed=1
        elif [[ $out != *"$expect"* ]]; then
          printf 'FAIL %s: no "%s" in the output\n%s\n' "$cmd" "$expect" "$out"
          failed=1
        else
          printf 'ok   %s: %s\n' "$cmd" "''${expect:-''${out##*$'\n'}}"
        fi
      }
      fail() {
        printf 'FAIL %s\n' "$1"
        failed=1
      }
      pin() {
        local name=$1 version=$2 file=$3 prefix=$4 want=$5 line pin= relation=current
        while IFS= read -r line; do
          [[ $line == "$prefix"* ]] || continue
          line=''${line#"$prefix"}
          [[ -z $pin && $line =~ ^v?([0-9]+(\.[0-9]+)*) ]] || { fail "$file: no single version after '$prefix'"; return; }
          pin=''${BASH_REMATCH[1]}
        done < "$file"
        [ -n "$pin" ] || { fail "$file: no single version after '$prefix'"; return; }
        if [[ $version != "$pin" && $(printf '%s\n' "$version" "$pin" | sort -V | head -n 1) == "$version" ]]; then
          relation=older
        fi
        if [ "$relation" = "$want" ]; then
          echo "ok   $name $version: $relation, upstream pins $pin"
        else
          fail "$name $version is $relation, not $want: upstream pins $pin"
        fi
      }

      ${lib.concatMapStrings (c: ''
        check ${
          lib.escapeShellArgs [
            c.cmd
            (c.expect or "")
            (toString (c.status or 0))
          ]
        }
      '') allCommands}
      ${lib.concatMapStrings (
        {
          pkg,
          file,
          prefix,
          older ? false,
        }:
        ''
          pin ${
            lib.escapeShellArgs [
              pkg.pname
              pkg.version
              "${upstream}/${file}"
              prefix
              (if older then "older" else "current")
            ]
          }
        ''
      ) pins}
      ${lib.concatMapStrings ({ assertion, message }: report assertion message) assertions}
      echo ${lib.escapeShellArg "license: ${lib.licenses.toSPDX tools.meta.license}"}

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

  # `copies`: the packages that extraCommands copies files from, counted in the license.
  image =
    pkgs:
    {
      name,
      packages,
      copies ? [ ],
      users ? { },
      path ? "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
      extraCommands ? "",
      fakeRootCommands ? "",
      config ? { },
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
      accounts = lib.mapAttrsToList (name: user: user // { inherit name; }) users;
      passwd = lib.concatStrings (
        [ "root:x:0:0:root:/root:/bin/bash\n" ]
        ++ map (u: "${u.name}:x:${toString u.uid}:${toString u.gid}::${u.home}:${u.shell}\n") accounts
        ++ [ "nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n" ]
      );
      group = lib.concatStrings (
        [ "root:x:0:\n" ]
        ++ map (u: "${u.name}:x:${toString u.gid}:\n") accounts
        ++ [ "nogroup:x:65534:\n" ]
      );
    in
    pkgs.dockerTools.streamLayeredImage {
      inherit name fakeRootCommands passthru;
      contents = with pkgs; [
        usr
        dockerTools.caCertificates
      ];
      extraCommands = ''
        ln -s usr/bin bin
        ln -s usr/sbin sbin
        mkdir -p -m 1777 tmp var/tmp
        printf %s ${lib.escapeShellArg passwd} > etc/passwd
        printf %s ${lib.escapeShellArg group} > etc/group
        echo 'hosts: files dns' > etc/nsswitch.conf
      ''
      + extraCommands;
      config = config // {
        Env = [ "PATH=${path}" ] ++ config.Env or [ ];
      };
      meta = {
        # dockerTools.caCertificates has no meta: its bundle is cacert's.
        license = licenseOf pkgs (packages ++ copies ++ (with pkgs; [ cacert ]));
        platforms = [ "x86_64-linux" ];
      }
      // meta;
    };
}
