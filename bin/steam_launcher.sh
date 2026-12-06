#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf 'Usage: %s [search words...]\n       %s --list\n' "${0##*/}" "${0##*/}"
    printf 'Open a temporary floating picker; Enter launches on workspace 3, Esc cancels.\n'
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
esac

if [[ "${1:-}" == --picker ]]; then
    shift
elif [[ "${1:-}" != --list ]]; then
    command -v xfce4-terminal >/dev/null 2>&1 || {
        printf 'Missing required command: xfce4-terminal\n' >&2
        exit 1
    }
    script_path="$(readlink -f -- "${BASH_SOURCE[0]}")"
    exec xfce4-terminal --disable-server --class=SteamLauncher \
        --title='Steam Launcher' --geometry=100x28 --hide-menubar \
        --hide-toolbar --hide-scrollbar --execute bash "$script_path" --picker "$@"
fi

for dependency in python3; do
    command -v "$dependency" >/dev/null 2>&1 || {
        printf 'Missing required command: %s\n' "$dependency" >&2
        exit 1
    }
done

# Both the picker and --list use the same launch history and decay rate.
launch_history() {
    python3 - "$@" 3<&0 <<'PYTHON'
import fcntl
import json
import math
import os
import pathlib
import subprocess
import sys
import tempfile
import time

state = pathlib.Path(os.environ.get('XDG_STATE_HOME') or pathlib.Path.home() / '.local/state')
directory = state / 'steam-launcher'
path = directory / 'launch-counts.json'
half_life = 30 * 86400


def scores(now):
    try:
        with path.open() as source:
            legacy_time = os.fstat(source.fileno()).st_mtime
            history = json.load(source)
    except FileNotFoundError:
        return {}
    if not isinstance(history, dict):
        raise ValueError('Expected launch history by app ID')
    result = {}
    for appid, entry in history.items():
        # Old launch counts have no dates. Use the last history update as their baseline.
        if type(entry) is int:
            score, stamp = entry, legacy_time
        elif isinstance(entry, dict):
            score, stamp = entry.get('score'), entry.get('updated')
        else:
            raise ValueError('Invalid launch history entry')
        if any(type(n) not in (int, float) or not math.isfinite(n) or n < 0 for n in (score, stamp)):
            raise ValueError('Invalid launch score or timestamp')
        result[appid] = score * 0.5 ** (max(0, now - stamp) / half_life)
    return result


if sys.argv[1] == 'rank':
    try:
        weights = scores(time.time())
    except (OSError, ValueError) as exc:
        print(f'Could not read launch history: {exc}', file=sys.stderr)
        weights = {}
    with os.fdopen(3) as rows:
        games = [line.rstrip('\n').split('\t', 1) for line in rows]
    for appid, name in sorted(games, key=lambda g: (-weights.get(g[0], 0), g[1].casefold(), g[0])):
        print(f'{appid}\t{name}')
    sys.exit(0)

appid = sys.argv[2]
subprocess.Popen(
    ["steam", "steam://rungameid/" + appid],
    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    start_new_session=True,
)
try:
    directory.mkdir(parents=True, exist_ok=True)
    with (directory / 'history.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        now = time.time()
        weights = scores(now)
        weights[appid] = weights.get(appid, 0) + 1
        updated = {key: {'score': value, 'updated': now} for key, value in weights.items()}
        temporary = None
        try:
            with tempfile.NamedTemporaryFile(mode='w', dir=directory, delete=False) as output:
                temporary = pathlib.Path(output.name)
                json.dump(updated, output)
                output.write('\n')
            temporary.replace(path)
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)
except (OSError, ValueError) as exc:
    print(f'Game launch requested, but history could not be updated: {exc}', file=sys.stderr)
PYTHON
}

# Read Steam's local metadata; no API key, network request, or credentials needed.
games="$(python3 - <<'PY'
import os
import pathlib
import re
import sys


def read_vdf(path):
    text = path.read_text(encoding="utf-8-sig", errors="replace")
    tokens = re.findall(r'"(?:\\.|[^"\\])*"|[{}]|//[^\n]*', text)
    tokens = iter(t for t in tokens if not t.startswith('//'))

    def string(token):
        if not token.startswith('"'):
            raise ValueError('Expected quoted VDF string')
        return re.sub(r'\\(["\\])', r'\1', token[1:-1])

    def object_(nested=False):
        result = {}
        for token in tokens:
            if token == '}':
                if not nested:
                    raise ValueError('Unexpected closing brace')
                return result
            key = string(token)
            value = next(tokens)
            result[key] = object_(True) if value == '{' else string(value)
        if nested:
            raise ValueError('Unclosed VDF object')
        return result

    return object_()


home = pathlib.Path.home()
data = pathlib.Path(os.environ.get('XDG_DATA_HOME') or home / '.local/share')
roots = [data / 'Steam', home / '.steam/steam', home / '.steam/root',
         home / '.var/app/com.valvesoftware.Steam/.local/share/Steam']
libraries = set()
for root in roots:
    if not root.is_dir():
        continue
    libraries.add(root.resolve())
    path = root / 'steamapps/libraryfolders.vdf'
    try:
        folders = read_vdf(path).get('libraryfolders', {})
        for key, entry in folders.items():
            if not key.isdigit():
                continue
            location = entry.get('path') if isinstance(entry, dict) else entry
            if location:
                libraries.add(pathlib.Path(location).expanduser().resolve())
    except (OSError, ValueError, StopIteration, AttributeError) as exc:
        print(f'Could not read {path}: {exc}', file=sys.stderr)

games = {}
for library in sorted(libraries):
    for manifest in sorted((library / 'steamapps').glob('appmanifest_*.acf')):
        try:
            app = read_vdf(manifest)['AppState']
            appid, name = app['appid'], app['name']
            if not appid.isdigit() or not int(app.get('StateFlags', '0')) & 4:
                continue
            if not (library / 'steamapps/common' / app['installdir']).is_dir():
                continue
            # Compatibility runtimes and redistributables are not launchable games.
            if appid == '228980' or name.casefold().startswith(('proton', 'steam linux runtime')):
                continue
            name = ''.join(' ' if ord(c) < 32 or ord(c) == 127 else c for c in name)
            games[appid] = name
        except (OSError, ValueError, StopIteration, KeyError, TypeError) as exc:
            print(f'Skipping {manifest.name}: {exc}', file=sys.stderr)

for appid, name in games.items():
    print(f'{appid}\t{name}')
PY
)"

if [[ -z "$games" ]]; then
    printf 'No installed Steam games found in your Steam libraries.\n' >&2
    exit 1
fi

games="$(launch_history rank <<< "$games")"

if [[ "${1:-}" == --list ]]; then
    printf '%s\n' "$games"
    exit 0
fi

for dependency in fzf steam; do
    command -v "$dependency" >/dev/null 2>&1 || {
        printf 'Missing required command: %s\n' "$dependency" >&2
        exit 1
    }
done

if selection="$(printf '%s\n' "$games" | fzf --no-multi --delimiter=$'\t' \
    --with-nth=2.. --tiebreak=index --query="$*" --prompt='Steam > ' \
    --header='Frecency first, then A–Z | Enter: launch on workspace 3 | Esc: cancel' --height=100% --layout=reverse)"; then
    [[ -n "$selection" ]] || exit 0
else
    result=$?
    [[ "$result" == 1 || "$result" == 130 ]] && exit 0
    exit "$result"
fi

appid="${selection%%$'\t'*}"
if [[ ! "$appid" =~ ^[0-9]+$ ]]; then
    printf 'Invalid Steam App ID returned by the picker.\n' >&2
    exit 1
fi
command -v hyprctl >/dev/null 2>&1 || {
    printf 'Missing required command: hyprctl\n' >&2
    exit 1
}
if ! workspace_result="$(hyprctl dispatch 'hl.dsp.workspace.move({ workspace = "3", monitor = "DP-1" })' 2>&1)"; then
    printf 'Could not move workspace 3 to DP-1: %s\n' "$workspace_result" >&2
    exit 1
fi
if ! workspace_result="$(hyprctl dispatch 'hl.dsp.focus({ workspace = 3 })' 2>&1)"; then
    printf 'Could not switch to workspace 3: %s\n' "$workspace_result" >&2
    exit 1
fi
printf 'Launching %s...\n' "${selection#*$'\t'}"
launch_history launch "$appid"
