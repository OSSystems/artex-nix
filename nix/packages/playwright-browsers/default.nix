# The builds `playwright install chromium` downloads, in one
# PLAYWRIGHT_BROWSERS_PATH for every playwright-core copy in the `pins`
# packages. update.sh regenerates browsers.json, so the daily update skips this.
{ pkgs, pname, ... }:
let
  inherit (pkgs) lib;

  builds = lib.importJSON ./browsers.json;

  # The oldest Chromium ARTEX accepts (server/playwright_pins_test.go, v0.7.3.1).
  chromiumFloor = "157.0.8103.50";

  # The Dockerfile ARGs and floors in that test's playwrightMinimumPins.
  pins = {
    playwright = {
      arg = "PLAYWRIGHT_VERSION";
      floor = "1.65.0";
    };
    playwright-mcp = {
      arg = "PLAYWRIGHT_MCP_VERSION";
      floor = "0.0.85";
    };
    playwright-cli = {
      arg = "PLAYWRIGHT_CLI_VERSION";
      floor = "0.1.24";
    };
  };

  pinsJson = pkgs.writeText "pins.json" (builtins.toJSON { inherit chromiumFloor pins; });

  # The fonts `playwright install --with-deps chromium` adds on Debian 12, the
  # base of the upstream image.
  fontconfig = pkgs.makeFontsConf {
    fontDirectories = with pkgs; [
      freefont_ttf
      ipafont
      liberation_ttf
      noto-fonts-color-emoji
      tlwg
      unifont
      wqy_zenhei
    ];
  };

  fetch = build: pkgs.fetchurl { inherit (build) urls hash; };

  # No license, as in nixpkgs: the builds' ABOUT file reads "All rights
  # reserved", and `unfree` would need allowUnfree in flake.nix.
  chromeMeta = description: {
    inherit description;
    homepage = "https://googlechromelabs.github.io/chrome-for-testing/";
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
  };

  component = {
    chromium =
      build:
      (pkgs.playwright-driver.components.chromium.override { fontconfig_file = fontconfig; })
      .overrideAttrs
        (old: {
          name = "playwright-chromium-${build.browserVersion}";
          src = fetch build;
          nativeBuildInputs = old.nativeBuildInputs ++ (with pkgs; [ unzip ]);
          # Widevine is not redistributable, and nothing here plays DRM media.
          postInstall = (old.postInstall or "") + ''
            rm -rf $out/${dirOf build.executable}/WidevineCdm
          '';
          meta = chromeMeta "Chrome for Testing build Playwright uses for Chromium";
        });

    chromium-headless-shell =
      build:
      pkgs.playwright-driver.components.chromium-headless-shell.overrideAttrs (old: {
        name = "playwright-chromium-headless-shell-${build.browserVersion}";
        src = fetch build;
        nativeBuildInputs =
          old.nativeBuildInputs
          ++ (with pkgs; [
            unzip
            makeWrapper
          ]);
        # The archive's top directory stays, as with nixpkgs' fetchzip.
        unpackCmd = "mkdir source && unzip -q $curSrc -d source";
        # As nixpkgs wraps Chromium: an image may lack fonts and a CA bundle.
        postInstall = (old.postInstall or "") + ''
          wrapProgram $out/${build.executable} \
            --set-default SSL_CERT_FILE /etc/ssl/certs/ca-bundle.crt \
            --set-default FONTCONFIG_FILE ${fontconfig}
        '';
        meta = chromeMeta "Chrome Headless Shell build Playwright uses for headless Chromium";
      });

    # Statically linked and used as shipped; nixpkgs' component is a fetchzip.
    ffmpeg =
      build:
      pkgs.stdenvNoCC.mkDerivation {
        pname = "playwright-ffmpeg";
        version = build.revision;
        src = fetch build;
        nativeBuildInputs = with pkgs; [ unzip ];
        unpackCmd = "mkdir source && unzip -q $curSrc -d source";
        installPhase = ''
          runHook preInstall
          cp -R . $out
          runHook postInstall
        '';
        dontFixup = true;
        meta = {
          description = "ffmpeg build Playwright uses to record videos";
          homepage = "https://playwright.dev";
          license = lib.licenses.lgpl21Plus;
          sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
          platforms = [ "x86_64-linux" ];
        };
      };
  };

  components = lib.listToAttrs (
    map (build: lib.nameValuePair build.directory (component.${build.name} build)) builds
  );

  # As ARTEX's findChromium picks (server/sharedbrowser.go, v0.7.3.1).
  newest =
    name:
    lib.last (
      lib.sort (a: b: lib.toInt a.revision < lib.toInt b.revision) (
        lib.filter (build: build.name == name) builds
      )
    );

  version = (newest "chromium").browserVersion;
in
(pkgs.linkFarm "${pname}-${version}" components).overrideAttrs (
  finalAttrs: previousAttrs: {
    inherit pname version;

    passthru =
      let
        executable =
          name:
          let
            build = newest name;
          in
          "${finalAttrs.finalPackage}/${build.directory}/${build.executable}";
      in
      previousAttrs.passthru
      // {
        inherit chromiumFloor pins pinsJson;
        chromiumExecutable = executable "chromium";
        # For bbot's gowitness: with Chromium, its first screenshot in a fresh
        # VM often timed out.
        headlessShellExecutable = executable "chromium-headless-shell";
        # A default only: the image sets PLAYWRIGHT_BROWSERS_PATH for every copy.
        wrapperArgs = [
          "--set-default"
          "PLAYWRIGHT_BROWSERS_PATH"
          "${finalAttrs.finalPackage}"
        ];
        skipBulkUpdate = true;
        updateScript = pkgs.writeShellApplication {
          name = "playwright-browsers-update";
          runtimeInputs = with pkgs; [
            coreutils
            curl
            git
            gnutar
            gzip
            jq
            nix-update
            nodejs
          ];
          runtimeEnv = {
            PINS_JSON = pinsJson;
            PINS_JQ = "${./pins.jq}";
            REGISTRY_JS = "${./registry.js}";
          };
          text = builtins.readFile ./update.sh;
        };
      };

    # See chromeMeta for the missing license.
    meta = {
      description = "Chromium, Chromium headless shell and ffmpeg builds for Playwright, in one PLAYWRIGHT_BROWSERS_PATH directory";
      homepage = "https://playwright.dev/docs/browsers";
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
      platforms = [ "x86_64-linux" ];
    };
  }
)
