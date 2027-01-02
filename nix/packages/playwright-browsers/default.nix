# The builds `playwright install chromium` downloads, for every playwright-core
# copy of the playwright package, in one PLAYWRIGHT_BROWSERS_PATH.
{
  pkgs,
  perSystem,
  pname,
  ...
}:
let
  inherit (pkgs) lib;
  inherit (perSystem.self) artex playwright;
  inherit (pkgs.playwright-driver.components) chromium chromium-headless-shell;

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
in
pkgs.stdenv.mkDerivation (finalAttrs: {
  inherit pname;
  inherit (artex) version;

  # Playwright's own installer, as in ARTEX's Dockerfile. The version in the name
  # makes each release download again, so that a hash left behind fails.
  src =
    pkgs.runCommand "playwright-browsers-${finalAttrs.version}-downloads"
      {
        nativeBuildInputs = with pkgs; [
          cacert
          nodejs
        ];
        outputHashMode = "recursive";
        outputHash = "sha256-pzy30AkfCEPcJqscsrZXRoF4Jfl6NdVyIuQqWYJUmIM=";
        impureEnvVars = lib.fetchers.proxyImpureEnvVars;
        # Playwright's fallback for unknown Linux distributions.
        PLAYWRIGHT_HOST_PLATFORM_OVERRIDE = "ubuntu24.04-x64";
      }
      ''
        export HOME=$TMPDIR PLAYWRIGHT_BROWSERS_PATH=$out
        find ${playwright.nodeModules} -path '*/playwright-core/cli.js' | sort | while read -r cli; do
          node "$cli" install chromium
        done
        # It names the store paths of the copies that installed.
        rm -r $out/.links
        # Not redistributable, and nothing here plays DRM media.
        find $out -depth -iname '*widevine*' -exec rm -r {} +
      '';

  nativeBuildInputs = chromium.nativeBuildInputs;
  buildInputs = chromium.buildInputs ++ chromium-headless-shell.buildInputs;
  inherit (chromium) appendRunpaths;
  dontStrip = true;

  # As nixpkgs wraps Chromium: an image may lack fonts and a CA bundle.
  installPhase = ''
    runHook preInstall
    cp -r . $out
    for program in $out/chromium-*/chrome-linux64/chrome \
      $out/chromium_headless_shell-*/chrome-headless-shell-linux64/chrome-headless-shell; do
      wrapProgram $program \
        --set-default SSL_CERT_FILE /etc/ssl/certs/ca-bundle.crt \
        --set-default FONTCONFIG_FILE ${fontconfig}
    done
    runHook postInstall
  '';

  # As nixpkgs' Chromium does.
  postFixup = ''
    for bundled in $out/chromium-*/chrome-linux64/libvulkan.so.1; do
      ln -sf ${lib.getLib pkgs.vulkan-loader}/lib/libvulkan.so.1 $bundled
    done
  '';

  # No license, as in nixpkgs: the builds' ABOUT file reads "All rights
  # reserved", and `unfree` would need allowUnfree in flake.nix.
  meta = {
    description = "Chromium, Chromium headless shell and ffmpeg builds for Playwright, in one PLAYWRIGHT_BROWSERS_PATH directory";
    homepage = "https://playwright.dev/docs/browsers";
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
  };
})
