"""Shared Lean toolchain, kernel checks and axiom audit."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
STANDARD = {"propext", "Classical.choice", "Quot.sound"}


def module_theorems(directory, modules):
    """Include every named theorem in modules with one namespace per file."""
    names = []
    for module in modules:
        source = (directory / f"{module}.lean").read_text()
        local = re.findall(r"^theorem (\w+)", source, re.M)
        if not local or f"namespace {module}\n" not in source:
            raise ValueError(f"review Lean namespace for {module}")
        names.extend(f"{module}.{name}" for name in local)
    return names


def audit(output, theorems):
    for theorem in theorems:
        prefix = f"'{theorem}' "
        reports = [line[len(prefix):] for line in output.splitlines() if line.startswith(prefix)]
        if len(reports) == 1:
            line = reports[0]
            if line == "does not depend on any axioms":
                continue
            if line.startswith("depends on axioms: [") and line.endswith("]"):
                names = line.removeprefix("depends on axioms: [")[:-1].split(", ")
                if set(names) <= STANDARD:
                    continue
        raise SystemExit(f"Review Lean axioms for {theorem}: {reports}")


def check(sources, theorems, examples, *, imports=()):
    # Lean CLI, Lean/Util/Path.lean and Lean/Elab/Print.lean at 4.37.1,
    # checked 2026-12-27. Elan selects the pin from the working directory.
    home = Path(os.environ.get("ELAN_HOME", Path.home() / ".elan"))
    lean = shutil.which("lean") or home / "bin/lean"
    if not Path(lean).is_file():
        raise SystemExit("Install Elan to check the Lean proofs (verification/README.md).")
    version = (ROOT / "lean-toolchain").read_text().strip().split(":v")[-1]
    actual = subprocess.check_output([lean, "--short-version"], cwd=ROOT, text=True).strip()
    if actual != version:
        raise SystemExit(f"Expected Lean {version}, found {actual}. Use the pinned Elan toolchain.")

    with tempfile.TemporaryDirectory(prefix="jot-lean-") as tmp:
        # Never import a stale build of the session or pill reducer.
        env = dict(os.environ, LEAN_PATH=tmp)
        command = [lean, "-DwarningAsError=true"]
        for path in imports:
            output = Path(tmp) / path.with_suffix(".olean").name
            subprocess.run([*command, "-R", path.parent, "-o", output, path],
                           cwd=ROOT, env=env, check=True)
        queries = (f"#print axioms {name}" for name in theorems)
        program = "\n".join([*(path.read_text() for path in sources), *queries, *examples])
        result = subprocess.run([*command, "--stdin"], input=program, cwd=ROOT,
                                env=env, text=True, stdout=subprocess.PIPE)
    if result.returncode:
        raise SystemExit(result.stdout or "Lean failed")
    audit(result.stdout, theorems)
    return version
