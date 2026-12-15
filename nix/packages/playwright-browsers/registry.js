// Asks copies of playwright-core which browser builds they use (`list`), or
// checks PLAYWRIGHT_BROWSERS_PATH holds exactly those (`check`), through their
// internal lib/coreBundle.js, as nixpkgs' browser-downloads-test.js does.
"use strict";

const fs = require("fs");
const path = require("path");

// What `playwright install chromium` installs.
const names = ["chromium", "chromium-headless-shell", "ffmpeg"];

function builds(core) {
  const { version } = require(path.join(core, "package.json"));
  const { registry } = require(path.join(core, "lib", "coreBundle.js")).registry;
  return names.map((name) => {
    const executable = registry.findExecutable(name);
    return {
      core: `${core} (${version})`,
      executable,
      build: {
        name,
        revision: executable.revision,
        ...(executable.browserVersion && { browserVersion: executable.browserVersion }),
        directory: path.basename(executable.directory),
        executable: path.relative(executable.directory, executable.executablePath()),
        urls: executable.downloadURLs,
      },
    };
  });
}

// Copies of different versions can list different mirrors for one build.
function mergeBuilds(buildLists) {
  const byDirectory = new Map();
  for (const build of buildLists.flat()) {
    const seen = byDirectory.get(build.directory);
    if (!seen) {
      byDirectory.set(build.directory, build);
      continue;
    }
    const { urls, ...rest } = build;
    const { urls: seenUrls, ...seenRest } = seen;
    if (JSON.stringify(rest) !== JSON.stringify(seenRest))
      return {
        ok: false,
        error: `copies disagree on ${build.directory}: ${JSON.stringify(seenRest)}, ${JSON.stringify(rest)}`,
      };
    byDirectory.set(build.directory, { ...seen, urls: [...new Set([...seenUrls, ...urls])] });
  }
  const sorted = [...byDirectory.keys()].sort().map((directory) => byDirectory.get(directory));
  return { ok: true, builds: sorted };
}

function unusedEntries(entries, usedDirectories) {
  return entries.filter((entry) => !usedDirectories.has(entry));
}

function check(root, cores) {
  const expected = cores.flatMap(builds);
  const used = new Set(expected.map(({ executable }) => path.basename(executable.directory)));
  const found = [];
  const problems = [];
  for (const { core: label, executable } of expected) {
    let file;
    try {
      file = executable.executablePathOrDie("javascript");
      fs.accessSync(file, fs.constants.X_OK);
    } catch (error) {
      problems.push(`${label}: ${error.message}`);
      continue;
    }
    if (path.dirname(executable.directory) !== root) {
      problems.push(`${label} looks for ${executable.name} outside ${root}: ${file}`);
      continue;
    }
    found.push(`${label}: ${executable.name} -> ${file}`);
  }
  const unused = unusedEntries(fs.readdirSync(root), used);
  if (unused.length) problems.push(`no playwright-core copy uses ${unused.join(", ")}`);
  return { found, problems };
}

const [mode, ...cores] = process.argv.slice(2);
if (!cores.length || !["list", "check"].includes(mode)) {
  console.error("usage: registry.js list|check <playwright-core>...");
  process.exit(2);
}

// Set before any coreBundle.js loads, as that fixes the host platform.
// ubuntu24.04-x64 is Playwright's fallback for unknown Linux distributions.
process.env.PLAYWRIGHT_HOST_PLATFORM_OVERRIDE = "ubuntu24.04-x64";
// Playwright's own download hosts; npm config variables can name others too.
for (const name of Object.keys(process.env))
  if (/^(npm_config_|npm_package_config_)?playwright_(\w+_)?download_host$/i.test(name))
    delete process.env[name];

if (mode === "list") {
  const merged = mergeBuilds(cores.map((core) => builds(core).map(({ build }) => build)));
  if (!merged.ok) {
    console.error(merged.error);
    process.exit(1);
  }
  process.stdout.write(JSON.stringify(merged.builds, null, 2) + "\n");
} else {
  const root = process.env.PLAYWRIGHT_BROWSERS_PATH;
  if (!root) {
    console.error("PLAYWRIGHT_BROWSERS_PATH is not set");
    process.exit(1);
  }
  const { found, problems } = check(root, cores);
  for (const line of found) console.log(line);
  for (const problem of problems) console.error(problem);
  if (problems.length) process.exit(1);
}
