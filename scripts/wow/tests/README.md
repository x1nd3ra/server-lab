## Running the tests

From the repository root, run ShellCheck on all tracked Bash files. The `-x`
option follows sourced helpers.

~~~bash
git ls-files -z -- '*.sh' '*.bash' | xargs -0 shellcheck -x
~~~

Run `bash scripts/wow/tests/test-install-path.sh` to check missing installation paths and source checkout selection with a disposable installation. Run `bash scripts/wow/tests/test-acore-admin.sh` to verify startup preflight and shortcut argument passing.

Config scripts. The test builds a disposable fake AzerothCore tree under `/tmp` and leaves it in place for inspection. It does not read or change the real `~/azerothcore-wotlk` configuration. Its process-running branch uses a `pgrep` stub; the real `pgrep -a -x` check was confirmed separately on 4 November 2026 with both servers running.

~~~bash
bash "scripts/wow/tests/test-config-overwrite.sh"
~~~

Backup script with mock `pgrep`, `mysql` and `mysqldump` (builds a fake AzerothCore tree under `/tmp`, does not contact MySQL, keeps its workspace):

~~~bash
bash "scripts/wow/tests/test-backup.sh"
~~~

Restore script with a mock database (no MySQL needed). The suite checks Standard
and Full scope, cancellation, interrupted imports, recovery from the safety backup,
and rejection of damaged archives.

~~~bash
bash "scripts/wow/tests/test-restore.sh"
~~~

Backup and restore against real MySQL (needs root):

~~~bash
bash "scripts/wow/tests/test-backup-mysql.sh"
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

Run `bash scripts/wow/tests/test-start-stop-tmux.sh` on an idle disposable
host with real tmux. It uses a private socket and stand-in servers to check
startup failure output, retry after closing a dead pane, and orderly shutdown.
On failure it prints fixture events, pane state, and process ownership of the
terminal before cleanup. ShellCheck is a contributor check.
