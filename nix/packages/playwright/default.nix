# playwright, playwright-mcp and playwright-cli, from the lock file that ARTEX's
# Dockerfile installs (docker/playwright), linked as it links them.
{
  pkgs,
  perSystem,
  pname,
  ...
}:
let
  inherit (pkgs) lib;
  inherit (perSystem.self) artex playwright-browsers;
in
pkgs.buildNpmPackage (finalAttrs: {
  inherit pname;
  inherit (artex) version src;
  sourceRoot = "${finalAttrs.src.name}/docker/playwright";

  npmDepsHash = "sha256-1mE03dIJRbeDC18xJpM2GsWaSHteK2A/RS3xs/m5w/c=";

  # Upstream's `npm ci` skips them too.
  npmRebuildFlags = [ "--ignore-scripts" ];
  dontNpmBuild = true;

  nativeBuildInputs = [ pkgs.makeWrapper ];

  # ARTEX rebuilds the agent environment from a fixed list (executorEnvNames,
  # server/execenv_unix.go), so the wrapper sets these. Temporary: until
  # an ARTEX release has, for the browser, https://github.com/BaaRai/ARTEX/pull/2759
  # and, for the update check, https://github.com/BaaRai/ARTEX/pull/2797.
  # playwright-mcp gets no browser default, which would override a --config file's.
  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib
    cp -r node_modules $out/lib/
    for program in playwright playwright-mcp playwright-cli; do
      makeWrapper $out/lib/node_modules/.bin/$program $out/bin/$program \
        --set-default PLAYWRIGHT_BROWSERS_PATH ${playwright-browsers}
    done
    wrapProgram $out/bin/playwright-cli \
      --set-default PLAYWRIGHT_MCP_BROWSER chromium \
      --set-default NO_UPDATE_NOTIFIER 1
    runHook postInstall
  '';

  # Without the wrappers, which name the browsers that this downloads.
  passthru.nodeModules = finalAttrs.finalPackage.overrideAttrs {
    installPhase = "cp -r node_modules $out";
  };

  meta = {
    description = "Playwright, its MCP server and its command line for agents, as ARTEX pins them";
    homepage = "https://playwright.dev";
    license = lib.licenses.asl20;
    platforms = lib.platforms.linux;
    mainProgram = "playwright";
  };
})
