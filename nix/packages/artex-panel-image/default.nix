{
  pkgs,
  perSystem,
  flake,
  ...
}:
let
  inherit (pkgs) lib;
  inherit (perSystem.self)
    artex
    artex-panel-tools
    playwright
    playwright-browsers
    ;

  # What upstream puts in /usr/local/bin (its Python base, the tools stage, the Node tarball,
  # bbot and npm -g) and is in /usr/bin here.
  usrLocalBin = [
    "bbot"
    "corepack"
    "dalfox"
    "ffuf"
    "httpx"
    "katana"
    "node"
    "npm"
    "npx"
    "nuclei"
    "playwright"
    "playwright-cli"
    "playwright-mcp"
    "python"
    "python3"
    "sqlmap"
    "subfinder"
  ];
in
flake.lib.image pkgs artex {
  name = "artex";
  dockerfile = "Dockerfile";
  packages =
    flake.lib.debianBase pkgs
    ++ (with pkgs; [
      (lib.hiPrio artex-panel-tools)
      playwright
      nodejs_22
    ]);
  env = {
    # The python image prepends /usr/local/bin to Debian's PATH.
    PATH = "/usr/local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    LANG = "C.UTF-8";
    # nuclei finds no templates through a link, so not /opt/nuclei-templates.
    NUCLEI_TEMPLATES_DIR = "${artex-panel-tools.nucleiTemplates}";
  };
  extraCommands = ''
    mkdir -p app/keys usr/local/bin opt root/.cache
    for program in ${lib.escapeShellArgs usrLocalBin}; do
      test -e usr/bin/$program || { echo "no $program in /usr/bin"; exit 1; }
      ln -s /usr/bin/$program usr/local/bin/$program
    done
    # A copy, not a link: the panel finds its skills, data and config next to its executable.
    cp ${artex}/bin/artex app/artex
    cp ${artex.src}/start.sh app/start.sh
    cp -r ${artex.src}/skills app/skills
    cp -r ${artex.src}/wordlists opt/wordlists
    chmod -R u+w,a+rX app/skills opt/wordlists
    ln -s ${artex-panel-tools.nucleiTemplates} opt/nuclei-templates
    ln -s ${playwright-browsers} root/.cache/ms-playwright
    chmod 0711 app root
    chmod 0700 app/keys
  '';
  # The skills it carries in /app/skills, for services.artex to keep in its state.
  passthru.skills = "${artex.src}/skills";
  meta.description = "ARTEX panel image";
}
