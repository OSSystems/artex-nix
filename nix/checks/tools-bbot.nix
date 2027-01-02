# bbot as BaaRai/ARTEX v0.7.3.1 runs it, in a VM: offline, no sudo, a fresh home
# and only coreutils on PATH, so everything else must come from the bbot package.
{ pkgs, perSystem, ... }:
let
  inherit (pkgs) lib;

  bbot = perSystem.self.bbot;

  # nixpkgs lacks kreuzberg and retire.js; bbot runs jadx from its tools dir, and jadx adds ~1.5 GiB.
  notProvided = [
    "jadx"
    "kreuzberg"
    "retirejs"
  ];

  programs = [
    "7z"
    "bzip2"
    "fingerprintx"
    "git"
    "gowitness"
    "gzip"
    "legba"
    "masscan"
    "medusa"
    "nuclei"
    "tar"
    "trajan"
    "trufflehog"
    "xz"
  ];

  toolVersions = with pkgs; {
    fingerprintx = fingerprintx.version;
    gowitness = gowitness.version;
    legba = legba.version;
    nuclei = nuclei.version;
    trajan = trajan.version;
    trufflehog = trufflehog.version;
  };

  olderThanPin = {
    legba = "accepts bbot's flags and output format";
  };

  # Module dependencies only: nixpkgs' build checks bbot's own, less those it relaxes.
  aboveRange = {
    aio-pika = "has the calls the rabbitmq output makes: connect_robust, channel, declare_queue, default_exchange.publish and Message";
    aiokafka = "has the calls the kafka output makes: AIOKafkaProducer(bootstrap_servers=), start, send_and_wait and stop";
    markdown = "has the one call the web_report output makes: markdown.markdown(text)";
    wafw00f = "has the calls the module makes: WAFW00F(url, followredirect=False), identwaf, genericdetect and knowledge";
  };

  # A bbot module, so the checks see bbot's own Python environment, PATH and module loader.
  nixdepsModule = pkgs.writeText "nixdeps.py" ''
    import importlib
    import importlib.metadata
    import importlib.util
    import tempfile

    from packaging.requirements import Requirement
    from packaging.specifiers import SpecifierSet
    from packaging.utils import canonicalize_name
    from packaging.version import Version

    from bbot.modules.base import BaseModule

    NOT_PROVIDED = ${builtins.toJSON notProvided}
    PROGRAMS = ${builtins.toJSON programs}
    TOOL_VERSIONS = ${builtins.toJSON toolVersions}
    OLDER_THAN_PIN = ${builtins.toJSON olderThanPin}
    ABOVE_RANGE = ${builtins.toJSON aboveRange}


    def covered(preloaded, not_provided):
        return [
            (name, module)
            for name, module in sorted(preloaded.items())
            if not module.get("custom") and name not in not_provided
        ]


    def import_names(distributions):
        pairs = [
            (canonicalize_name(distribution), name)
            for name, names in distributions.items()
            if not name.startswith("_")
            for distribution in names
        ]
        return {distribution: [name for d, name in pairs if d == distribution] for distribution, _ in pairs}


    def pin_problems(versions, pins, older_than_pin):
        return [
            f"module {name}: the package has {version}, older than bbot's pin {pins[name]}"
            if older
            else f"module {name}: {version} is no longer older than bbot's pin {pins[name]}"
            f" (exception: {older_than_pin[name]})"
            for name, version in sorted(versions.items())
            for older in [Version(version) < Version(pins[name])]
            if older != (name in older_than_pin)
        ]


    def crossed(specifier, version):
        if specifier.operator in (">", ">="):
            return "below"
        if specifier.operator in ("<", "<="):
            return "above"
        if specifier.operator in ("~=", "=="):
            return "below" if version < Version(specifier.version.removesuffix(".*")) else "above"
        return None


    def range_problems(name, version, specifiers, above_range):
        version = Version(version)
        rejected = [
            (crossed(specifier, version), specifier)
            for specifier in sorted(SpecifierSet(specifiers), key=str)
            if not specifier.contains(version, prereleases=True)
        ]
        exception = above_range.get(canonicalize_name(name))
        return [
            f"{name} {version} is older than {specifier}" if side == "below" else f"{name} {version} is excluded by {specifier}"
            for side, specifier in rejected
            if side != "above"
        ] + [
            f"{name} {version} is above {specifiers}"
            if above
            else f"{name} {version} is no longer above {specifiers or 'its range'} (exception: {exception})"
            for above in [any(side == "above" for side, _ in rejected)]
            if above != (exception is not None)
        ]


    def unused_exceptions(above_range, requirements):
        required = {canonicalize_name(Requirement(spec).name) for spec in requirements}
        return [
            f"{name} is a known exception, but no covered module requires it (exception: {reason})"
            for name, reason in sorted(above_range.items())
            if name not in required
        ]


    def extra_requirements(requires, extras):
        return [
            requirement
            for requirement in map(Requirement, requires)
            if requirement.marker
            and any(requirement.marker.evaluate({"extra": extra}) for extra in extras)
            and not requirement.marker.evaluate({"extra": ""})
        ]


    def module_problems(name, module, names, above_range):
        """Importing the module is not enough: some import their requirements only in setup or on use."""
        problems = []
        try:
            importlib.import_module(f"{module['namespace']}.{name}")
        except Exception as e:
            problems.append(f"module {name}: {e!r}")
        for spec in module["deps"]["pip"]:
            problems += [f"module {name}: {p}" for p in requirement_problems(Requirement(spec), names, above_range)]
        return problems


    def requirement_problems(requirement, names, above_range):
        try:
            distribution = importlib.metadata.distribution(requirement.name)
        except importlib.metadata.PackageNotFoundError:
            return [f"{requirement} is not installed"]
        problems = range_problems(requirement.name, distribution.version, str(requirement.specifier), above_range)
        for name in names.get(canonicalize_name(requirement.name), []):
            # Some distributions declare names they do not install, like aiomysql's "dist".
            if importlib.util.find_spec(name) is None:
                continue
            try:
                importlib.import_module(name)
            except Exception as e:
                problems.append(f"import {name}: {e!r}")
        for dependency in extra_requirements(distribution.requires or [], requirement.extras):
            problems += requirement_problems(dependency, names, above_range)
        return problems


    class nixdeps(BaseModule):
        watched_events = ["DNS_NAME"]
        produced_events = []
        flags = ["passive", "safe"]
        meta = {
            "description": "Check that the module dependencies are installed and work",
            "created_date": "2026-12-15",
            "author": "@artex-nix",
        }

        async def setup(self):
            preloaded = self.scan.preset.module_loader.preloaded()
            modules = covered(preloaded, NOT_PROVIDED)
            names = import_names(importlib.metadata.packages_distributions())
            pins = {name: preloaded[name]["config"]["version"] for name in TOOL_VERSIONS}
            requirements = [spec for _, module in modules for spec in module["deps"]["pip"]]
            problems = (
                self.orjson_problems()
                + [p for name, module in modules for p in module_problems(name, module, names, ABOVE_RANGE)]
                + unused_exceptions(ABOVE_RANGE, requirements)
                + [f"{program} is not on PATH" for program in PROGRAMS if not self.helpers.which(program)]
                + pin_problems(TOOL_VERSIONS, pins, OLDER_THAN_PIN)
                + await self.trufflehog_problems()
            )
            if problems:
                return False, "; ".join(problems)
            for name, reason in sorted(OLDER_THAN_PIN.items()):
                self.info(f"known exception, {name} older than bbot's pin: {reason}")
            for name, reason in sorted(ABOVE_RANGE.items()):
                self.info(f"known exception, {name} above its module's range: {reason}")
            self.success(
                f"module dependencies present ({len(modules)} modules, {len(requirements)} Python requirements, "
                f"{len(PROGRAMS)} programs, {len(TOOL_VERSIONS)} tool versions, the trufflehog command)"
            )
            return True

        def orjson_problems(self):
            try:
                import meteorjson
                import orjson
            except ImportError as e:
                return [repr(e)]
            if orjson is not meteorjson:
                return [f"orjson is {orjson.__file__}, not meteorjson"]
            return []

        async def trufflehog_problems(self):
            """The module's setup never runs trufflehog, so a dry run alone would miss a command it rejects."""
            module = self.scan.preset.module_loader.load_module("trufflehog")(self.scan)
            await module.setup_deps()
            await module.setup()
            commands = []

            async def run_process_live(command, **kwargs):
                commands.append(command)
                return
                yield

            module.run_process_live = run_process_live
            with tempfile.TemporaryDirectory() as empty:
                async for _ in module.execute_trufflehog("filesystem", path=empty):
                    pass
                [command] = commands
                result = await self.helpers.run(command)
            if result.returncode:
                return [f"{' '.join(command)} exited with {result.returncode}: {result.stderr.strip()}"]
            return []
  '';

  nixdepsTests = pkgs.writeText "test_nixdeps.py" ''
    import unittest

    from nixdeps import covered, extra_requirements, import_names, pin_problems, range_problems, unused_exceptions


    class PinProblems(unittest.TestCase):
        def test_older_than_the_pin(self):
            self.assertEqual(
                pin_problems({"legba": "0.11.0"}, {"legba": "1.1.1"}, {}),
                ["module legba: the package has 0.11.0, older than bbot's pin 1.1.1"],
            )

        def test_older_than_the_pin_as_an_exception(self):
            self.assertEqual(pin_problems({"legba": "0.11.0"}, {"legba": "1.1.1"}, {"legba": "takes the flags"}), [])

        def test_not_older_than_the_pin(self):
            self.assertEqual(pin_problems({"nuclei": "3.11.1"}, {"nuclei": "3.11.1"}, {}), [])

        def test_an_exception_no_longer_older_says_why_it_was_one(self):
            self.assertEqual(
                pin_problems({"legba": "1.1.1"}, {"legba": "1.1.1"}, {"legba": "takes the flags"}),
                ["module legba: 1.1.1 is no longer older than bbot's pin 1.1.1 (exception: takes the flags)"],
            )

        def test_versions_compare_as_versions_not_text(self):
            self.assertEqual(pin_problems({"nuclei": "3.10.0"}, {"nuclei": "3.9.0"}, {}), [])


    class RangeProblems(unittest.TestCase):
        def test_older_than_the_floor(self):
            self.assertEqual(range_problems("baddns", "2.4.0", "~=2.5.0", {}), ["baddns 2.4.0 is older than ~=2.5.0"])

        def test_at_the_floor(self):
            self.assertEqual(range_problems("baddns", "2.5.0", "~=2.5.0", {}), [])

        def test_above_the_range(self):
            self.assertEqual(range_problems("baddns", "2.6.0", "~=2.5.0", {}), ["baddns 2.6.0 is above ~=2.5.0"])

        def test_above_the_range_as_an_exception(self):
            self.assertEqual(range_problems("aio_pika", "10.2.3", "~=9.5.0", {"aio-pika": "has the calls"}), [])

        def test_an_exception_back_inside_says_why_it_was_one(self):
            self.assertEqual(
                range_problems("aio_pika", "9.5.7", "~=9.5.0", {"aio-pika": "has the calls"}),
                ["aio_pika 9.5.7 is no longer above ~=9.5.0 (exception: has the calls)"],
            )

        def test_an_exception_does_not_cover_the_floor(self):
            self.assertEqual(
                range_problems("aio_pika", "9.4.0", "~=9.5.0", {"aio-pika": "has the calls"}),
                ["aio_pika 9.4.0 is older than ~=9.5.0", "aio_pika 9.4.0 is no longer above ~=9.5.0 (exception: has the calls)"],
            )

        def test_an_upper_bound(self):
            self.assertEqual(range_problems("websockets", "17.0.1", "<17,>=14", {}), ["websockets 17.0.1 is above <17,>=14"])

        def test_a_wildcard(self):
            self.assertEqual(range_problems("tabulate", "0.10.0", "==0.8.*", {}), ["tabulate 0.10.0 is above ==0.8.*"])

        def test_an_exclusion_is_not_a_floor(self):
            self.assertEqual(range_problems("greenlet", "0.4.16", "!=0.4.17", {}), [])

        def test_an_excluded_version(self):
            self.assertEqual(range_problems("greenlet", "0.4.17", "!=0.4.17", {}), ["greenlet 0.4.17 is excluded by !=0.4.17"])

        def test_no_specifier(self):
            self.assertEqual(range_problems("numpy", "2.5.4", "", {}), [])

        def test_versions_compare_as_versions_not_text(self):
            self.assertEqual(range_problems("pymongo", "4.9", ">=4.15", {}), ["pymongo 4.9 is older than >=4.15"])


    class UnusedExceptions(unittest.TestCase):
        def test_an_exception_no_module_requires(self):
            self.assertEqual(
                unused_exceptions({"markdown": "one call"}, ["aiokafka~=0.12.0"]),
                ["markdown is a known exception, but no covered module requires it (exception: one call)"],
            )

        def test_an_exception_a_module_requires_by_another_spelling(self):
            self.assertEqual(unused_exceptions({"aio-pika": "has the calls"}, ["aio_pika~=9.5.0"]), [])


    class ExtraRequirements(unittest.TestCase):
        requires = [
            "sqlalchemy<2.1.0,>=2.0.14",
            'typing-extensions; python_version >= "3.8"',
            'greenlet; extra == "asyncio"',
            'pytest; extra == "test"',
        ]

        def test_what_an_extra_adds(self):
            self.assertEqual([r.name for r in extra_requirements(self.requires, ["asyncio"])], ["greenlet"])

        def test_nothing_without_extras(self):
            self.assertEqual(extra_requirements(self.requires, []), [])


    class Covered(unittest.TestCase):
        def test_leaves_out_custom_modules_and_those_not_provided(self):
            preloaded = {
                "nuclei": {"deps": {"pip": []}},
                "jadx": {"deps": {"pip": []}},
                "nixdeps": {"custom": True, "deps": {"pip": []}},
                "baddns": {"deps": {"pip": ["baddns~=2.1"]}},
            }
            self.assertEqual([name for name, _ in covered(preloaded, ["jadx"])], ["baddns", "nuclei"])


    class ImportNames(unittest.TestCase):
        def test_groups_public_names_by_canonical_distribution(self):
            distributions = {
                "yaml": ["PyYAML"],
                "_yaml": ["PyYAML"],
                "aiomysql": ["aiomysql"],
                "dist": ["aiomysql"],
                "google": ["protobuf", "googleapis-common-protos"],
            }
            self.assertEqual(
                import_names(distributions),
                {
                    "pyyaml": ["yaml"],
                    "aiomysql": ["aiomysql", "dist"],
                    "protobuf": ["google"],
                    "googleapis-common-protos": ["google"],
                },
            )
  '';

  # Unit tests without the VM: nix build .#checks.x86_64-linux.tools-bbot.nixdeps
  nixdeps =
    pkgs.runCommand "bbot-module-nixdeps"
      {
        nativeBuildInputs = with pkgs; [ (python3.withPackages (_: bbot.dependencies)) ];
      }
      ''
        mkdir $out
        cp ${nixdepsModule} $out/nixdeps.py
        cp ${nixdepsTests} test_nixdeps.py
        export HOME=$TMPDIR PYTHONDONTWRITEBYTECODE=1
        PYTHONPATH=${bbot}/${pkgs.python3.sitePackages}:$out python3 -m unittest -v test_nixdeps
      '';

  preset = pkgs.writeText "bbot-preset-nixdeps.yml" ''
    module_dirs:
      - ${nixdeps}
  '';

  # Not in upstream's image test: modules with dependencies whose setup works offline.
  offlineModules = [
    "baddns"
    "badsecrets"
    "fingerprintx"
    "legba"
    "trufflehog"
  ];
in
pkgs.testers.runNixOSTest {
  name = "tools-bbot";

  passthru = { inherit nixdeps; };

  nodes.machine = {
    # Like the upstream images: no sudo, and a user of its own.
    security.sudo.enable = false;
    users.users.scan = {
      isNormalUser = true;
      uid = 10001;
    };
    # bbot's DNS client needs a resolver in /etc/resolv.conf; nothing answers here.
    networking.nameservers = [ "127.0.0.1" ];
    virtualisation.memorySize = 2048;
  };

  testScript = ''
    import re
    import shlex

    with open("${perSystem.self.artex.src}/Dockerfile") as dockerfile:
        (image_test,) = set(re.findall(r"bbot --dry-run .* -m (\S+)", dockerfile.read()))
    # gowitness needs Chromium, and retirejs network access.
    image_modules = ",".join(m for m in image_test.split(",") if m not in ("gowitness", "retirejs"))

    machine.wait_for_unit("multi-user.target")


    def bbot(run, *args):
        home = f"/tmp/{run}"
        machine.succeed(f"install -d -o scan -g users {home}")
        command = shlex.join(["${lib.getExe bbot}", *args, "--dry-run", "--no-color"])
        status, output = machine.execute(
            f"cd {home} && runuser -u scan -- env -i HOME={home} PATH=${pkgs.coreutils}/bin "
            f"{command} </dev/null 2>&1"
        )
        print(output)
        assert status == 0, f"bbot exited with {status}"
        for marker in ("Installing", "[ERRR]", "[CRIT]"):
            assert marker not in output, f"{marker} in bbot's output"
        return output


    with subtest("--no-deps, as the bbot-recon skill runs bbot"):
        output = bbot(
            "skill",
            "-p", "${preset}",
            "-t", "example.com",
            "-m", f"nixdeps,{image_modules},${lib.concatStringsSep "," offlineModules}",
            "-om", "json,txt", "-o", "bbot-output", "-n", "skill", "-y", "--no-deps",
        )
        assert "[SUCC] nixdeps: module dependencies present" in output

    with subtest("without --no-deps, as upstream's image test runs bbot"):
        bbot("default", "-t", "example.com", "-m", image_modules)
  '';
}
