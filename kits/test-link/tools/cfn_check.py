#!/usr/bin/env python3
"""Local check of the test-link CloudFormation templates (JSON), standard library only, no AWS account.

Usage: cfn_check.py [--root DIR] <template.json>...

Exits 1 with one sentence per problem when a template is not valid JSON, when Ref, Fn::GetAtt, Fn::Sub or
DependsOn name a parameter or resource that does not exist, when Fn::ImportValue names an export that no template
under kits/test-link or samples/test-link-app makes, when an export repeats or lacks the CherryPreview- prefix,
or when a resource has DeletionPolicy Retain or a type outside AWS::. The real validate-template runs elsewhere.
"""

import json
import re
import sys
from pathlib import Path

DEFAULT_ROOT = Path(__file__).resolve().parents[3]
EXPORT_DIRS = ("kits/test-link", "samples/test-link-app")
EXPORT_PREFIX = "CherryPreview-"
PSEUDO = {
    "AWS::AccountId", "AWS::NotificationARNs", "AWS::NoValue", "AWS::Partition",
    "AWS::Region", "AWS::StackId", "AWS::StackName", "AWS::URLSuffix",
}
SUB_VAR = re.compile(r"\$\{([^}]*)\}")


class Unreadable(Exception):
    pass


def load(path):
    try:
        text = Path(path).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as error:
        raise Unreadable(f"{path}: cannot read the file ({error.__class__.__name__}).") from None
    try:
        data = json.loads(text)
    except json.JSONDecodeError as error:
        raise Unreadable(f"{path}: not valid JSON (line {error.lineno}, column {error.colno}: {error.msg}).") from None
    if not isinstance(data, dict):
        raise Unreadable(f"{path}: not a template (the top level must be a JSON object).")
    return data


def section(template, name):
    value = template.get(name, {})
    return value if isinstance(value, dict) else {}


def exports_of(template):
    """Yields (output name, export name or the raw value when it is not a literal string)."""
    for output_name, output in section(template, "Outputs").items():
        if isinstance(output, dict) and isinstance(output.get("Export"), dict):
            yield output_name, output["Export"].get("Name")


def walk(node, where):
    """Yields (where, intrinsic name, argument) for every intrinsic function in the tree."""
    if isinstance(node, dict):
        if len(node) == 1:
            (key, value), = node.items()
            if key == "Ref" or key.startswith("Fn::"):
                yield where, key, value
        for key, value in node.items():
            yield from walk(value, f"{where}.{key}")
    elif isinstance(node, list):
        for index, value in enumerate(node):
            yield from walk(value, f"{where}[{index}]")


def template_paths(root):
    for rel in EXPORT_DIRS:
        base = root / rel
        if base.is_dir():
            yield from sorted(p for p in base.rglob("*.json") if "node_modules" not in p.parts)


def is_template(data):
    return isinstance(data, dict) and isinstance(data.get("Resources"), dict)


def known_exports(root, given):
    """Maps export name -> list of files that export it, over the kit folders plus the given templates."""
    seen = {}
    found = {}
    for path in list(template_paths(root)) + [Path(p) for p in given]:
        real = path.resolve()
        if real in seen:
            continue
        try:
            data = load(path)
        except Unreadable:
            continue
        seen[real] = True
        if not is_template(data):
            continue
        for _, name in exports_of(data):
            if isinstance(name, str):
                found.setdefault(name, []).append(real)
    return found


def check_template(path, template, exports):
    problems = []
    params = set(section(template, "Parameters"))
    resources = section(template, "Resources")
    names = params | set(resources) | PSEUDO

    def say(sentence):
        problems.append(f"{path}: {sentence}")

    for logical_id, resource in resources.items():
        if not isinstance(resource, dict):
            say(f"Resources.{logical_id} is not an object.")
            continue
        kind = resource.get("Type")
        if not isinstance(kind, str) or not kind.startswith("AWS::"):
            say(f"Resources.{logical_id} has type {kind!r}; only types starting with AWS:: are allowed.")
        policy = resource.get("DeletionPolicy")
        if isinstance(policy, str) and policy.startswith("Retain"):
            say(f"Resources.{logical_id} has DeletionPolicy {policy}; preview stacks must delete everything.")
        depends = resource.get("DependsOn", [])
        for target in [depends] if isinstance(depends, str) else depends:
            if target not in resources:
                say(f"Resources.{logical_id}.DependsOn names {target!r}, which is not a resource.")

    for where, function, argument in walk({k: template[k] for k in ("Resources", "Outputs", "Conditions")
                                           if k in template}, ""):
        where = where.lstrip(".")
        if function == "Ref":
            if argument not in names:
                say(f"Ref {argument!r} in {where} points to no parameter or resource.")
        elif function == "Fn::GetAtt":
            target = argument.split(".", 1)[0] if isinstance(argument, str) else (
                argument[0] if isinstance(argument, list) and argument else None)
            if target not in resources:
                say(f"Fn::GetAtt on {target!r} in {where} points to no resource.")
        elif function == "Fn::Sub":
            text, local = (argument, {}) if isinstance(argument, str) else (
                (argument[0], argument[1] if len(argument) > 1 and isinstance(argument[1], dict) else {})
                if isinstance(argument, list) and argument else ("", {}))
            for var in SUB_VAR.findall(text if isinstance(text, str) else ""):
                if var.startswith("!") or var in local:
                    continue
                target = var if var in names else var.split(".", 1)[0]
                if target not in names or (target != var and target not in resources):
                    say(f"Fn::Sub variable ${{{var}}} in {where} points to no parameter or resource.")
        elif function == "Fn::ImportValue":
            if not isinstance(argument, str):
                say(f"Fn::ImportValue in {where} must be a literal export name so it can be checked.")
            elif argument not in exports:
                say(f"Fn::ImportValue {argument!r} in {where} is not exported by any template "
                    f"in {' or '.join(EXPORT_DIRS)}.")

    own = {}
    for output_name, name in exports_of(template):
        if not isinstance(name, str):
            say(f"Outputs.{output_name} exports a computed name; use a literal starting with {EXPORT_PREFIX}.")
            continue
        if not name.startswith(EXPORT_PREFIX):
            say(f"Outputs.{output_name} exports {name!r}, which does not start with {EXPORT_PREFIX}.")
        own[name] = own.get(name, 0) + 1
    for name, count in own.items():
        files = set(exports.get(name, []))
        if count > 1 or len(files) > 1:
            say(f"export {name!r} is defined more than once.")
    return problems


def check(paths, root=DEFAULT_ROOT):
    root = Path(root)
    exports = known_exports(root, paths)
    problems = []
    for path in paths:
        try:
            template = load(path)
        except Unreadable as error:
            problems.append(str(error))
            continue
        if not is_template(template):
            problems.append(f"{path}: not a template (no Resources object).")
            continue
        problems.extend(check_template(path, template, exports))
    return problems


def main(argv):
    args = list(argv)
    root = DEFAULT_ROOT
    if len(args) >= 2 and args[0] == "--root":
        root, args = Path(args[1]), args[2:]
    if not args or any(a.startswith("--") for a in args):
        print("usage: cfn_check.py [--root DIR] <template.json>...", file=sys.stderr)
        return 2
    problems = check(args, root=root)
    for problem in problems:
        print(f"cfn_check: {problem}", file=sys.stderr)
    if problems:
        return 1
    print(f"cfn_check: {len(args)} template(s) OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
