#!/usr/bin/env python3
"""Print an nginx config in a canonical form so two layouts can be diffed.

Usage: nginx-normalize.py CONFIG [--root /etc/sb-gateway=LOCAL_DIR ...]

- `include` lines are replaced by the files they match (glob, alphabetical),
  recursively; --root maps the container path to a local directory.
- Comments are dropped and whitespace collapsed.
- Children of stream, http and map blocks are sorted: their order does not
  change behaviour once every :80/:443 default is pinned with default_server.
  Order inside server/location/if blocks is kept, because it can matter there.
"""
import glob
import os
import sys

UNORDERED = {"stream", "http", "map"}


def tokenize(text):
    tokens, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c.isspace():
            i += 1
        elif c == "#":
            while i < n and text[i] != "\n":
                i += 1
        elif c in "{};":
            tokens.append(c)
            i += 1
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            tokens.append(text[i:j + 1])
            i = j + 1
        else:
            j = i
            while j < n and not text[j].isspace() and text[j] not in "{};" and text[j] != "#":
                if text[j] in "\"'":
                    q = text[j]
                    j += 1
                    while j < n and text[j] != q:
                        j += 1
                j += 1
            tokens.append(text[i:j])
            i = j
    return tokens


def parse(tokens, pos, roots, depth):
    nodes = []
    while pos < len(tokens):
        if tokens[pos] == "}":
            return nodes, pos + 1
        words = []
        while tokens[pos] not in ";{}":
            words.append(tokens[pos])
            pos += 1
        if tokens[pos] == ";":
            pos += 1
            if words and words[0] == "include":
                nodes.extend(expand(words[1], roots, depth))
            else:
                nodes.append((words, None))
        elif tokens[pos] == "{":
            children, pos = parse(tokens, pos + 1, roots, depth)
            nodes.append((words, children))
        else:
            raise SystemExit("unbalanced braces")
    return nodes, pos


def expand(pattern, roots, depth):
    if depth > 10:
        raise SystemExit("include nesting too deep")
    local = pattern
    for container, host in roots:
        if pattern == container or pattern.startswith(container + "/"):
            local = host + pattern[len(container):]
            break
    nodes = []
    for path in sorted(glob.glob(local)):
        with open(path, encoding="utf-8") as f:
            nodes.extend(parse(tokenize(f.read()), 0, roots, depth + 1)[0])
    if not glob.has_magic(local) and not os.path.exists(local):
        raise SystemExit("missing include: " + pattern)
    return nodes


def render(nodes, indent, ordered):
    lines = []
    for words, children in nodes:
        head = " ".join(words)
        if children is None:
            lines.append([indent + head + ";"])
        else:
            inner = render(children, indent + "  ", words[0] not in UNORDERED)
            lines.append([indent + head + " {"] + inner + [indent + "}"])
    if not ordered:
        lines.sort(key=lambda block: "\n".join(block))
    return [line for block in lines for line in block]


def main():
    args = sys.argv[1:]
    roots = []
    while "--root" in args:
        i = args.index("--root")
        container, host = args[i + 1].split("=", 1)
        roots.append((container.rstrip("/"), host.rstrip("/")))
        del args[i:i + 2]
    with open(args[0], encoding="utf-8") as f:
        tree = parse(tokenize(f.read()), 0, roots, 0)[0]
    print("\n".join(render(tree, "", True)))


if __name__ == "__main__":
    main()
