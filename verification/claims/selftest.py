#!/usr/bin/env python3
"""Self-test of run.py: it must go red for each way a claim can be empty.

Each case is a small ledger on selftest/code.txt, with the exit code that
run.py must give and words that its output must have.
Usage: selftest.py   (exit 1 when run.py judges a case wrongly)
"""
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
CODE = "verification/claims/selftest/code.txt"
CHECK = f"grep -qx 'limit = 500' {CODE} || {{ echo 'limit is wrong'; exit 1; }}"


def ledger(check=CHECK, find="limit = 500", replace="limit = 5000", expect="limit is wrong", control=True):
    text = f'[[claim]]\nid = "c"\nsays = "s"\nwhy = "w"\nneeds = "js"\ncheck = "{check}"\n'
    if control:
        text += f'[[claim.control]]\nname = "n"\nfile = "{CODE}"\nfind = "{find}"\nreplace = "{replace}"\nexpect = "{expect}"\n'
    return text


CASES = [
    ("a fault that the check sees", ledger(), 0, "seen"),
    ("a fault that the check does not see", ledger(replace="limit = 500"), 1, "NOT SEEN"),
    ("a check that fails for another reason", ledger(expect="other words"), 1, "WRONG FAILURE"),
    ("a control that is not in the code any more", ledger(find="limit = 100"), 1, "STALE"),
    ("a check that fails on the code as it is", ledger(check="false"), 1, "FAIL"),
    ("a claim with no control", ledger(control=False), 2, "no control"),
]

failed = 0
before = (HERE / "selftest/code.txt").read_bytes()
for name, text, code, words in CASES:
    with tempfile.NamedTemporaryFile("w", suffix=".toml") as file:
        file.write(text)
        file.flush()
        done = subprocess.run([sys.executable, str(HERE / "run.py"), "--ledger", file.name], capture_output=True, text=True)
    good = done.returncode == code and words in done.stdout + done.stderr
    failed += not good
    print(f"{'pass' if good else 'FAIL'}: {name}: exit {done.returncode}, expected {code} with `{words}`")
if (HERE / "selftest/code.txt").read_bytes() != before:
    failed += 1
    print("FAIL: run.py did not put the file back")
sys.exit(1 if failed else 0)
