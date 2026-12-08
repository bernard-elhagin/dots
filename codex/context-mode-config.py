"""Read-only checks for the Codex installer (Python 3.11+)."""
import sys
import tomllib
from pathlib import Path

PLUGIN = "context-mode@context-mode"
SOURCE = "https://github.com/mksglu/context-mode.git"


def load(path):
    with path.open("rb") as stream:
        return tomllib.load(stream)


def matches_baseline(current, baseline):
    # Setup writes its marketplace and per-hook trust records into config.toml.
    # Preserve the installer's normal drift handling for all other settings.
    for section, key in (("marketplaces", "context-mode"), ("plugins", PLUGIN)):
        if key not in baseline.get(section, {}):
            current.get(section, {}).pop(key, None)
        if section not in baseline and not current.get(section):
            current.pop(section, None)
    hooks = current.get("hooks", {})
    states = hooks.get("state", {})
    for key in list(states):
        if key.startswith(PLUGIN + ":") and key not in baseline.get("hooks", {}).get("state", {}):
            del states[key]
    if not states and "state" not in baseline.get("hooks", {}):
        hooks.pop("state", None)
    if not hooks and "hooks" not in baseline:
        current.pop("hooks", None)
    return current == baseline


def marketplace_ready(home, config):
    market = config.get("marketplaces", {}).get("context-mode", {})
    manifest = home / ".tmp/marketplaces/context-mode/.agents/plugins/marketplace.json"
    return market.get("source") == SOURCE and manifest.is_file()


def missing(home, config):
    if not marketplace_ready(home, config):
        yield "marketplace"
    cache = home / "plugins/cache/context-mode/context-mode"
    if not any(cache.glob("*/cli.mjs")):
        yield "plugin files"
    if not config.get("plugins", {}).get(PLUGIN, {}).get("enabled"):
        yield "plugin enablement"
    if not any(key.startswith(PLUGIN + ":") for key in config.get("hooks", {}).get("state", {})):
        yield "hook trust"


if __name__ == "__main__":
    action, path, *args = sys.argv[1:]
    config_path = Path(path)
    try:
        config = load(config_path) if config_path.is_file() else {}
        if action == "matches":
            sys.exit(0 if matches_baseline(config, load(Path(args[0]))) else 1)
        if action == "marketplace":
            sys.exit(0 if marketplace_ready(config_path.parent, config) else 1)
        if action == "check":
            print(", ".join(missing(config_path.parent, config)))
        else:
            raise ValueError(f"unknown action {action}")
    except (OSError, ValueError, AttributeError) as error:
        sys.exit(str(error))
