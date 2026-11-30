#!/usr/bin/env python3
"""Check absolute Rust dependencies against Koma's core and page layers."""
import argparse
from pathlib import Path
import re
import sys


LEVEL = {
    "compat": 0, "jsonl": 0,
    "image": 1, "store": 1, "models": 1,
    "page": 2, "super_resolution": 2,
    "translate": 3, "runtime": 4, "server": 5, "cli": 6,
}
PAGE_DEPENDENCIES = {
    "block": {"block"},
    "mask": {"block", "mask"},
    "layout": {"block", "mask", "layout"},
    "inpaint": {"block", "mask", "inpaint"},
}

# Consume literals and comments as units, including raw strings and nested block
# comments. Delimiters and paths inside them are never part of a Rust use tree.
TOKEN = re.compile(r'''(?P<space>\s+|//[^\n]*)
    |(?P<comment>/\*)
    |(?P<literal>(?:br|cr|r)(?P<hashes>\#*)".*?"(?P=hashes)
        |(?:b|c)?"(?:\\.|[^"\\])*"
        |b?'(?:\\(?:u\{[\da-fA-F_]+\}|x[\da-fA-F]{2}|.)|[^'\\\n])')
    |(?:r\#)?[^\W\d]\w*|::|.''', re.VERBOSE | re.DOTALL)
COMMENT_MARK = re.compile(r'/\*|\*/')
PAIRS = {"(": ")", "[": "]", "{": "}"}


def tokenize(source):
    position = 0
    while position < len(source):
        match = TOKEN.match(source, position)
        position = match.end()
        if match.group("comment"):
            depth = 1
            for mark in COMMENT_MARK.finditer(source, position):
                depth += 1 if mark[0] == "/*" else -1
                if not depth:
                    position = mark.end()
                    break
            else:
                raise ValueError("unterminated block comment")
        elif match.group("literal"):
            yield "<literal>"
        elif not match.group("space"):
            yield match[0].removeprefix("r#")


def delimiters(tokens):
    ends, stack = {}, []
    for index, token in enumerate(tokens):
        if token in PAIRS:
            stack.append(index)
        elif token in PAIRS.values():
            if not stack or PAIRS[tokens[stack[-1]]] != token:
                raise ValueError("mismatched Rust delimiters")
            ends[stack.pop()] = index
    if stack:
        raise ValueError("unclosed Rust delimiter")
    return ends


def cfg_without_test(tokens):
    """Evaluate a cfg expression for test=false; leave platform/feature flags unknown."""
    if tokens == ["test"]:
        return False
    if len(tokens) < 3 or tokens[1] != "(" or tokens[-1] != ")":
        return None
    parts, start, depth = [], 2, 0
    for index in range(start, len(tokens) - 1):
        if tokens[index] == "," and not depth:
            parts.append(cfg_without_test(tokens[start:index]))
            start = index + 1
        elif tokens[index] in PAIRS:
            depth += 1
        elif tokens[index] in PAIRS.values():
            depth -= 1
    if start < len(tokens) - 1:
        parts.append(cfg_without_test(tokens[start:-1]))
    if tokens[0] == "not" and len(parts) == 1 and parts[0] is not None:
        return not parts[0]
    if tokens[0] in {"all", "any"}:
        decisive_value = tokens[0] == "any"
        if decisive_value in parts:
            return decisive_value
        if None not in parts:
            return not decisive_value
    return None


def disabled_attribute(attribute):
    return (attribute[:2] == ["cfg", "("] and attribute[-1:] == [")"]
            and cfg_without_test(attribute[2:-1]) is False)


def item_end(tokens, ends, start):
    """Find the terminator of the item to which an outer cfg attribute applies."""
    # Imports, assignments and type aliases can contain braced expressions or
    # use groups before their semicolon. A const fn instead ends at its body.
    semicolon_item = None
    index = start
    while index < len(tokens):
        token = tokens[index]
        if token == ";" or (token == "{" and not semicolon_item):
            return ends.get(index, index) + 1
        if semicolon_item is None and token in {"use", "let", "static", "type", "const"}:
            semicolon_item = not (token == "const" and
                                  tokens[index + 1:index + 2] in (["fn"], ["unsafe"], ["extern"]))
        elif token in {"fn", "enum", "struct", "mod", "impl", "trait", "union"} and semicolon_item is None:
            semicolon_item = False
        index = ends.get(index, index) + 1
    raise ValueError("unterminated cfg(test) item")


def production_tokens(tokens, module, test_modules):
    """Omit test items, and record external files in test-only module subtrees."""
    ends = delimiters(tokens)
    scopes = [(len(tokens), module)]
    disabled, enabled = set(), set()
    index = 0
    while index < len(tokens):
        if index == scopes[-1][0]:
            scopes.pop()
        if tokens[index:index + 3] == ["#", "!", "["]:
            end = ends[index + 2]
            if disabled_attribute(tokens[index + 3:end]):
                # Inner cfg(test) governs the entire enclosing module.
                test_modules.add(scopes[-1][1])
                index = scopes[-1][0]
                continue
            yield from tokens[index:end + 1]
            index = end + 1
            continue
        if tokens[index:index + 2] == ["#", "["]:
            attributes = index
            test_only = False
            while tokens[index:index + 2] == ["#", "["]:
                end = ends[index + 1]
                test_only |= disabled_attribute(tokens[index + 2:end])
                index = end + 1
            if test_only:
                start = index
                if tokens[start] == "pub":
                    start += 1
                    if tokens[start] == "(":
                        start = ends[start] + 1
                if tokens[start] == "mod":
                    disabled.add(scopes[-1][1] / tokens[start + 1])
                index = item_end(tokens, ends, index)
            else:
                yield from tokens[attributes:index]
            continue
        if tokens[index] == "mod" and index + 2 < len(tokens):
            child = scopes[-1][1] / tokens[index + 1]
            enabled.add(child)
            if tokens[index + 2] == "{":
                scopes.append((ends[index + 2], child))
        yield tokens[index]
        index += 1
    test_modules.update(disabled - enabled)


def read_path(tokens, index, prefix, paths):
    """Expand a use tree recursively. The alias is not a dependency name."""
    while index < len(tokens):
        token = tokens[index]
        if token == "{":
            index += 1
            while tokens[index] != "}":
                index = read_path(tokens, index, prefix, paths)
                if tokens[index] == ",":
                    index += 1
                elif tokens[index] != "}":
                    raise ValueError("unexpected token in grouped crate import")
            return index + 1
        if token != "*" and not token.isidentifier():
            break  # For example, a turbofish in a non-import path.
        if token != "self":
            prefix += (token,)
        index += 1
        if tokens[index:index + 1] != ["::"]:
            break
        index += 1
    if prefix:
        paths.add(prefix)
    if tokens[index:index + 1] == ["as"]:
        index += 2
    return index


def dependencies(tokens):
    paths = set()
    for index, token in enumerate(tokens):
        if token == "crate" and tokens[index + 1:index + 2] == ["::"]:
            read_path(tokens, index + 2, (), paths)
    return paths


def forbidden(source, path):
    owner = source.parts[0] if source.parts else "cli"
    target = path[0]
    if target == "*":
        return any(forbidden(source, (package,)) for package in LEVEL)
    # Types and functions defined directly in main.rs belong to the CLI layer.
    target = target if target in LEVEL else "cli"
    if owner != target:
        return LEVEL[target] >= LEVEL[owner]
    if owner == "page" and len(source.parts) > 1 and len(path) > 1:
        allowed = PAGE_DEPENDENCIES[source.parts[1]]
        return path[1] == "*" or (path[1] in PAGE_DEPENDENCIES and path[1] not in allowed)
    return False


def check(source_root):
    if not (source_root / "main.rs").is_file():
        raise ValueError(f"Rust crate root missing from {source_root}")
    sources, test_modules = {}, set()
    for file in sorted(source_root.rglob("*.rs")):
        relative = file.relative_to(source_root)
        module = Path() if relative == Path("main.rs") else relative.with_suffix("")
        try:
            tokens = list(production_tokens(list(tokenize(file.read_text())), module, test_modules))
            sources[module] = (relative, dependencies(tokens))
        except ValueError as error:
            raise ValueError(f"{relative}: {error}") from error

    violations = []
    for module, (relative, paths) in sources.items():
        if module in test_modules or any(parent in test_modules for parent in module.parents):
            continue
        parts = module.parts
        if (parts and parts[0] not in LEVEL) or (
            len(parts) > 1 and parts[0] == "page" and parts[1] not in PAGE_DEPENDENCIES
        ):
            violations.append(f"{relative} → unclassified module")
            continue
        for path in sorted(paths):
            if forbidden(module, path):
                violations.append(f"{relative} → crate::{'::'.join(path)}")
    return violations


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--src", type=Path,
                        default=Path(__file__).resolve().parents[2] / "core/src")
    try:
        violations = check(parser.parse_args().src)
    except ValueError as error:
        sys.exit(str(error))
    if violations:
        sys.exit("\n".join(violations))
    print("Rust core layer check passed.")


if __name__ == "__main__":
    main()
