import getpass
import os
import re
import tempfile
import warnings
from pathlib import Path

warnings.simplefilter("error", getpass.GetPassWarning)
try:
    password = getpass.getpass("AzerothCore database password: ")
except (getpass.GetPassWarning, EOFError):
    raise SystemExit("Open an interactive Debian SSH session and try again.")
if not re.fullmatch(r"[0-9a-f]{48}", password):
    raise SystemExit("Use the 48-character password generated in step 6.")

def connection(database):
    return f'"127.0.0.1;3306;acore;{password};{database}"'

config_dir = Path("/opt/azerothcore/env/dist/etc")
settings = {
    "authserver.conf": {
        "LoginDatabaseInfo": connection("acore_auth"),
    },
    "worldserver.conf": {
        "LoginDatabaseInfo": connection("acore_auth"),
        "WorldDatabaseInfo": connection("acore_world"),
        "CharacterDatabaseInfo": connection("acore_characters"),
        "DataDir": '"/opt/azerothcore/env/dist/bin"',
    },
    "modules/playerbots.conf": {
        "PlayerbotsDatabaseInfo": connection("acore_playerbots"),
        "Playerbots.Enabled": "1",
        "Playerbots.RandomBotAutologin": "0",
        "Playerbots.MinRandomBots": "0",
        "Playerbots.MaxRandomBots": "0",
    },
}

updates = {}
for name, values in settings.items():
    path = config_dir / name
    source = path if path.exists() else path.with_suffix(".conf.dist")
    try:
        content = source.read_text(encoding="utf-8")
    except OSError as error:
        raise SystemExit(f"Could not read {source}: {error.strerror}")
    for key, value in values.items():
        pattern = rf"^[ \t]*{re.escape(key)}[ \t]*=.*$"
        content, matches = re.subn(
            pattern, lambda _: f"{key} = {value}", content, flags=re.MULTILINE
        )
        if matches != 1:
            raise SystemExit(f"{source}: expected one active setting for {key}.")
    updates[path] = content

with tempfile.TemporaryDirectory(dir=config_dir) as staging:
    staged = {}
    for i, (path, content) in enumerate(updates.items()):
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=staging, prefix=f"{i}-", delete=False
        ) as output:
            output.write(content)
        staged[path] = output.name
    for path, temporary_path in staged.items():
        os.replace(temporary_path, path)
        print(f"Configured {path}")
