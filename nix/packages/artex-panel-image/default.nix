# The panel image of upstream's Dockerfile (BaaRai/ARTEX v0.7.3.1), with this flake's packages in
# place of what that Dockerfile downloads.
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
    playwright-cli
    playwright-mcp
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
flake.lib.image pkgs {
  name = "artex";
  packages =
    flake.lib.debianBase pkgs
    ++ (with pkgs; [
      (lib.hiPrio artex-panel-tools)
      playwright
      playwright-cli
      playwright-mcp
      nodejs_22
    ]);
  copies = [ artex ];
  users.artex-exec = {
    uid = 10001;
    gid = 10001;
    home = "/app/data/exec-home";
    shell = "/usr/sbin/nologin";
  };
  # The python image prepends /usr/local/bin to Debian's PATH.
  path = "/usr/local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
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
  config = {
    Entrypoint = [ "/app/start.sh" ];
    Cmd = [
      "-addr"
      ":8787"
      "-proxy"
      ":8788"
    ];
    WorkingDir = "/app";
    Env = [
      "LANG=C.UTF-8"
      # nuclei finds no templates through a link, so not /opt/nuclei-templates.
      "NUCLEI_TEMPLATES_DIR=${artex-panel-tools.nucleiTemplates}"
      "DISABLE_NUCLEI_TEMPLATES_PUBLIC_DOWNLOAD=true"
      "WORDLISTS_DIR=/opt/wordlists"
      "FFUF_WORDLISTS_DIR=/opt/wordlists"
      "PLAYWRIGHT_BROWSERS_PATH=/root/.cache/ms-playwright"
    ];
    ExposedPorts = {
      "8787/tcp" = { };
      "8788/tcp" = { };
    };
    Volumes = {
      "/app/data" = { };
      "/app/keys" = { };
    };
    Labels = {
      "org.opencontainers.image.title" = "ARTEX";
      "org.opencontainers.image.version" = artex.version;
    };
  };
  # The skills it carries in /app/skills, for services.artex to keep in its state.
  passthru.skills = "${artex.src}/skills";
  meta.description = "ARTEX panel image";
}
