# @playwright/cli at ARTEX's PLAYWRIGHT_CLI_VERSION pin (v0.7.3.1); bumped with
# the browsers by playwright-browsers/update.sh, so the daily update skips it.
{
  pkgs,
  perSystem,
  pname,
  ...
}:
pkgs.buildNpmPackage (finalAttrs: {
  inherit pname;
  version = "0.1.25";

  src = pkgs.fetchFromGitHub {
    owner = "microsoft";
    repo = "playwright-cli";
    tag = "v${finalAttrs.version}";
    hash = "sha256-WCtATa/1WKl7XJxvgrbgslKdH0vh4Bf/p6VX3nGC9rQ=";
  };

  npmDepsHash = "sha256-sewzAMYMgoJTIwK/Jlejhlxh3dyozlAzfD2czioCWAo=";

  dontNpmBuild = true;

  # ARTEX rebuilds the agent environment from a fixed list (executorEnvNames,
  # server/execenv_unix.go, v0.7.3.1), so the wrapper sets these. Temporary: until
  # an ARTEX release has, for the browser, https://github.com/BaaRai/ARTEX/pull/2759
  # (merged after v0.7.3.1) and, for the update check,
  # https://github.com/BaaRai/ARTEX/pull/2797 (open).
  makeWrapperArgs = perSystem.self.playwright-browsers.wrapperArgs ++ [
    "--set-default"
    "PLAYWRIGHT_MCP_BROWSER"
    "chromium"
    "--set-default"
    "NO_UPDATE_NOTIFIER"
    "1"
  ];

  passthru.skipBulkUpdate = true;

  meta = {
    description = "Playwright command line for coding agents";
    homepage = "https://github.com/microsoft/playwright-cli";
    changelog = "https://github.com/microsoft/playwright-cli/releases/tag/v${finalAttrs.version}";
    license = pkgs.lib.licenses.asl20;
    platforms = pkgs.lib.platforms.linux;
    mainProgram = "playwright-cli";
  };
})
