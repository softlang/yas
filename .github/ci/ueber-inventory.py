#!/usr/bin/env python3
"""Compare Ueber's declarations with the files in git and their history.

Usage: ueber-inventory.py OUTDIR

Run from the repository root after ueber-verify.sh, outside the container
(it needs git and, for staleness, the full history). Reads
OUTDIR/ueber-classes.tsv (every declaration with what checking it does),
writes OUTDIR/ueber-inventory.json and appends a section to
OUTDIR/ueber-report.md. Informational: what it finds does not fail the build.

Three numbers that the verification itself does not show:

Distinct files
    Ueber prints "N files", but that counts elementOf declarations (file and
    language pairs); a file that belongs to several languages counts several
    times. This counts each declared file once.

Undeclared files
    Files tracked by git under languages/ and samples/ that no elementOf or
    notElementOf declares. Ueber does not know them, so nothing checks them.
    (Ueber declares a file automatically when Hinzu knows its extension, and
    it never looks at files whose names start with a dot.)

Stale baselines
    A baseline is an output of a function application, mapsTo(F, Inputs,
    Outputs). It is older than its inputs if git changed one of the inputs in
    a later commit than the last commit that changed the output. That alone
    is harmless when verification really recomputes the output and compares
    it: the input change then did not change the result. It is a problem when
    nothing really checks the application (class other than checked, e.g. a
    Java, Python or Haskell function in default mode): then the stored output
    may no longer be what the function produces. Those are reported as
    possibly stale.
"""
import collections
import json
import re
import subprocess
import sys
from pathlib import Path

ROOTS = ("languages", "samples")
REAL = {"checked", "partly_checked", "foreign_checked"}
ATOM = r"'(?:[^'\\]|\\.)*'"


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def unquote(atom):
    return re.sub(r"\\(.)", r"\1", atom[1:-1])


def atoms(text):
    return [unquote(a) for a in re.findall(ATOM, text)]


def read_classes(path):
    """(class, directory, declaration) per line, in verification order."""
    return [line.split("\t", 2) for line in Path(path).read_text().splitlines()]


def last_changes():
    """Position of the last commit that changed each path (0 = HEAD, larger = older)."""
    order = {}
    position = -1
    # -z: paths unquoted, NUL-terminated (a path may contain a backslash)
    for token in git("log", "-z", "--topo-order", "--format=@%H", "--name-only", "--no-renames").split("\0"):
        token = token.lstrip("\n")
        if token.startswith("@"):
            position += 1
        elif token and token not in order:
            order[token] = position
    return order


def main():
    out = Path(sys.argv[1])
    rows = read_classes(out / "ueber-classes.tsv")

    declared = set()
    applications = []
    for cls, _, decl in rows:
        m = re.match(r"(?:not)?[eE]lementOf\((" + ATOM + ")", decl)
        if m:
            declared.add(unquote(m.group(1)))
        m = re.match(r"mapsTo\((.*?),\[(.*)\],\[(.*)\]\)$", decl)
        if m and m.group(3):
            applications.append((cls, decl, atoms(m.group(2)), atoms(m.group(3))))

    tracked = set(git("ls-files", "-z", "--", *ROOTS).split("\0")) - {""}
    undeclared = sorted(f for f in tracked if f not in declared)
    hidden = [f for f in undeclared if any(part.startswith(".") for part in f.split("/"))]
    by_ext = collections.Counter(
        (f.rsplit("/", 1)[-1].rsplit(".", 1)[-1] if "." in f.rsplit("/", 1)[-1] else "(none)")
        for f in undeclared)
    declared_untracked = sorted(f for f in declared if f not in tracked)

    shallow = git("rev-parse", "--is-shallow-repository").strip() == "true"
    stale = None
    if not shallow:
        order = last_changes()
        stale = []
        seen = set()
        for cls, decl, ins, outs in applications:
            for o in outs:
                if o not in order:
                    continue  # not tracked (e.g. generated); nothing to compare
                newer = [i for i in ins if order.get(i, len(order)) < order[o]]
                if newer and (decl, o) not in seen:
                    seen.add((decl, o))
                    stale.append({"output": o, "newer_inputs": newer, "application": decl,
                                  "class": cls, "really_checked": cls in REAL})

    inventory = {
        "declared_files": len(declared),
        "file_memberships": sum(1 for _, _, d in rows if d.startswith("elementOf(")),
        "tracked_files": len(tracked),
        "undeclared_files": len(undeclared),
        "undeclared_hidden": len(hidden),
        "undeclared_by_extension": dict(by_ext.most_common()),
        "undeclared": undeclared,
        "declared_untracked": declared_untracked,
        "baselines": len({o for _, _, _, outs in applications for o in outs}),
        "history": "shallow clone, staleness not computed" if shallow else "full",
        "older_than_input": None if stale is None else len(stale),
        "possibly_stale": None if stale is None else [s for s in stale if not s["really_checked"]],
        "older_but_verified": None if stale is None else [s for s in stale if s["really_checked"]],
    }
    (out / "ueber-inventory.json").write_text(json.dumps(inventory, indent=1) + "\n")

    md = [
        "### Declarations compared with git",
        "",
        "| | Files |",
        "|---|---:|",
        f"| Tracked under `languages/` and `samples/` | {len(tracked):,} |",
        f"| Declared in Ueber (distinct files) | {len(declared):,} |",
        f"| File memberships (`elementOf`; Ueber's \"files\") | {inventory['file_memberships']:,} |",
        f"| **Undeclared**: tracked, but no `elementOf` or `notElementOf` | {len(undeclared):,} |",
        f"| Declared, but not tracked | {len(declared_untracked):,} |",
        "",
    ]
    if stale is None:
        md += ["Staleness of baselines: not computed (shallow clone; needs the full history).", ""]
    else:
        possibly = inventory["possibly_stale"]
        md += [f"Baselines (outputs of function applications): {inventory['baselines']:,}. "
               f"Older than one of their inputs: {len(stale)}, of which "
               f"{len(inventory['older_but_verified'])} are recomputed and compared by a real check, "
               f"and **{len(possibly)} {'is' if len(possibly) == 1 else 'are'} possibly stale** "
               "(nothing really checks them).", ""]
        if possibly:
            md += ["<details><summary>Possibly stale baselines</summary>", ""]
            md += [f"- `{s['output']}` (older than `{'`, `'.join(s['newer_inputs'])}`; {s['class']})"
                   for s in possibly]
            md += ["", "</details>", ""]
    md += ["<details><summary>Undeclared files by extension</summary>", "",
           "| Extension | Files |", "|---|---:|"]
    md += [f"| `{ext}` | {n} |" for ext, n in by_ext.most_common()]
    md += ["", f"{len(hidden)} of them are in hidden files or directories (names starting with a dot), "
           "which Ueber never looks at. The full list is in ueber-inventory.json.", "", "</details>", ""]
    text = "\n".join(md)
    with open(out / "ueber-report.md", "a") as f:
        f.write("\n" + text)
    print(text)


if __name__ == "__main__":
    main()
