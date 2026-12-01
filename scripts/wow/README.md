# AzerothCore admin commands

Run `wow-help` in your Debian admin shell for this reference.

```text
Daily
  wow-help                Show this reference
  wow-status              Show processes, sessions, ports, MySQL, disk and backup age
  wow-start               Start auth, then world
  wow-start-auth          Start auth only
  wow-start-world         Start world only
  wow-stop                Shut down world, then auth
  wow-auth / wow-world    Attach to the corresponding console (detach: Ctrl+b, then d)

Configuration
  wow-cfg-auth            Edit authserver.conf
  wow-cfg-world           Edit worldserver.conf
  wow-cfg-pb              Edit the Playerbots config
  wow-conf [NAME]         List configs, or open one by name
  wow-config-update       Merge new template options interactively
  wow-config-overwrite    Reset configs to templates after confirmation
  wow-config-revert       Restore a selected reset or pre-revert snapshot

Backups
  wow-backup              Back up the Standard database list and configs
  wow-backup-full         Back up the Full database list and configs
  wow-restore --check     Verify archive contents
  wow-restore             Select an archive to restore its databases

Updates and builds
  wow-update              Fetch and preview core and module changes
  wow-updatemods          Fetch and preview module changes
  wow-update-pull core | modules | module NAME
                          Fast-forward the selected source checkout(s)
  wow-build [JOBS]        Reconfigure, rebuild and install
  wow-compile [JOBS]      Reconfigure, clean-build and install
```

## Pull source updates

Start with `wow-update` (core and modules) or `wow-updatemods` (modules only) to see incoming commits. Then choose one target.

| Command | Checkouts updated |
| --- | --- |
| `wow-update-pull core` | Core only |
| `wow-update-pull modules` | Every Git checkout discovered directly under `src/modules/` |
| `wow-update-pull module NAME` | One module, using the exact folder name shown in the preview |

Each clean checkout advances only if Git can move its current branch forward to its configured upstream. Local edits, staged changes, untracked files, local-only commits and unfinished Git operations require attention. If one module fails, the command continues with the remaining modules and returns status 1. Earlier updates stay in place. The summary counts the checkouts that advanced. Inspect the reported repository before retrying.

The pull command ends after updating source. Building, changing live configurations, applying database updates and restarting the server are separate administrator actions.

## Account and directories

Use your normal sudo account. The shortcuts open consoles and edit configs as the `azerothcore` service account. The runtime is under `/opt/azerothcore/env/dist` and backups go to `/srv/backups/azerothcore`.

## Load the shortcuts

With the checkout at `~/server-lab`, put this line at the end of `~/.bashrc` and open a new terminal. To reload after an update, run the same line in your current Bash shell.

```bash
source ~/server-lab/scripts/wow/acore-admin.bash
```

Install the archive and configuration scripts from your checkout. A wrapper prints `Script missing: PATH` until its script is installed. Reinstall after any script changes.

~~~bash
sudo install -D -o root -g root -m 0644 \
    ~/server-lab/scripts/wow/lib/bash/ui.sh /usr/local/lib/server-lab/wow/lib/bash/ui.sh &&
sudo install -o root -g root -m 0644 \
    ~/server-lab/scripts/wow/wow-{archive-settings,backup,restore,config-update,config-overwrite,config-revert}.sh \
    /usr/local/lib/server-lab/wow/
~~~

## Calling a script directly

The shortcuts supply the installation directory and run each script under the appropriate account. For a direct call to a backup, restore, or config script, set `ACORE_DIR` to the installation directory containing `env/dist`. If you use `sudo`, pass the value with `env` after `sudo` so the script receives it.

Config update and overwrite look for the source checkout under `$ACORE_DIR/src`. Set `ACORE_SOURCE_DIR` if your checkout lives elsewhere. Direct archive verification with `wow-restore.sh --check` needs only the backup location. An interactive restore needs the installation path to make its safety backup.

## Check startup

Run `wow-status`, then `wow-start`. Before starting either process, `wow-start` checks that the service account can execute both server binaries. If either check fails, it prints the path and starts neither server. The individual shortcuts `wow-start-auth` and `wow-start-world` check only the requested binary. Run `wow-status` again after entering the realm. Check that both processes and their TCP listeners appear.
