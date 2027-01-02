# @playwright/mcp at ARTEX's PLAYWRIGHT_MCP_VERSION pin (v0.7.3.1); bumped with
# the browsers by playwright-browsers/update.sh, so the daily update skips it.
#
# Adapted from nixpkgs, pkgs/by-name/pl/playwright-mcp/package.nix:
# Copyright (c) 2003-2026 Eelco Dolstra and the Nixpkgs/NixOS contributors, MIT.
{
  pkgs,
  perSystem,
  pname,
  ...
}:
pkgs.buildNpmPackage (finalAttrs: {
  inherit pname;
  version = "0.0.86";

  src = pkgs.fetchFromGitHub {
    owner = "microsoft";
    repo = "playwright-mcp";
    tag = "v${finalAttrs.version}";
    hash = "sha256-A5JMAsY5f9wxen1u+oVDNQL3l7M+VqSiGnxpkqaX74g=";
  };

  npmDepsHash = "sha256-wU/ePAWr+1snpICE7JJlvFISjzYlphjz6z4GlF+droA=";

  dontNpmBuild = true;

  # No browser default, which would override a --config file's: ARTEX's rows
  # pass --browser chromium (db/browser_mcp.go, v0.7.3.1).
  makeWrapperArgs = perSystem.self.playwright-browsers.wrapperArgs;

  passthru.skipBulkUpdate = true;

  meta = {
    description = "Playwright MCP server";
    homepage = "https://github.com/microsoft/playwright-mcp";
    changelog = "https://github.com/microsoft/playwright-mcp/releases/tag/v${finalAttrs.version}";
    license = pkgs.lib.licenses.asl20;
    platforms = pkgs.lib.platforms.linux;
    mainProgram = "playwright-mcp";
  };
})
