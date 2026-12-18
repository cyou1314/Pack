#!/bin/bash
# Portable observer stubs only. The shipped launcher has no test overrides.
set -euo pipefail
unset BASH_ENV ENV
ROOT="$(cd "$(dirname "$0")" && pwd -P)"
FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/pack-python-discovery.XXXXXX")"
trap 'rm -rf -- "$FIXTURE"' EXIT

KIT="$FIXTURE/试用包 with spaces"
TOOLS="$FIXTURE/path tools"
OVERRIDE="$FIXTURE/explicit python override"
BREW="$FIXTURE/fixture Homebrew/bin/python3.12"
FRAMEWORK="$FIXTURE/fixture Framework/bin/python3.12"
mkdir -p "$KIT" "$TOOLS" "$OVERRIDE" "${BREW%/*}" "${FRAMEWORK%/*}" "$FIXTURE/relative"
ln -s "$(builtin type -P dirname)" "$TOOLS/dirname"

# Rewrite only this disposable copy. Build literal paths with POSIX awk, not
# Bash %q or Bash pattern substitution, whose escaping differs on macOS Bash 3.2.
ENTRY="$KIT/Start-Pack-Trial.command"
if ! LC_ALL=C PACK_FIXTURE_ROOT="$FIXTURE" PACK_FIXTURE_BREW="$BREW" PACK_FIXTURE_FRAMEWORK="$FRAMEWORK" \
    /usr/bin/awk '
function literal(text,    found, result) {
    result = sq
    while ((found = index(text, sq)) != 0) {
        result = result substr(text, 1, found - 1) sq dq sq dq sq
        text = substr(text, found + 1)
    }
    return result text sq
}
function replace_at(line, token, replacement,    where) {
    where = index(line, token)
    return substr(line, 1, where - 1) replacement substr(line, where + length(token))
}
BEGIN {
    sq = sprintf("%c", 39)
    dq = sprintf("%c", 34)
    fixture = ENVIRON["PACK_FIXTURE_ROOT"]
    brew = ENVIRON["PACK_FIXTURE_BREW"]
    framework = ENVIRON["PACK_FIXTURE_FRAMEWORK"]
    host_brew = "/opt/homebrew/bin/python3.12"
    host_framework = "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12"
    token_brew = dq host_brew dq
    token_framework = dq host_framework dq
    if (fixture !~ /^\/.+/ || length(fixture) > 1024 || fixture ~ /[\r\n]/ ||
        brew != fixture "/fixture Homebrew/bin/python3.12" ||
        framework != fixture "/fixture Framework/bin/python3.12") {
        unsafe = 1
        exit 1
    }
}
{
    line = $0
    if (index(line, token_brew)) {
        found_brew++
        line = replace_at(line, token_brew, literal(brew))
    }
    if (index(line, token_framework)) {
        found_framework++
        line = replace_at(line, token_framework, literal(framework))
    }
    if (index(line, host_brew) || index(line, host_framework))
        unsafe = 1
    print line
}
END {
    if (unsafe || found_brew != 1 || found_framework != 1)
        exit 1
}' "$ROOT/Start-Pack-Trial.command" > "$ENTRY"; then
  echo 'Fixture launch path substitution failed; do not enter the launcher.' >&2
  exit 1
fi
chmod 700 "$ENTRY"
printf 'This is a test marker, never executed.\n' > "$KIT/trial-launch.py"

case_id() {
  local bin="$1" role="$2"
  {
    printf '#!/bin/bash\nrole=%q\n' "$role"
    cat <<'SH'
set -euo pipefail
case "$role" in
  override) report="$PACK_TEST_PATH_REPORT" ;;
  brew) report="$PACK_TEST_BREW_REPORT" ;;
  framework) report="$PACK_TEST_FRAMEWORK_REPORT" ;;
  relative) report="darwin:3.12:arm64" ;;
  *) exit 99 ;;
esac
if [[ "$#" == 5 && "$1" == -I && "$2" == -S && "$3" == -B && "$4" == -c ]]; then
  [[ "$5" == *sys.platform* && "$5" == *sys.version_info* && "$5" == *'os.uname().machine'* ]]
  printf 'probe:%s\n' "$role" >> "$PACK_TEST_TRACE"
  if [[ "$report" == failed-probe ]]; then
    printf 'darwin:3.12:arm64\n'
    exit 8
  fi
  printf '%s\n' "$report"
  exit 0
fi
[[ "$#" == 4 && "$1" == -I && "$2" == "$PACK_TEST_LAUNCHER" && "$4" == "extra value" ]]
printf 'launch:%s:%s\n' "$role" "$3" >> "$PACK_TEST_TRACE"
SH
  } > "$bin"
  chmod 700 "$bin"
}

TRACE="$FIXTURE/trace"
ERR="$FIXTURE/stderr"
OUT="$FIXTURE/stdout"
perform() {
  local search="$1"
  shift
  : > "$TRACE"
  (cd "$FIXTURE" && PATH="$search:$TOOLS" PACK_TEST_TRACE="$TRACE" PACK_TEST_LAUNCHER="$KIT/trial-launch.py" \
    PACK_TEST_PATH_REPORT="${PATH_REPORT:-}" PACK_TEST_BREW_REPORT="${BREW_REPORT:-}" \
    PACK_TEST_FRAMEWORK_REPORT="${FRAMEWORK_REPORT:-}" "$ENTRY" "$@") >"$OUT" 2>"$ERR"
}
expect_trace() {
  [[ "$(<"$TRACE")" == "$1" ]] || { cat "$TRACE" >&2; return 1; }
}
blocked() {
  local status=0
  perform "$@" || status=$?
  test "$status" = 1
  test ! -s "$OUT"
  grep -Fq 'PYTHON_3_12_ARM64_REQUIRED' "$ERR"
}

# No interpreter present at any path. The doctor emits a blocked, not a ready receipt.
blocked "$TOOLS" --doctor
grep -Fxq 'PACK_TRIAL_DOCTOR=BLOCKED' "$ERR"
expect_trace ""
blocked "$TOOLS" --check
if grep -Fq 'PACK_TRIAL_DOCTOR=' "$ERR"; then
  echo 'Unexpected doctor receipt in --check mode' >&2
  exit 1
fi

case_id "$OVERRIDE/python3.12" override
case_id "$BREW" brew
case_id "$FRAMEWORK" framework
case_id "$FIXTURE/relative/python3.12" relative

# A valid absolute PATH entry, including a symlink, must keep precedence.
mv "$OVERRIDE/python3.12" "$OVERRIDE/real-interpreter"
ln -s real-interpreter "$OVERRIDE/python3.12"
PATH_REPORT=darwin:3.12:arm64 BREW_REPORT=darwin:3.12:arm64 \
  perform "$OVERRIDE" --check "extra value"
expect_trace $'probe:override\nlaunch:override:--check'

# An Intel PATH interpreter must not prevent the existing Homebrew fallback.
PATH_REPORT=darwin:3.12:x86_64 BREW_REPORT=darwin:3.12:arm64 \
  perform "$OVERRIDE" --doctor "extra value"
expect_trace $'probe:override\nprobe:brew\nlaunch:brew:--doctor'

# Wrong version and a failed probe cannot claim success from a printed tag.
PATH_REPORT=darwin:3.13:arm64 BREW_REPORT=failed-probe FRAMEWORK_REPORT=darwin:3.12:arm64 \
  perform "$OVERRIDE" --check "extra value"
expect_trace $'probe:override\nprobe:brew\nprobe:framework\nlaunch:framework:--check'

# A relative PATH hit is not invoked. The known absolute fallback still works.
BREW_REPORT=darwin:3.12:arm64 perform relative --check "extra value"
expect_trace $'probe:brew\nlaunch:brew:--check'

# Being executable but reporting the wrong OS/architecture is not good enough.
PATH_REPORT=linux:3.12:arm64 BREW_REPORT=darwin:3.12:x86_64 FRAMEWORK_REPORT=darwin:3.11:arm64 \
  blocked "$OVERRIDE" --doctor
grep -Fxq 'PACK_TRIAL_DOCTOR=BLOCKED' "$ERR"
expect_trace $'probe:override\nprobe:brew\nprobe:framework'
printf 'PASS portable interpreter discovery: absent/blocked, correct override, ARM64 fallbacks, relative refused\n'
