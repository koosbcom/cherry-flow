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


def reject_constant(name):
    raise ValueError(f"{name} is not allowed in JSON")


def load(path):
    try:
        text = Path(path).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as error:
        raise Unreadable(f"{path}: cannot read the file ({error.__class__.__name__}).") from None
    try:
        data = json.loads(text, parse_constant=reject_constant)
    except json.JSONDecodeError as error:
        raise Unreadable(f"{path}: not valid JSON (line {error.lineno}, column {error.colno}: {error.msg}).") from None
    except ValueError as error:
        raise Unreadable(f"{path}: not valid JSON ({error}).") from None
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
    """Yields the resolved path of every *.json under the contract folders, once each.

    A symlink counts only when its target is itself inside a contract folder, so a link cannot pull in an
    outside template, and an alias of a kit template is the same file, not a second exporter."""
    bases = [(root / rel).resolve() for rel in EXPORT_DIRS if (root / rel).is_dir()]
    seen = set()
    for base in bases:
        for path in sorted(p for p in base.rglob("*.json") if "node_modules" not in p.parts):
            real = path.resolve()
            if real in seen or not real.is_file() or not any(real.is_relative_to(b) for b in bases):
                continue
            seen.add(real)
            yield real


def is_template(data):
    return isinstance(data, dict) and isinstance(data.get("Resources"), dict)


def exports_by_file(paths):
    """Maps export name -> sorted list of the distinct (resolved) files that export it."""
    found = {}
    for path in paths:
        try:
            data = load(path)
        except Unreadable:
            continue
        if not is_template(data):
            continue
        real = Path(path).resolve()
        for _, name in exports_of(data):
            if isinstance(name, str):
                found.setdefault(name, set()).add(real)
    return {name: sorted(files) for name, files in found.items()}


def known_exports(root):
    """The catalog imports resolve against: templates in the contract folders only.

    A template outside those folders never counts as an exporter, even when it is given on the command line."""
    return exports_by_file(template_paths(root))


def constant_list(node):
    """The list of strings a value always resolves to: a literal list of constants, or Fn::Split over a constant."""
    if isinstance(node, list):
        items = [constant_string(item) for item in node]
        return None if any(item is None for item in items) else items
    if isinstance(node, dict) and len(node) == 1 and "Fn::Split" in node:
        argument = node["Fn::Split"]
        if isinstance(argument, list) and len(argument) == 2 and isinstance(argument[0], str) and argument[0]:
            text = constant_string(argument[1])
            return None if text is None else text.split(argument[0])
    return None


def constant_string(node):
    """The string a value always resolves to, without deploying: a literal, or Fn::Sub / Fn::Join / Fn::Select
    over constants.

    Returns None when the value depends on a parameter, a resource or a pseudo parameter."""
    if isinstance(node, str):
        return node
    if not isinstance(node, dict) or len(node) != 1:
        return None
    (function, argument), = node.items()
    if function == "Fn::Join":
        if not (isinstance(argument, list) and len(argument) == 2 and isinstance(argument[0], str)):
            return None
        parts = constant_list(argument[1])
        return None if parts is None else argument[0].join(parts)
    if function == "Fn::Select":
        if not (isinstance(argument, list) and len(argument) == 2):
            return None
        index = argument[0]
        if isinstance(index, str):
            # Only ASCII 0-9: str.isdigit() also accepts characters such as "²" that int() rejects.
            if not (index.isascii() and index.isdigit()):
                return None
            try:
                index = int(index)
            except ValueError:
                return None
        if not isinstance(index, int) or isinstance(index, bool) or index < 0:
            return None
        items = constant_list(argument[1])
        return items[index] if items is not None and index < len(items) else None
    if function == "Fn::Sub":
        if isinstance(argument, str):
            text, values = argument, {}
        elif (isinstance(argument, list) and len(argument) == 2 and isinstance(argument[0], str)
              and isinstance(argument[1], dict)):
            text, values = argument
        else:
            return None
        out = []
        for piece in re.split(r"(\$\{[^}]*\})", text):
            if piece.startswith("${!"):
                out.append("${" + piece[3:])
            elif piece.startswith("${"):
                value = constant_string(values.get(piece[2:-1]))
                if value is None:
                    return None
                out.append(value)
            else:
                out.append(piece)
        return "".join(out)
    return None


def check_template(path, template, exports, defined):
    problems = []
    params = set(section(template, "Parameters"))
    resources = section(template, "Resources")
    names = params | set(resources) | PSEUDO
    rule_names = params | PSEUDO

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
        if "DependsOn" in resource:
            depends = resource["DependsOn"]
            targets = [depends] if isinstance(depends, str) else depends
            if not isinstance(targets, list) or not all(isinstance(t, str) for t in targets):
                say(f"Resources.{logical_id}.DependsOn must be a resource name or a list of resource names, "
                    f"not {depends!r}.")
                continue
            for target in targets:
                if target not in resources:
                    say(f"Resources.{logical_id}.DependsOn names {target!r}, which is not a resource.")

    for where, function, argument in walk({k: template[k] for k in ("Resources", "Outputs", "Conditions", "Rules")
                                           if k in template}, ""):
        where = where.lstrip(".")
        if function == "Ref":
            if where.startswith("Rules"):
                if not isinstance(argument, str) or argument not in rule_names:
                    say(f"Ref {argument!r} in {where} points to no parameter (Rules can only use parameters).")
            elif not isinstance(argument, str) or argument not in names:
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
            name = constant_string(argument)
            if name is None:
                say(f"Fn::ImportValue in {where} must be a literal export name (or Fn::Sub / Fn::Join / "
                    f"Fn::Select over constants) so it can be checked.")
            elif name not in exports:
                say(f"Fn::ImportValue {name!r} in {where} is not exported by any template "
                    f"in {' or '.join(EXPORT_DIRS)}.")
            elif len(exports[name]) > 1:
                say(f"Fn::ImportValue {name!r} in {where} is exported by more than one template: "
                    f"{', '.join(str(f) for f in sorted(exports[name]))}.")

    own = {}
    for output_name, name in exports_of(template):
        if not isinstance(name, str):
            say(f"Outputs.{output_name} exports a computed name; use a literal starting with {EXPORT_PREFIX}.")
            continue
        if not name.startswith(EXPORT_PREFIX):
            say(f"Outputs.{output_name} exports {name!r}, which does not start with {EXPORT_PREFIX}.")
        own[name] = own.get(name, 0) + 1
    for name, count in own.items():
        files = set(defined.get(name, [])) | {Path(path).resolve()}
        if count > 1 or len(files) > 1:
            say(f"export {name!r} is defined more than once.")
    return problems


def check(paths, root=DEFAULT_ROOT):
    root = Path(root)
    exports = known_exports(root)
    # Duplicate exports are checked over the contract folders plus every template given, wherever it lives;
    # imports still resolve against the contract folders only.
    defined = exports_by_file(list(template_paths(root)) + [Path(p) for p in paths])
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
        problems.extend(check_template(path, template, exports, defined))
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
