"""Generate and independently parse Dictionary interchange data.

RFC 4180 quoting and Python csv newline handling, reviewed 2026-12-26.
All paths are inside a private directory allocated by the verification runner.
"""

import csv
from itertools import product
import json
from pathlib import Path
import sys

LEGACY_HEADER = ["term", "misspelling", "casing", "starred", "learned", "casing_chosen"]
HEADER = LEGACY_HEADER + ["term_learned"]
ALPHABET = ["a", ",", '"', "\t", "\r", "\n", "é", "界", "👩‍💻"]


def corpus():
    rows = []
    for length in range(4):
        for middle in product(ALPHABET, repeat=length):
            i = len(rows)
            term = "P" + "".join(middle) + "Z"
            heard = f'heard "{i}", café'
            rows.append([term, heard, "on" if i & 1 else "off",
                         *["on" if i & bit else "" for bit in (2, 4, 8)],
                         "on" if i & 4 and i & 16 else ""])
    return rows


def generate(folder):
    rows = corpus()
    (folder / "rows.json").write_text(json.dumps(rows, ensure_ascii=False), encoding="utf-8")
    # Include real record boundaries and quoted line breaks in all dialects.
    for delimiter, name in ((",", "comma"), ("\t", "tab")):
        for i, ending in enumerate(("\r", "\n", "\r\n")):
            for enc in ("utf-8", "utf-8-sig", "utf-16-le", "utf-16-be", "cp1252"):
                text = delimiter.join(LEGACY_HEADER) + ending + ending.join(
                    delimiter.join(['"Zoë' + ch + 'River"', '"zoe, ""here"""', 'True', 'on', '', 'true'])
                    for ch in [",", "\t", "\r\n", '""C""'])
                prefix = "\ufeff" if enc.startswith("utf-16") else ""
                (folder / f"dialect-{name}-{i}-{enc}").write_bytes((prefix + text).encode(enc))
    with (folder / "limit.csv").open("w", newline="", encoding="utf-8") as file:
        writer = csv.writer(file)
        writer.writerow(HEADER)
        writer.writerow(["Existing", "must not overwrite"])
        for i in range(2003):
            writer.writerow([f"Term{i}", f"First{i}"])
            writer.writerow([f"TERM{i}", "duplicate"])
            if i % 100 == 0:
                writer.writerows([[" "], ["x" * 61]])
    print(f"Dictionary interchange: {len(rows)} rows, 30 encodings and delimiters, 2003 new terms")


def check(folder):
    failures = []
    for platform, keys in [("swift", ["σ", "ς"]), ("windows", ["Ångstrom", "A\u030Angstrom"])]:
        key_rows = [[key, heard, "off", "", "", "", ""] for key, heard in zip(keys, ("First", "Second"))]
        for name, expected in [("terms", corpus()), ("keys", key_rows)]:
            path = folder / f"{platform}-{name}.csv"
            try:
                with path.open(encoding="utf-8-sig", newline="") as file:
                    rows = list(csv.reader(file, strict=True))
            except (OSError, UnicodeError, csv.Error) as error:
                failures.append(f"{path.name} could not be read ({error})")
                continue
            if rows != [HEADER, *expected]:
                failures.append(f"{path.name} changed the seven exported columns")
            else:
                print(f"PASS independent parser: {path.name}, {len(expected)} entries")
    if failures:
        for failure in failures:
            print("FAIL Dictionary export:", failure)
        raise SystemExit(1)


if __name__ == "__main__":
    {"generate": generate, "check": check}[sys.argv[1]](Path(sys.argv[2]))
