#!/usr/bin/env python3
"""
Cross-reference checker for the Terraform in this repository.

`terraform validate` needs providers downloaded from the registry. This script needs
nothing but a parser, so it runs anywhere -- including in a sandbox with no network.
It catches the mistakes that actually happen when refactoring modules:

  * a module passes an input the module does not declare
  * a module requires an input nobody passes
  * code references var.X where X is never declared
  * code references module.Y.Z where Y or Z does not exist
  * two resources share the same type and name

It is a complement to `terraform validate`, not a replacement -- it knows nothing
about provider schemas, so it cannot tell you an argument name is wrong.
"""

import re
import sys
from pathlib import Path

try:
    import hcl2
except ImportError:
    print("Install the parser first:  pip install python-hcl2")
    sys.exit(2)


def load_dir(path):
    """Parses every .tf file in one directory and merges the blocks together."""
    merged = {}
    for tf_file in sorted(path.glob("*.tf")):
        with open(tf_file) as handle:
            try:
                parsed = hcl2.load(handle)
            except Exception as exc:
                print(f"  PARSE ERROR in {tf_file}: {exc}")
                raise
        for key, blocks in parsed.items():
            merged.setdefault(key, []).extend(blocks)
    return merged


def unquote(name):
    """Strips quotes the parser leaves on block labels, so names compare correctly."""
    return str(name).strip().strip('"').strip("'")


def block_names(blocks):
    """Returns the names of a list of single-key blocks, e.g. variable or output."""
    names = set()
    for block in blocks:
        names.update(unquote(k) for k in block.keys())
    return names


def raw_text(path):
    """All .tf text in a directory, used for reference scanning."""
    return "\n".join(f.read_text() for f in sorted(path.glob("*.tf")))


def check_module(mod_path, findings):
    """Checks that a module only references variables it declares."""
    parsed = load_dir(mod_path)
    declared = block_names(parsed.get("variable", []))
    text = raw_text(mod_path)

    used = set(re.findall(r"\bvar\.([a-zA-Z_][a-zA-Z0-9_]*)", text))
    for name in sorted(used - declared):
        findings.append(f"{mod_path.name}: references var.{name} but never declares it")

    # An unused variable is not an error, but it is usually a leftover from a refactor.
    for name in sorted(declared - used):
        findings.append(f"{mod_path.name}: declares var.{name} but never uses it (warning)")

    return parsed, declared


def check_duplicate_resources(path, findings):
    """Catches two resources sharing a type and name, which Terraform rejects."""
    seen = set()
    for tf_file in sorted(path.glob("*.tf")):
        with open(tf_file) as handle:
            parsed = hcl2.load(handle)
        for kind in ("resource", "data"):
            for block in parsed.get(kind, []):
                for rtype, bodies in block.items():
                    for name in bodies:
                        key = (kind, unquote(rtype), unquote(name))
                        if key in seen:
                            findings.append(
                                f"{path.name}: duplicate {kind} {rtype}.{name}")
                        seen.add(key)


def main():
    root = Path(__file__).resolve().parent.parent / "terraform"
    modules_dir = root / "modules"

    if not root.exists():
        print(f"No terraform directory at {root}")
        return 1

    findings = []
    warnings = []

    # ---- each module on its own ----
    module_info = {}
    print("Checking modules...")
    for mod_path in sorted(p for p in modules_dir.iterdir() if p.is_dir()):
        parsed, declared = check_module(mod_path, findings)
        check_duplicate_resources(mod_path, findings)

        required = set()
        optional = set()
        for block in parsed.get("variable", []):
            for name, body in block.items():
                # A variable with no default must be supplied by the caller.
                if isinstance(body, dict) and "default" in body:
                    optional.add(unquote(name))
                else:
                    required.add(unquote(name))

        module_info[mod_path.name] = {
            "declared": declared,
            "required": required,
            "optional": optional,
            "outputs": block_names(parsed.get("output", [])),
        }
        print(f"  {mod_path.name:16s} {len(declared):2d} inputs, "
              f"{len(module_info[mod_path.name]['outputs']):2d} outputs")

    # ---- the root module ----
    print("\nChecking root module...")
    root_parsed = load_dir(root)
    root_vars = block_names(root_parsed.get("variable", []))
    root_text = raw_text(root)
    check_duplicate_resources(root, findings)

    used_root_vars = set(re.findall(r"\bvar\.([a-zA-Z_][a-zA-Z0-9_]*)", root_text))
    for name in sorted(used_root_vars - root_vars):
        findings.append(f"root: references var.{name} but never declares it")
    for name in sorted(root_vars - used_root_vars):
        warnings.append(f"root: declares var.{name} but never passes it anywhere")

    # ---- module calls ----
    calls = {}
    for block in root_parsed.get("module", []):
        for call_name, body in block.items():
            calls[unquote(call_name)] = body

    for call_name, body in sorted(calls.items()):
        source = unquote(body.get("source", ""))
        mod_name = source.rsplit("/", 1)[-1]
        if mod_name not in module_info:
            findings.append(f"root: module {call_name} points at unknown source {source}")
            continue

        info = module_info[mod_name]
        # Meta-arguments are not module inputs, and __is_block__ / __comments__ are
        # bookkeeping keys the parser adds rather than anything written in the file.
        meta = {"source", "depends_on", "count", "for_each", "providers",
                "__is_block__", "__comments__", "__start_line__", "__end_line__"}
        passed = {unquote(k) for k in body.keys()} - meta

        for name in sorted(passed - info["declared"]):
            findings.append(
                f"root: module {call_name} passes '{name}', which {mod_name} does not declare")

        for name in sorted(info["required"] - passed):
            findings.append(
                f"root: module {call_name} is missing required input '{name}'")

        print(f"  module.{call_name:16s} -> {mod_name:16s} "
              f"{len(passed)} inputs passed")

    # ---- module output references ----
    all_text = root_text + "\n" + "\n".join(raw_text(p) for p in modules_dir.iterdir()
                                            if p.is_dir())
    for call_name, attr in re.findall(r"\bmodule\.([a-zA-Z_][\w]*)\.([a-zA-Z_][\w]*)", all_text):
        if call_name not in calls:
            findings.append(f"reference to module.{call_name} which is not declared")
            continue
        mod_name = unquote(calls[call_name].get("source", "")).rsplit("/", 1)[-1]
        if mod_name in module_info and attr not in module_info[mod_name]["outputs"]:
            findings.append(
                f"module.{call_name}.{attr} referenced, but {mod_name} has no such output")

    # ---- report ----
    real = [f for f in findings if not f.endswith("(warning)")]
    warns = warnings + [f[:-10].rstrip() for f in findings if f.endswith("(warning)")]

    print()
    if warns:
        print(f"{len(warns)} warning(s):")
        for w in sorted(set(warns)):
            print(f"  - {w}")
        print()

    if real:
        print(f"{len(real)} error(s):")
        for f in sorted(set(real)):
            print(f"  ! {f}")
        return 1

    print("No cross-reference errors found.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
