"""The image that the last stage of a Dockerfile describes: its configuration, as JSON in
config.json, and the lines it adds to /etc/passwd and /etc/group."""

import json
import re
import shlex
import sys
from argparse import ArgumentParser

from dockerfile_parse import DockerfileParser

dockerfile, build_args, out = sys.argv[1], json.loads(sys.argv[2]), sys.argv[3]
parser = DockerfileParser(fileobj=open(dockerfile, "rb"), build_args=build_args)
config = {"Env": dict(parser.envs), "Labels": parser.labels}
accounts = {"passwd": "", "group": ""}


def require(condition):
    """Stop at a form that upstream's Dockerfiles do not use, rather than misread it."""
    if not condition:
        sys.exit(f"{dockerfile}: {step['content'].strip()}: not handled")


options = ArgumentParser()
options.add_argument("-u", "--uid", type=int)
options.add_argument("-g", "--gid", type=int, required=True)
options.add_argument("-d", "--home-dir")
options.add_argument("-s", "--shell")
options.add_argument("-m", "--no-create-home", action="store_true")
options.add_argument("name")

stages = [i for i, step in enumerate(parser.structure) if step["instruction"] == "FROM"]
for step in parser.structure[stages[-1] + 1 :]:
    value = step["value"]
    # The parser expands variables only in ENV and LABEL.
    require(step["instruction"] in ("ARG", "COPY", "COMMENT", "ENV", "LABEL", "RUN") or "$" not in value)
    match step["instruction"]:
        case "USER":
            config["User"] = value
        case "WORKDIR":
            require(value.startswith("/"))
            config["WorkingDir"] = value
        case "ENTRYPOINT":
            config["Entrypoint"] = json.loads(value)
        case "CMD":
            config["Cmd"] = json.loads(value)
        case "VOLUME":
            config.setdefault("Volumes", {}).update({path: {} for path in json.loads(value)})
        case "EXPOSE":
            require(all(port.isdigit() for port in value.split()))
            config.setdefault("ExposedPorts", {}).update({f"{port}/tcp": {} for port in value.split()})
        case "RUN":
            require(not re.search(r"\b(adduser|addgroup|usermod|groupmod)\b", value))
            for tool, args in re.findall(r"\b(useradd|groupadd) ([^;&]*)", value):
                a = options.parse_args(shlex.split(args))
                if tool == "groupadd":
                    accounts["group"] += f"{a.name}:x:{a.gid}:\n"
                else:
                    require(a.uid is not None and a.home_dir and a.shell)
                    accounts["passwd"] += f"{a.name}:x:{a.uid}:{a.gid}::{a.home_dir}:{a.shell}\n"
        case "ARG" | "COPY" | "COMMENT" | "ENV" | "LABEL":
            pass
        case _:
            require(False)

for name, text in {**accounts, "config.json": json.dumps(config)}.items():
    with open(f"{out}/{name}", "w") as file:
        file.write(text)
