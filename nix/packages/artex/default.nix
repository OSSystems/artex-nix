# ARTEX: the panel, with its web UI embedded, and the helper binaries in cmd/.
# Adapted from mio-aotearoa/nurpkgs (MIT):
# https://github.com/mio-aotearoa/nurpkgs/blob/main/by-name/ar/artex/package.nix
{ pkgs, ... }:
let
  inherit (pkgs) lib;
in
# The Go minor upstream builds with (Dockerfiles, go.mod, v0.7.3.1).
pkgs.buildGo126Module (finalAttrs: {
  pname = "artex";
  version = "0.7.3.1";

  src = pkgs.fetchFromGitHub {
    owner = "BaaRai";
    repo = "ARTEX";
    tag = "v${finalAttrs.version}";
    hash = "sha256-7EafEUC83mHg2RrehgSq8qImbYS6eTgog+nvheTXrhs=";
    # postCheckout makes this a git checkout, like upstream's image builds: it
    # keeps the export-ignore paths the release tarball drops.
    postCheckout = ''
      git -C "$out" rev-parse HEAD > "$out/COMMIT"
    '';
  };

  vendorHash = "sha256-PpArzgUlGVNy5oaBNCXgtifrLkv630zAHIGXwFsrnxM=";

  subPackages = [ "cmd/..." ];

  # build.sh's flags (v0.7.3.1).
  env.CGO_ENABLED = 0;
  tags = [ "embedui" ];
  ldflags = [
    "-s"
    "-w"
    "-X main.version=${finalAttrs.version}"
  ];

  # Not preBuild: the vendor derivation inherits it and must not need the UI.
  postConfigure = ''
    ldflags+=" -X main.revision=$(cat COMMIT)"
    mkdir -p server/webui/dist
    cp -r ${finalAttrs.passthru.webui}/. server/webui/dist/
  '';

  # The whole module's unit tests, not only subPackages. The ones that need
  # PostgreSQL, Docker, root, Kubernetes or a model skip themselves here.
  nativeCheckInputs = with pkgs; [
    curl # the kill switch's `curl | bash` process tree
    python3 # scripts/rotate-secrets.sh, and custom tools in Python
    tmux # the interactive shell's test against a real tmux
    util-linux # setsid, for the kill switch's daemon fixtures
  ];
  # TestSandboxShellRealTmuxIntegration fails without a UTF-8 locale.
  LANG = "C.UTF-8";
  skippedTests = [
    # The artex-sandbox check runs these. Three run bash under the worker's Landlock policy, which
    # does not cover /nix/store: they run in the worker image.
    "TestExecModeAppliesWorkerPolicy"
    "TestExecModePolicyIsInheritedByDetachedChild"
    "TestExecModeRequiredEnforces"
    # This one sets a directory's setgid bit, which Nix's build sandbox refuses. Temporary: until an
    # ARTEX release has https://github.com/BaaRai/ARTEX/pull/2756 (merged after v0.7.3.1), which skips it here.
    "TestShareWithExecGroupSkipsSocketsAndFIFOs"
  ];
  checkPhase = ''
    runHook preCheck
    # As buildGoModule's own checkPhase does.
    export GOFLAGS=''${GOFLAGS//-trimpath/}
    # Temporary, as the next one: until an ARTEX release has https://github.com/BaaRai/ARTEX/pull/2755
    # (merged after v0.7.3.1), which finds bash on PATH and needs no /usr/bin/env.
    substituteInPlace cmd/artex/egress_guard_export_test.go \
      --replace-fail '#!/usr/bin/env bash' "#!$(type -P bash)"
    # The wrapper's tests look for bash in Debian's directories only.
    substituteInPlace cmd/artex-exec-wrap/main_linux_test.go \
      --replace-fail '"PATH=/usr/local/sbin:' "\"PATH=$PATH:/usr/local/sbin:"
    # v0.7.3.1's own compose pins fail this test, which wants three version parts. Temporary: until an
    # ARTEX release has https://github.com/BaaRai/ARTEX/commit/2a8fffd56cb7498038881434821a9bab525a9734,
    # whose pattern this is.
    substituteInPlace sandbox/dockerfile_pins_test.go \
      --replace-fail 'semverRe := regexp.MustCompile(`^\d+\.\d+\.\d+$`)' \
        'semverRe := regexp.MustCompile(`^\d+\.\d+\.\d+(?:\.\d+)?$`)'
    go test -tags=${lib.concatStringsSep "," finalAttrs.tags} -vet=off -timeout=30m \
      -p "''${goTestJobs:-$NIX_BUILD_CORES}" \
      -skip=${lib.escapeShellArg "^(${lib.concatStringsSep "|" finalAttrs.skippedTests})$"} ./...
    runHook postCheck
  '';

  # With CGO off, go silently skips a main package that needs cgo.
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    want=$(find cmd -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
    have=$(ls "$out/bin" | sort)
    if [ "$want" != "$have" ]; then
      echo "bin/ does not match cmd/ (< cmd/ without a binary, > binary without a cmd/):"
      diff <(echo "$want") <(echo "$have") || true
      exit 1
    fi
    runHook postInstallCheck
  '';

  # Static, so an image can take any one binary alone. nixpkgs' Go patches
  # these paths into its standard library.
  allowedReferences = with pkgs; [
    tzdata
    iana-etc
    mailcap
  ];

  passthru = {
    webui = pkgs.callPackage ./webui.nix {
      inherit (finalAttrs) version src;
    };
    # Upstream's PostgreSQL (docker-compose.yml and CI, v0.7.3.1).
    postgresql = pkgs.postgresql_16;
  };

  meta = {
    description = "Self-hosted penetration testing platform driven by an LLM";
    homepage = "https://github.com/BaaRai/ARTEX";
    changelog = "https://github.com/BaaRai/ARTEX/releases/tag/v${finalAttrs.version}";
    # AGPL-3.0 with no "or later" (LICENSE, README); the embedded UI adds MIT
    # and the knowledge pack CC-BY-SA-4.0 (knowledge/NOTICE).
    license = with lib.licenses; [
      agpl3Only
      mit
      cc-by-sa-40
    ];
    sourceProvenance = [ lib.sourceTypes.fromSource ];
    mainProgram = "artex";
    platforms = lib.platforms.linux;
  };
})
