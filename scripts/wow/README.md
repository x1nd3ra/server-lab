# WoW scripts

Helper scripts for an AzerothCore + Playerbots server on Debian. Operators use them through aliases; see the [daily operations guide](../../docs/wow/30-daily-operations.md) and the [alias reference](../../docs/reference/bashrc-aliases.md). Read a script before using one that changes databases or configuration files.

## Migrated native installation

Source [acore-admin.bash](acore-admin.bash) from the administrator's interactive Bash configuration, after any existing WoW aliases or functions. Its defaults are the `azerothcore` service account, the runtime under `/opt/azerothcore`, the root-owned scripts in `/usr/local/lib/server-lab/wow` and archives in `/srv/backups/azerothcore`. To use other values, set `ACORE_USER`, `ACORE_ROOT`, `ACORE_SCRIPT_DIR`, `ACORE_BACKUP_DIR`, `ACORE_BUILD_JOBS`, `ACORE_AUTH_SESSION` or `ACORE_WORLD_SESSION` before sourcing the file.

Install the archive and configuration scripts from the reviewed checkout. A wrapper prints `Script missing: PATH` until its script is installed. Reinstall after any script changes.

~~~bash
sudo install -d -o root -g root -m 0755 /usr/local/lib/server-lab/wow
sudo install -o root -g root -m 0644 \
    ~/server-lab/scripts/wow/wow-{archive-settings,backup,restore,config-update,config-overwrite,config-revert}.sh \
    /usr/local/lib/server-lab/wow/
~~~

- Run `wow-status` for a read-only snapshot of the server processes, tmux sessions, TCP listeners, MySQL service, free disk space and age of the newest completed backup. It may prompt for your sudo password. Backup age uses the completion marker’s modification time. Use `wow-restore --check` to verify archive contents.
- `wow-start` submits auth first and world second, and checks that each process is visible in its tmux pane. Run `wow` to inspect world startup, then enter the realm with a client to confirm readiness.
- `wow-stop` sends `server shutdown 20` to world, waits for it to exit, then sends Ctrl+C to auth. This works for a directly launched server and one running in the foreground of the first-start shell. If the shell stays open after shutdown, attach with `wow` or `wow-auth` and type `exit` at the shell prompt before a routine start.
- `wow-build [JOBS]` is for rebuilds. It refuses until the first configure from the install chapter has created `build/CMakeCache.txt`. Then it runs CMake configure, build and install with both servers stopped. `wow-compile [JOBS]` does the same after a clean. JOBS defaults to `ACORE_BUILD_JOBS`.
- `wow-update` fetches and previews upstream changes for the core and every Git checkout under `modules/`. `wow-updatemods` previews the modules only. Use the migrated upgrade guide to apply reviewed commits.
- `wow-conf` lists the `.conf` files. `wow-conf NAME` opens one, by full or partial name. `wow-world` is `wow-conf worldserver`. This replaces `wow-pb`, `wow-ah` and `wow-tm`. The file no longer defines or removes those names. Delete the old aliases from `~/.bashrc`, or replace them with your own one-liners such as `wow-pb() { wow-conf playerbots; }`.
- `wow-config-update` runs the interactive Config Merger as `azerothcore`, with a snapshot under `/var/lib/azerothcore/wow-config-update-backups`. The split source/runtime paths passed a disposable fixture test. The migrated command has yet to run on Debian.
- `wow-config-overwrite` resets configs to templates. Review database connection and updater settings before restarting after a reset. `wow-config-revert` restores a selected reset or pre-revert snapshot. Both use `/var/lib/azerothcore/wow-config-overwrite-backups` and require stopped servers and typed confirmation. The nine-stage overwrite/revert harness passed with split paths on a disposable fixture.
- `wow-backup`, `wow-backup-full` and `wow-restore` use the migrated archive paths. Set `WOW_STANDARD_DBS` and `WOW_FULL_DBS` to space-separated database names to override their defaults. Verification and restore require the selected profile to match the manifest. For an older archive, use its original list. Existing default format-1 archives need no conversion.

The shortcut mock suite and the CMake rebuild fixture passed on disposable Debian. Run `bash scripts/wow/tests/test-start-stop-tmux.sh` on an idle disposable Linux machine with Bash, tmux and procps. It uses a private tmux socket and stand-in programs under the test account. Both launch layouts passed with Debian 13 tmux 3.5a. The maintainer’s earlier live check on 28 November 2026 covered the previous implementation. Client login on this revision remains to be checked.

## Scripts and test status

"Debian" means the maintainer ran it on their own server and reported the result. "Sandbox" means an AI agent ran it with mock commands. Full history is in [ROADMAP.md](../../ROADMAP.md).

| Script | Alias | Tested | Where |
|---|---|---|---|
| `wow-start.sh` | `wow-start` | Syntax check, mock test, real start: both sessions started, login worked | Debian, 4 Nov 2026 |
| `wow-backup.sh` | `wow-backup`, `wow-backup-full` | Mock harness (12 stages); real MySQL 8.4.11 on a throwaway instance (9 stages, with `wow-restore`); live Standard and Full archives | Debian, 4-5 Nov 2026 |
| `wow-restore.sh` | `wow-restore` | Mock suite (16 stages); real MySQL on a throwaway instance; two live restore drills | Sandbox; Debian, 5 Nov 2026 |
| `wow-config-update.sh` | `wow-config-update` | Reviewed against the Config Merger source; mock test; run on the live config: snapshot created, no missing options in 2 main and 4 module configs | Debian, 4 Nov 2026 |
| `wow-config-overwrite.sh` | `wow-config-overwrite` | 9-stage harness on a disposable fixture (not the live config); real `pgrep` process-name check confirmed against both running servers | Debian, 4 Nov 2026 |
| `wow-config-revert.sh` | `wow-config-revert` | Same harness and check as `wow-config-overwrite.sh` | Debian, 4 Nov 2026 |

Nothing here is tested on other systems. The scripts are written for the maintainer's Debian 13 layout under `/root`.

## What each script does

**`wow-start.sh`**
- Checks that `tmux` exists and that `authserver` and `worldserver` exist and are executable in `~/azerothcore-wotlk/env/dist/bin/`.
- For each of `wow-auth` and `wow-world`: skips it if the tmux session exists. Otherwise creates a detached session in the binary directory and sends `./authserver` or `./worldserver` to that session's pane.
- Reports a failed session creation or send, and exits with a failure status. If the session exists but the command could not be sent, the session stays open for inspection.
- Success means the commands were submitted. It does not prove the server finished starting.
- A shell stays open in each session if a server process exits, so the output can be read.

**`wow-backup.sh`** and **`wow-restore.sh`**: see the [backup and restore guide](../../docs/wow/40-backup-restore.md) and the header comment of each script.

`wow-backup.sh` runs one `mysqldump` per database with `--lock-all-tables`. That takes a global read lock for the length of that one dump and releases it before the next. See the [mysqldump reference](https://dev.mysql.com/doc/refman/8.4/en/mysqldump.html).

**`wow-config-update.sh`**
- Checks its prerequisites and makes a private snapshot of the installed configuration directory.
- Checks the required paths, Python 3, the main configuration files and their templates, and access to the configuration directories. Warns about module templates that have no live `.conf` file, because the upstream merger skips them.
- Runs the Config Merger for `both` (authserver and worldserver) and `modules`, interactively.
- The upstream merger also writes timestamped per-file `.bak` copies when it adds options, but it does not check that a backup copy succeeded before writing (source review of the [Playerbots-fork merger](https://github.com/mod-playerbots/azerothcore-wotlk/blob/Playerbot/apps/config-merger/python/config_merger.py)). The script's own full snapshot is the safeguard: it aborts if that snapshot fails.
- The snapshot goes to `~/wow-config-update-backups/` and gets a `COMPLETE` marker only after the copy succeeds.
- Stops if a merger process returns a non-zero status.
- Keep the snapshot for reference.

**`wow-config-overwrite.sh`**
- Exceptional reset tool, not an update tool. Use `wow-config-update` when the Config Merger is enough.
- Refuses to run while `authserver` or `worldserver` is running (checked with `pgrep`).
- Previews every target and needs the exact phrase `OVERWRITE CONFIGS`.
- Snapshots the targets under `$HOME/wow-config-overwrite-backups/` first, recording each as existing or newly created.
- Main templates come from `env/dist/etc/*.conf.dist`; module templates from each module's `conf/` directory. Existing custom values in the listed files are replaced.
- A manifest in each snapshot records whether each target was `EXISTING` or `NEW`. The snapshot is marked complete only after every pre-existing target is copied. It then copies and verifies each template.

**`wow-config-revert.sh`**
- Lists complete overwrite and pre-revert snapshots, newest first.
- After you pick one and type `REVERT CONFIGS`, it restores files recorded as existing and removes files recorded as newly created.
- Makes a fresh snapshot of the affected files first, so the pre-revert state can be reapplied.
- Refuses to run while `authserver` or `worldserver` is running.

## How the aliases call the scripts

Each alias runs the script with Bash, so the script needs no executable permission and no `./`:

~~~bash
bash "$SERVER_LAB_DIR/scripts/wow/wow-start.sh"
~~~

`SERVER_LAB_DIR` is set near the top of the alias block in `/root/.bashrc`.

## Running the tests

From the repository root, run ShellCheck on all tracked Bash files. The `-x`
option follows sourced helpers.

~~~bash
git ls-files -z -- '*.sh' '*.bash' | xargs -0 shellcheck -x
~~~

Config scripts. The test builds a disposable fake AzerothCore tree under `/tmp` and leaves it in place for inspection. It does not read or change the real `~/azerothcore-wotlk` configuration. Its process-running branch uses a `pgrep` stub; the real `pgrep -a -x` check was confirmed separately on 4 November 2026 with both servers running.

~~~bash
bash "$SERVER_LAB_DIR/scripts/wow/tests/test-config-overwrite.sh"
~~~

Backup script with mock `pgrep`, `mysql` and `mysqldump` (builds a fake AzerothCore tree under `/tmp`, does not contact MySQL, keeps its workspace):

~~~bash
bash "$SERVER_LAB_DIR/scripts/wow/tests/test-backup.sh"
~~~

Restore script with a mock database (no MySQL needed). The suite checks Standard
and Full scope, cancellation, interrupted imports, recovery from the safety backup,
and rejection of damaged archives.

~~~bash
bash "$SERVER_LAB_DIR/scripts/wow/tests/test-restore.sh"
~~~

Backup and restore against real MySQL (needs root):

~~~bash
bash "$SERVER_LAB_DIR/scripts/wow/tests/test-backup-mysql.sh"
~~~

The MySQL test also exercises custom database lists, checks the core and module commit IDs as root, and kills an active import after a committed change. It uses the reported safety archive to recover the prior data. Set `WOW_TEST_LEGACY_BACKUP` to a trusted copy of the earlier backup script to include a format-1 compatibility drill.

The MySQL test:
- starts a throwaway MySQL instance in `/var/tmp`, on a private Unix socket, with TCP networking and the MySQL X Plugin off where supported, and ignoring option files;
- runs real Standard and Full backups, imports them into a second throwaway instance, and checks data and database objects;
- runs the real `wow-restore.sh` against the throwaway instance (stage 9);
- mocks `pgrep`, so it can run while the WoW servers are running;
- never touches the system MySQL socket, the `acore_*` databases or the live configuration;
- removes its workspace on success. On failure it stops its MySQL process and keeps the workspace and logs.

The throwaway instance is prepared with `mysqld --initialize-insecure` ([MySQL reference](https://dev.mysql.com/doc/refman/8.4/en/data-directory-initialization.html)).

If the logs suggest an AppArmor denial for `mysqld` using `/var/tmp`, read the exact denial. Do not disable AppArmor and do not use the production datadir.
