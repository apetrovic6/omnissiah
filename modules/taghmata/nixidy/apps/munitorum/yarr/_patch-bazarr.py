import os
import stat
import sys
import tempfile
from pathlib import Path

import yaml


def patch(path):
    try:
        source = path.open(encoding="utf-8")
    except FileNotFoundError:
        return  # Bazarr creates the config on first boot.
    with source:
        metadata = os.fstat(source.fileno())
        config = yaml.safe_load(source)

    if config is None:
        config = {}
    if not isinstance(config, dict):
        raise ValueError

    changed = False
    for app in ("sonarr", "radarr"):
        key = os.environ[f"{app.upper()}_API_KEY"]
        if not key:
            raise ValueError
        section = config.get(app, {})
        if not isinstance(section, dict):
            raise ValueError
        if section.get("apikey") != key:
            # Copy the mapping instead of mutating another section's YAML alias.
            config[app] = {**section, "apikey": key}
            changed = True
    if not changed:
        return

    with tempfile.TemporaryDirectory(dir=path.parent) as directory:
        temp = Path(directory) / path.name
        with temp.open("w", encoding="utf-8") as output:
            yaml.safe_dump(config, output, allow_unicode=True, sort_keys=False)
            output.flush()
            os.fchown(output.fileno(), metadata.st_uid, metadata.st_gid)
            os.fchmod(output.fileno(), stat.S_IMODE(metadata.st_mode))
            os.fsync(output.fileno())
        temp.replace(path)


if __name__ == "__main__":
    try:
        patch(Path(sys.argv[1]))
    except (KeyError, OSError, ValueError, yaml.YAMLError):
        # YAML diagnostics can quote lines containing credentials.
        sys.exit("Could not patch Bazarr API keys; check config YAML and permissions.")
