import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

def blob(data):
    return hashlib.sha1(f"blob {len(data)}\0".encode("ascii") + data).hexdigest()

def need(value):
    if not value:
        raise ValueError("unexpected pinned test or diagnostic receipt")

def instrument(test):
    # Only fixed prints are inserted. Every original line, including
    # the launcher calls, assertions, fixture and cleanup, stays intact.
    stages = [
        (4, "SETUP", "unset BASH_ENV ENV"),
        (6, "FIXTURE_CREATE", 'FIXTURE="$(mktemp'),
        (14, "FIXTURE_DIRECTORIES", 'mkdir -p "$KIT"'),
        (19, "READ_LAUNCHER_COPY", 'STARTER="$(<'),
        (22, "REWRITE_INPUT_CHECK", '[[ "$STARTER" =='),
        (23, "FORMAT_FALLBACK_PATHS", "printf -v BREW_QUOTED"),
        (25, "REWRITE_COPY", 'STARTER="${STARTER//'),
        (27, "REWRITE_OUTPUT_CHECK", '[[ "$STARTER" !='),
        (28, "WRITE_LAUNCHER_COPY", 'ENTRY="$KIT/'),
        (86, "ABSENT_DOCTOR", 'blocked "$TOOLS" --doctor'),
        (87, "ABSENT_DOCTOR_STATE", "grep -Fxq "),
        (88, "ABSENT_DOCTOR_TRACE", 'expect_trace ""'),
        (89, "ABSENT_CHECK", 'blocked "$TOOLS" --check'),
        (90, "ABSENT_CHECK_NO_DOCTOR_RECEIPT", "if grep -Fq "),
        (95, "INSTALL_PRIVATE_INTERPRETER_SHIMS", 'case_id "$OVERRIDE'),
        (101, "ABSOLUTE_PATH_SYMLINK_SETUP", 'mv "$OVERRIDE'),
        (103, "ABSOLUTE_PATH_CORRECT", "PATH_REPORT=darwin:3.12:arm64"),
        (105, "ABSOLUTE_PATH_TRACE", "expect_trace "),
        (108, "WRONG_ARCH_FALLBACK", "PATH_REPORT=darwin:3.12:x86_64"),
        (110, "WRONG_ARCH_TRACE", "expect_trace "),
        (113, "WRONG_VERSION_FAILED_PROBE", "PATH_REPORT=darwin:3.13:arm64"),
        (115, "WRONG_VERSION_TRACE", "expect_trace "),
        (118, "RELATIVE_PATH_REFUSAL", "BREW_REPORT=darwin:3.12:arm64 perform relative"),
        (119, "RELATIVE_PATH_TRACE", "expect_trace "),
        (122, "ALL_INCOMPATIBLE", "PATH_REPORT=linux:3.12:arm64"),
        (124, "ALL_INCOMPATIBLE_DOCTOR_STATE", "grep -Fxq "),
        (125, "ALL_INCOMPATIBLE_TRACE", "expect_trace "),
        (126, "ORIGINAL_ASSERTIONS_COMPLETE", "printf 'PASS portable"),
    ]
    lines = test.decode("utf-8").splitlines(keepends=True)
    inserted = {}
    for number, label, prefix in stages:
        need(lines[number - 1].startswith(prefix))
        inserted[number] = "printf '%s\\n' 'SHIM_STAGE " + label + "'\n"
    out = "".join(inserted.get(i, "") + line for i, line in enumerate(lines, 1))
    need("".join(line for line in out.splitlines(keepends=True)
                 if not line.startswith("printf '%s\\n' 'SHIM_STAGE ")) == test.decode("utf-8"))
    return out.encode(), [label for _, label, _ in stages]


ORIGINAL_CALL = """  (cd "$FIXTURE" && PATH="$search:$TOOLS" PACK_TEST_TRACE="$TRACE" PACK_TEST_LAUNCHER="$KIT/trial-launch.py" \\
    PACK_TEST_PATH_REPORT="${PATH_REPORT:-}" PACK_TEST_BREW_REPORT="${BREW_REPORT:-}" \\
    PACK_TEST_FRAMEWORK_REPORT="${FRAMEWORK_REPORT:-}" "$ENTRY" "$@") >"$OUT" 2>"$ERR"
"""
OBSERVED_CALL = r'''  local child_status=0 trace_line count=0 reason
  (cd "$FIXTURE" && PATH="$search:$TOOLS" PACK_TEST_TRACE="$TRACE" PACK_TEST_LAUNCHER="$KIT/trial-launch.py" \
    PACK_TEST_PATH_REPORT="${PATH_REPORT:-}" PACK_TEST_BREW_REPORT="${BREW_REPORT:-}" \
    PACK_TEST_FRAMEWORK_REPORT="${FRAMEWORK_REPORT:-}" "$ENTRY" "$@") >"$OUT" 2>"$ERR" || child_status=$?
  if [ "$child_status" -ne 0 ]; then
    printf 'SHIM_CHILD_STATUS %s\n' "$child_status"
    while IFS= read -r trace_line; do
      count=$((count + 1))
      if [ "$count" -gt 8 ]; then printf '%s\n' 'SHIM_CHILD_REASON TRACE_LIMIT'; break; fi
      case "$trace_line" in
        probe:override|probe:brew|probe:framework|probe:relative|launch:override:--check|launch:override:--doctor|launch:brew:--check|launch:brew:--doctor|launch:framework:--check|launch:framework:--doctor|launch:relative:--check|launch:relative:--doctor)
          printf 'SHIM_CHILD_EVENT %s\n' "$trace_line" ;;
        *) printf '%s\n' 'SHIM_CHILD_REASON TRACE_OTHER' ;;
      esac
    done < "$TRACE"
    if grep -Fq 'PYTHON_3_12_ARM64_REQUIRED' "$ERR"; then reason=LAUNCHER_BLOCKED
    elif grep -Eq 'syntax error|bad substitution|unexpected EOF' "$ERR"; then reason=SHELL_SYNTAX
    elif grep -Eq 'No such file or directory|command not found' "$ERR"; then reason=MISSING_COMMAND
    elif grep -Fq 'Permission denied' "$ERR"; then reason=PERMISSION
    else reason=UNCLASSIFIED
    fi
    printf 'SHIM_CHILD_REASON %s\n' "$reason"
  fi
  return "$child_status"
'''
LAST_LEGACY_REWRITE = 'STARTER="${STARTER//"$SYSTEM_FRAMEWORK"/"$FRAMEWORK_QUOTED"}"\n'
LITERAL_REWRITE = r'''STARTER="$("$PACK_FIXTURE_NATIVE_PY" -I -S -B -c '
import pathlib, shlex, sys
source_file, brew_literal, brew, framework_literal, framework = sys.argv[1:]
source = pathlib.Path(source_file).read_text(encoding="utf-8")
assert source.count(brew_literal) == source.count(framework_literal) == 1
print(source.replace(brew_literal, shlex.quote(brew)).replace(framework_literal, shlex.quote(framework)), end="")
' "$ROOT/Start-Pack-Trial.command" "$SYSTEM_BREW" "$BREW" "$SYSTEM_FRAMEWORK" "$FRAMEWORK")"
'''
EVENTS = {f"probe:{role}" for role in ("override", "brew", "framework", "relative")}
EVENTS |= {f"launch:{role}:{mode}" for role in ("override", "brew", "framework", "relative")
           for mode in ("--check", "--doctor")}
REASONS = {"TRACE_LIMIT", "TRACE_OTHER", "LAUNCHER_BLOCKED", "SHELL_SYNTAX",
           "MISSING_COMMAND", "PERMISSION", "UNCLASSIFIED"}
EXPECTED_PASS = "PASS portable interpreter discovery: absent/blocked, correct override, ARM64 fallbacks, relative refused"

def variant_script(original, literal):
    bytes_, labels = instrument(original)
    source = bytes_.decode("utf-8")
    need(source.count(ORIGINAL_CALL) == 1)
    source = source.replace(ORIGINAL_CALL, OBSERVED_CALL, 1)
    # Neither variant may execute the runner's own Homebrew or Framework paths,
    # even if Bash's old rewrite accidentally stripped just the source quotes.
    boundary = r'''[[ "$STARTER" != *'/opt/homebrew/bin/python3.12'* &&
   "$STARTER" != *'/Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12'* ]]'''
    anchor = "printf '%s\\n' 'SHIM_STAGE WRITE_LAUNCHER_COPY'\n"
    need(source.count(anchor) == 1)
    source = source.replace(anchor, boundary + "\n" + anchor, 1)
    if literal:
        # The only A/B difference: regenerate these two fixture path literals
        # directly from the original bytes, not from Bash %q substitutions.
        need(source.count(LAST_LEGACY_REWRITE) == 1)
        source = source.replace(LAST_LEGACY_REWRITE, LAST_LEGACY_REWRITE + LITERAL_REWRITE, 1)
    return source.encode(), labels

def categorize(lines, labels):
    seen, statuses, events, reasons = [], [], [], []
    for line in lines:
        tag, _, item = line.partition(" ")
        if tag == "SHIM_STAGE":
            need(len(seen) < len(labels) and item == labels[len(seen)])
            seen.append(item)
            statuses, events, reasons = [], [], []
        elif tag == "SHIM_CHILD_STATUS":
            need(re.fullmatch(r"[0-9]{1,3}", item))
            statuses.append(item)
        elif tag == "SHIM_CHILD_EVENT":
            need(item in EVENTS)
            events.append(item)
        elif tag == "SHIM_CHILD_REASON":
            need(item in REASONS)
            reasons.append(item)
    need(len(events) <= 8 and len(statuses) <= 1 and len(reasons) <= 10)
    return seen, statuses, events, reasons

def run_variant(which, launcher, original, environment):
    revised, labels = variant_script(original, which == "LITERAL")
    with tempfile.TemporaryDirectory(prefix="pack-darwin-shim-ab-", dir=environment["TMPDIR"]) as area:
        root = Path(area)
        (root / "Start-Pack-Trial.command").write_bytes(launcher)
        entry = root / "test-trial-python-discovery.sh"
        entry.write_bytes(revised)
        with tempfile.TemporaryFile(dir=root) as out, tempfile.TemporaryFile(dir=root) as err:
            result = subprocess.run(["/bin/bash", str(entry)], env=environment, cwd=root,
                                    stdout=out, stderr=err, timeout=45)
            need(all(os.fstat(fd.fileno()).st_size <= 64 * 1024 for fd in (out, err)))
            out.seek(0)
            lines = out.read().decode("utf-8", "replace").splitlines()
        seen, codes, events, reasons = categorize(lines, labels)
        passed = result.returncode == 0
        last = seen[-1] if seen else "NONE"
        if passed:
            need(seen == labels and lines.count(EXPECTED_PASS) == 1)
        else:
            need(EXPECTED_PASS not in lines or last == "ORIGINAL_ASSERTIONS_COMPLETE")
        print(f"SHIM {which}: result={'PASS' if passed else 'FAIL'} stage={last} return={result.returncode} "
              f"child={','.join(codes) or 'NONE'} trace={','.join(events) or 'NONE'} "
              f"reason={','.join(reasons) or 'NONE'}.")
        return passed, last

def main():
    launcher, original = (Path(x).read_bytes() for x in sys.argv[1:])
    need(blob(launcher) == "b53ede549c494d99a9498d44bcb3cf70484004c2")
    need(blob(original) == "964c85d69d9e87a2ea2a78bdf78c96411012451a")
    environment = {"PATH": "/usr/bin:/bin", "LC_ALL": "en_US.UTF-8",
                   "TMPDIR": os.environ["RUNNER_TEMP"], "PACK_FIXTURE_NATIVE_PY": str(Path(sys.executable).resolve())}
    version = subprocess.run(["/bin/bash", "-c", 'printf "%s.%s" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"'],
                             env=environment, capture_output=True, check=True, timeout=10)
    shell = version.stdout.decode("ascii")
    need(re.fullmatch(r"[0-9]{1,2}\.[0-9]{1,2}", shell))
    print(f"AB HOST: bash={shell}. Trial-App, downloads, actual host fallbacks and permissions are out of scope.")
    results = {}
    for which in ("LEGACY", "LITERAL"):
        try:
            results[which] = run_variant(which, launcher, original, environment)
        except Exception:
            print(f"SHIM {which}: result=BLOCKED stage=OBSERVER.")
            results[which] = (False, "OBSERVER")
    if results["LEGACY"] == (False, "WRONG_ARCH_FALLBACK") and results["LITERAL"][0]:
        print("AB DIFFERENCE: literal fixture path rewrite passed; old generated copy did not. No changes to product behavior or approval.")
    elif all(r[0] for r in results.values()):
        print("AB COMPLETE: both synthetic recipes passed; earlier failure not reproduced.")
    else:
        print("AB INCOMPLETE: do not infer a quoting cause from these outcomes.")
    return 0 if all(r[0] for r in results.values()) else 1

if __name__ == "__main__":
    try:
        status = main()
    except Exception:
        print("::error::AB OBSERVATION BLOCKED: pinned source or bounded receipt unavailable.")
        status = 1
    sys.exit(status)
