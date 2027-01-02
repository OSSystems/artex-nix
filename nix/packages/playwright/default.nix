# playwright at ARTEX's PLAYWRIGHT_VERSION pin (v0.7.3.1), from npm as ARTEX
# installs it; bumped with the browsers by playwright-browsers/update.sh, so
# the daily update skips it.
{
  pkgs,
  perSystem,
  pname,
  ...
}:
pkgs.buildNpmPackage (finalAttrs: {
  inherit pname;
  version = "1.65.1";

  src = pkgs.fetchurl {
    url = "https://registry.npmjs.org/playwright/-/playwright-${finalAttrs.version}.tgz";
    hash = "sha256-4uvsWrtA9RHHpEQugwQv2KTmVMM2fhILdulKYaj5HgE=";
  };

  # The npm tarball ships no lockfile; update.sh regenerates this one.
  postPatch = ''
    cp ${./package-lock.json} package-lock.json
  '';

  npmDepsHash = "sha256-iagyGaRq/oqNj2sLzxBQjBd/ik8w6GwdKUjfd0dikmE=";

  dontNpmBuild = true;

  makeWrapperArgs = perSystem.self.playwright-browsers.wrapperArgs;

  passthru.skipBulkUpdate = true;

  meta = {
    description = "Framework for web testing and automation";
    homepage = "https://playwright.dev";
    changelog = "https://github.com/microsoft/playwright/releases/tag/v${finalAttrs.version}";
    license = pkgs.lib.licenses.asl20;
    platforms = pkgs.lib.platforms.linux;
    mainProgram = "playwright";
  };
})
