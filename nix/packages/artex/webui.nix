# The ARTEX web UI as a static Next.js export, which the panel embeds.
# Adapted from mio-aotearoa/nurpkgs (MIT):
# https://github.com/mio-aotearoa/nurpkgs/blob/main/by-name/ar/artex/package.nix
{
  lib,
  buildNpmPackage,
  nodejs_22,
  version,
  src,
}:

buildNpmPackage {
  pname = "artex-webui";
  inherit version src;
  sourceRoot = "${src.name}/web";

  # Here, next to `src`, so that `nix-update --subpackage webui` finds it.
  npmDepsHash = "sha256-n7gNjsq55JVq5PxWOT36xQSBbLKGLC/37DdgigbxUGM=";

  # As upstream's web stage (Dockerfile, v0.7.3.1).
  nodejs = nodejs_22;

  # Upstream skips install scripts (Dockerfile, v0.7.3.1); so must npm rebuild.
  npmRebuildFlags = [ "--ignore-scripts" ];

  # `next build` puts a random build ID in every page, so no two builds match.
  # Temporary: until an ARTEX release reads NEXT_BUILD_ID (https://github.com/BaaRai/ARTEX/pull/2758,
  # merged after v0.7.3.1).
  postPatch = ''
    substituteInPlace next.config.mjs --replace-fail \
      'export default nextConfig;' \
      'export default { ...nextConfig, generateBuildId: () => "artex-${version}" };'
  '';

  npmBuildScript = "build:static";
  env.NEXT_TELEMETRY_DISABLED = "1";

  installPhase = ''
    runHook preInstall
    cp -r out $out
    runHook postInstall
  '';

  meta = {
    description = "Web UI of ARTEX, as a static export";
    homepage = "https://github.com/BaaRai/ARTEX";
    # web/LICENSE (MIT) covers the template the UI started from.
    license = with lib.licenses; [
      agpl3Only
      mit
    ];
    platforms = lib.platforms.linux;
  };
}
