#!/bin/sh
# The type check of hooks/move-out.ts against the declarations of the Claude Code
# that runs it: the working tree and a copy of it pass, and a copy with each patch
# under test/fixtures/typecheck applied fails where Claude Code's `$` is handed to
# a shape the hook file states of it. The broken copies show that the check reads
# the hook file against Claude Code's own declarations at all: a check that read
# none, or skipped the hook file, would pass them, and this fails.
#
#   sh test/typecheck-hooks.sh                                       with the claude on PATH
#   CLAUDE=/path/to/node_modules/.bin/claude sh test/typecheck-hooks.sh
#
# The declarations are not in the repository: Claude Code writes them beside the
# plugin, as .claude-plugin/types/claude-code/index.d.ts, when it loads it from a
# folder in a terminal, and names its version on their first line. Where they are
# missing or of another version, this starts Claude Code once, for at most a
# minute, to write them, and stops it: docs/development.md says what that start
# reads, sends and keeps. It needs `npm ci` first, for tsc, and python3, which
# makes the terminal.
set -eu

# Split on purpose: CLAUDE may be a command with arguments.
claude=${CLAUDE:-claude}
# Not `pwd` alone: Claude Code knows the folder it trusts by its path without symlinks.
root=$(cd "$(dirname "$0")/.." && pwd -P)
tsc="$root/node_modules/.bin/tsc"
types="$root/.claude-plugin/types/claude-code/index.d.ts"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/lossless-typecheck.XXXXXX")

if [ ! -x "$tsc" ]; then
  echo "== no tsc at $tsc: run npm ci first" >&2
  exit 1
fi

# The first word of `claude --version`: `2.1.291 (Claude Code)`, or a version with a suffix.
version=$($claude --version | sed -n 's/^\([0-9][^ ]*\).*/\1/p' | head -n 1)
if [ -z "$version" ]; then
  echo "== the version of $claude could not be read" >&2
  exit 1
fi
written="// Written by Claude Code $version."

if [ "$(head -n 1 "$types" 2>/dev/null || true)" != "$written" ]; then
  if ! command -v python3 > /dev/null; then
    echo "== no python3 on PATH: it makes the terminal Claude Code writes its declarations in" >&2
    exit 1
  fi
  echo "== writing the declarations of Claude Code $version"
  mkdir "$scratch/config"
  # Not left to the dialog: until the folder is trusted, no plugin is loaded from it.
  node -e 'console.log(JSON.stringify({ projects: { [process.argv[1]]: { hasTrustDialogAccepted: true } } }))' \
    "$root" > "$scratch/config/.claude.json"
  # Not `claude -p`: by 2.1.296 it loads the plugin and writes no declarations.
  (cd "$root" && exec env -i HOME="$HOME" PATH="$PATH" TERM=xterm CLAUDE_CONFIG_DIR="$scratch/config" \
    DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    python3 -I - "$types" "$written" $claude --setting-sources '' --plugin-dir "$root") \
    > "$scratch/start.log" 2>&1 << 'EOF' || true
import os, pty, select, signal, sys, time

types, written, *command = sys.argv[1:]


def size_written():
    try:
        with open(types, encoding="utf-8", errors="replace") as f:
            return os.fstat(f.fileno()).st_size if f.readline().rstrip("\n") == written else 0
    except OSError:
        return 0


pid, terminal = pty.fork()
if pid == 0:
    os.execvp(command[0], command)
end = time.monotonic() + 60
size, since = 0, 0.0
while time.monotonic() < end:
    now = size_written()
    if now != size:
        size, since = now, time.monotonic()
    # Not stopped at the first line: the rest of the file, and the declarations beside it, come after it.
    if size and time.monotonic() - since > 2:
        break
    if select.select([terminal], [], [], 0.2)[0]:
        try:
            shown = os.read(terminal, 65536)
        except OSError:
            break
        if not shown:
            break
        sys.stdout.buffer.write(shown)
try:
    os.killpg(pid, signal.SIGKILL)
except (ProcessLookupError, PermissionError):
    pass
# Not waited for with the terminal open: output nobody reads can keep a process from ending.
os.close(terminal)
os.waitpid(pid, 0)
EOF
  if [ "$(head -n 1 "$types" 2>/dev/null || true)" != "$written" ]; then
    echo "== Claude Code $version did not write its declarations to $types" >&2
    # Not as it is: drawn for a terminal, it would clear and recolour the one you read this in.
    LC_ALL=C tr -cd '\n\40-\176' < "$scratch/start.log" >&2
    exit 1
  fi
fi
echo "== declarations: $written"

echo "== the working tree"
(cd "$root" && "$tsc" -p tsconfig.hooks.json)

# What the type check of the hook file reads, and nothing else: the configs, src/ and hooks/, in
# which nothing git ignores is kept, and the declarations beside them.
copy_to() {
  mkdir -p "$1/.claude-plugin"
  cp "$root"/tsconfig*.json "$1/"
  cp -R "$root/src" "$root/hooks" "$1/"
  cp -R "$root/.claude-plugin/types" "$1/.claude-plugin/types"
}

copy_to "$scratch/unbroken"
if ! (cd "$scratch/unbroken" && "$tsc" -p tsconfig.hooks.json) > "$scratch/unbroken.log" 2>&1; then
  echo "== a copy with no patch applied fails: the copies below would fail for being copies" >&2
  cat "$scratch/unbroken.log" >&2
  exit 1
fi
echo "== an unbroken copy: passed"

failed=0
for patch in "$root"/test/fixtures/typecheck/*.patch; do
  name=$(basename "$patch" .patch)
  copy="$scratch/$name"
  copy_to "$copy"
  if ! patch -p1 -s -N -d "$copy" < "$patch"; then
    echo "== $name: the patch no longer applies to hooks/move-out.ts; make it again" >&2
    failed=1
    continue
  fi
  if (cd "$copy" && "$tsc" -p tsconfig.hooks.json) > "$scratch/$name.log" 2>&1; then
    echo "== $name: the type check passed a hook file broken this way" >&2
    failed=1
  elif grep -q "^hooks/move-out\.ts([0-9,]*): error TS2345: Argument of type 'EngineInterface' is not assignable" "$scratch/$name.log" &&
    ! grep -v '^hooks/move-out\.ts(' "$scratch/$name.log" | grep -q 'error TS'; then
    echo "== $name: failed, as it should"
    # Indented: a line that begins as tsc's does is an error annotation to a CI that reads tsc's output, on a run that passed.
    grep -m 1 "error TS2345" "$scratch/$name.log" | cut -c1-200 | sed 's/^/   /'
  else
    echo "== $name: the type check failed, but not where Claude Code's \$ is handed to the hook file's shapes" >&2
    cat "$scratch/$name.log" >&2
    failed=1
  fi
done

# Left for the system to clear: copies of src/, hooks/, the configs and Claude Code's declarations, and what a start of Claude Code kept, in a directory only its owner can read.
echo "(copies in $scratch)"
exit "$failed"
