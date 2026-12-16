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
  toolsCheck =
    pkgs:
    {
      name,
      tools,
      commands,
      absent ? [ ],
      missingModules ? [ ],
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
        { pkg, pin }:
        let
          older = lib.versionOlder pkg.version pin;
          relation = if older then "older" else "not older";
        in
        report (!older) "${pkg.pname} ${pkg.version} is ${relation} than the upstream pin ${pin}"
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
