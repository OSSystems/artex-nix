# An offline VM, with PLAYWRIGHT_BROWSERS_PATH set as the panel image will:
# each playwright-core copy, playwright-mcp, playwright-cli and gowitness (as
# bbot runs it) load a local page.
{ pkgs, perSystem, ... }:
let
  inherit (pkgs) lib;
  inherit (perSystem.self) playwright playwright-browsers;

  title = "artex-nix browser check";
  url = "http://localhost/";
  site = pkgs.writeTextDir "index.html" ''
    <!doctype html>
    <title>${title}</title>
    <p>Served from inside the VM.</p>
  '';

  launch = pkgs.writeText "launch.js" ''
    const path = require("path");
    const [core, url] = process.argv.slice(2);
    const { chromium } = require(core);
    const expected = Object.fromEntries(
      require(path.join(core, "browsers.json")).browsers.map((build) => [build.name, build.browserVersion]),
    );
    (async () => {
      for (const [name, options] of [
        ["chromium-headless-shell", {}],
        ["chromium", { channel: "chromium" }],
      ]) {
        const browser = await chromium.launch(options);
        const page = await browser.newPage();
        await page.goto(url);
        const title = await page.title();
        const version = browser.version();
        await browser.close();
        if (version !== expected[name])
          throw new Error(core + ": " + name + " is " + version + ", expected " + expected[name]);
        console.log(name + " " + version + ": " + title);
      }
    })().catch((error) => {
      console.error(error);
      process.exit(1);
    });
  '';

  mcpClient = pkgs.writeText "mcp-client.js" ''
    const { spawn } = require("child_process");
    const readline = require("readline");

    const [url, ...command] = process.argv.slice(2);
    const server = spawn(command[0], command.slice(1), { stdio: ["pipe", "pipe", "inherit"] });
    const waiting = new Map();
    readline.createInterface({ input: server.stdout }).on("line", (line) => {
      const message = JSON.parse(line);
      const resolve = waiting.get(message.id);
      if (resolve) {
        waiting.delete(message.id);
        resolve(message);
      }
    });
    let lastId = 0;
    function send(message) {
      server.stdin.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");
    }
    function request(method, params) {
      const id = ++lastId;
      send({ id, method, params });
      return new Promise((resolve) => waiting.set(id, resolve));
    }

    (async () => {
      await request("initialize", {
        protocolVersion: "2025-06-18",
        capabilities: {},
        clientInfo: { name: "browser-offline", version: "1" },
      });
      send({ method: "notifications/initialized" });
      const { result: listed } = await request("tools/list", {});
      console.log("tools: " + listed.tools.map((tool) => tool.name).join(" "));
      const { result: navigated } = await request("tools/call", {
        name: "browser_navigate",
        arguments: { url },
      });
      console.log(navigated.content.map((item) => item.text).join("\n"));
      await request("tools/call", { name: "browser_close", arguments: {} });
      server.kill();
      if (navigated.isError) process.exit(1);
    })().catch((error) => {
      console.error(error);
      server.kill();
      process.exit(1);
    });
  '';

  # Edge is not installed: failing on msedge shows the config reached the server.
  edgeConfig = pkgs.writeText "edge.json" (
    builtins.toJSON {
      browser = {
        browserName = "chromium";
        launchOptions.channel = "msedge";
      };
    }
  );

  # bbot 3.1.0's default web.user_agent (bbot/defaults.yml).
  bbotUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/119.0.0.0 Safari/537.36 Edg/119.0.2151.97";
in
pkgs.testers.runNixOSTest {
  name = "browser-offline";

  nodes.machine = {
    virtualisation.memorySize = 2048;
    virtualisation.cores = 2;

    environment.systemPackages = [
      playwright
    ]
    ++ (with pkgs; [
      gowitness
      nodejs
      sqlite
    ]);
    environment.variables.PLAYWRIGHT_BROWSERS_PATH = "${playwright-browsers}";

    services.nginx = {
      enable = true;
      virtualHosts.localhost.root = site;
    };

    users.users.alice.isNormalUser = true;
    # gowitness's own user, whose caches are cold on its first screenshot.
    users.users.bbot.isNormalUser = true;
  };

  testScript = ''
    import shlex

    def run(command, user="alice"):
        return machine.succeed(f"su - {user} -c " + shlex.quote(command))

    machine.wait_for_unit("nginx.service")
    machine.wait_for_open_port(80)

    with subtest("each copy of playwright-core launches the Chromium builds it expects"):
        cores = machine.succeed(
            "find ${playwright} -type d -path '*/node_modules/playwright-core'"
        ).split()
        assert cores
        for core in cores:
            output = run(f"node ${launch} {core} ${url}")
            print(f"{core}:\n{output}", end="")
            assert output.count(": ${title}\n") == 2, output

    with subtest("playwright-mcp lists its tools and reads the title over stdio"):
        output = run("node ${mcpClient} ${url} playwright-mcp --headless --browser chromium")
        print("\n".join(line for line in output.splitlines() if "Page URL" in line or "Page Title" in line))
        assert "browser_navigate" in output, output
        assert "Page Title: ${title}" in output, output

    with subtest("a browser chosen in playwright-mcp's config file reaches it"):
        output = machine.fail(
            "su - alice -c "
            + shlex.quote("node ${mcpClient} ${url} playwright-mcp --headless --config ${edgeConfig}")
        )
        assert "msedge" in output, output

    with subtest("playwright-cli"):
        run("playwright-cli --help")
        run("playwright-cli open ${url}")
        output = run("playwright-cli eval document.title")
        print(f"playwright-cli eval document.title:\n{output}", end="")
        assert "${title}" in output, output
        run("playwright-cli close")

    with subtest("without PLAYWRIGHT_BROWSERS_PATH"):
        output = run("env -u PLAYWRIGHT_BROWSERS_PATH node ${mcpClient} ${url} playwright-mcp --headless --browser chromium")
        assert "Page Title: ${title}" in output, output

    with subtest("gowitness, run as bbot runs it, takes a screenshot"):
        # The headless shell: with Chromium, its first screenshot in a fresh VM often timed out.
        # bbot/modules/gowitness.py: setup() refuses a chrome_path whose
        # --version fails, then construct_command() with the module defaults.
        chrome = machine.succeed("ls ${playwright-browsers}/chromium_headless_shell-*/*/chrome-headless-shell").split()[-1]
        run(f"{chrome} --version", user="bbot")
        threads = min(20, 2 * int(run("nproc", user="bbot")))
        command = [
            "gowitness", "scan",
            "--chrome-path", chrome,
            "--write-db", "--write-db-uri", "sqlite://gowitness.sqlite3",
            "--screenshot-path", "screenshots",
            "--chrome-user-agent", "${bbotUserAgent}",
            "--chrome-window-x", "1440", "--chrome-window-y", "900",
            "--threads", str(threads),
            "--timeout", "10",
            "file", "-f", "-",
        ]
        run("echo ${url} | " + shlex.join(command), user="bbot")
        output = run("sqlite3 gowitness.sqlite3 'select title from results'", user="bbot")
        print(f"gowitness title: {output.strip()}")
        assert output.strip() == "${title}", output
        run("ls screenshots/*.jpeg", user="bbot")
  '';
}
