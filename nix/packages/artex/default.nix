# ARTEX: the panel, with its web UI embedded, and the helper binaries in cmd/.
# Adapted from mio-aotearoa/nurpkgs (MIT):
# https://github.com/mio-aotearoa/nurpkgs/blob/main/by-name/ar/artex/package.nix
{ pkgs, ... }:
let
  inherit (pkgs) lib;
in
# The Go minor upstream builds with (Dockerfiles, go.mod, v0.7.2).
pkgs.buildGo126Module (finalAttrs: {
  pname = "artex";
  version = "0.7.2";

  src = pkgs.fetchFromGitHub {
    owner = "BaaRai";
    repo = "ARTEX";
    tag = "v${finalAttrs.version}";
    hash = "sha256-RLpOy1Z9/ejSPy5ROlAT0SXIvFfdJScyqnGP74+lmP4=";
    # postCheckout makes this a git checkout, like upstream's image builds: it
    # keeps the export-ignore paths the release tarball drops.
    postCheckout = ''
      git -C "$out" rev-parse HEAD > "$out/COMMIT"
    '';
  };

  vendorHash = "sha256-ZZbeLlg7JoubRU1avjnimIboANzNy0g8nJAsFmdUJvY=";

  subPackages = [ "cmd/..." ];

  # build.sh's flags (v0.7.2).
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
    # Their stub, in cmd/artex/egress_guard_export_test.go, needs /usr/bin/env.
    # Temporary: until the stub drops /usr/bin/env (not reported upstream yet).
    "TestExportEgressGuardScopeToLists"
    "TestExportScopeScriptAllowEmpty"
    "TestExportScopeScriptLeavesListsOnFailure"
    "TestExportScopeScriptReplacesLists"
  ];
  checkPhase = ''
    runHook preCheck
    # As buildGoModule's own checkPhase does.
    export GOFLAGS=''${GOFLAGS//-trimpath/}
    go test -tags=${lib.concatStringsSep "," finalAttrs.tags} -vet=off \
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
    # Upstream's PostgreSQL (docker-compose.yml and CI, v0.7.2).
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
