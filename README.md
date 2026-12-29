# iCloud Backup Script

Small POSIX shell script to back up iCloud Drive with Borg on macOS, even if it is larger than the free disk space.

## How it works

The script scans the whole iCloud Drive (or only the folders in `ICLOUD_BACKUP_DIRS`) and then:

1. Finds the files that are new or changed since the last backup
2. Splits them into batches that fit on your disk. If there is more than one, each batch except for the last is downloaded (materialized), stored in a temporary Borg archive and evicted again
3. Downloads the remaining files and runs `borg create` to create the actual archive. It always contains all files, but Borg reuses the data of unchanged files and of the batches without reading them
4. Evicts the downloaded files to free disk space and deletes the temporary archives. Files that were already available offline before the backup stay available

Usually, there are only a few changes, so there is just one batch and no temporary archive.

### Batches

- By default, a batch uses up to half of the free disk space. Set `ICLOUD_BATCH_SIZE_GB` to change this.
- Batches require macOS 14 or newer. On older versions, everything is downloaded at once, so use `ICLOUD_BACKUP_DIRS` to back up folders one after another.
- Files are never split, so a file that is larger than a batch is downloaded on its own. It has to fit on the disk.
- If the script is interrupted, the next run continues after the last finished batch.
- Temporary archives are named `icloud-batch-…`. They are deleted after the next complete backup. Don't delete them before that, or their files have to be downloaded again.

### Incremental downloads

After each backup, the script remembers the modification time and size of all backed-up files. In the next run, only files where one of these differs are downloaded. Borg is run with `--files-cache=mtime,size` so that it makes the same decision.

- The first run downloads everything, batch by batch. This also happens after Borg's local cache was deleted, when using a different repository, or on a different Mac.
- Only downloading changed files requires macOS 14 or newer. Older versions replace evicted files with `.icloud` placeholders, so everything has to be downloaded every time.
- A file that was changed without changing its modification time or size is not noticed.
- The file lists are stored in `icloud-backup` inside Borg's cache directory for the repository. Each archive also contains an empty `files-cache-marker` file from there, which keeps Borg from forgetting unchanged files.

## Improving the Performance (optional)

Downloading and evicting is done using `brctl` (bird CLI) by default which comes with macOS.

However, `brctl download` just requests the download asynchronously. If Borg read files that are still being downloaded, it would see them as "changed during backup" and might back them up again the next time (see [borg/discussions/8676](https://github.com/borgbackup/borg/discussions/8676)). The script therefore reads each file that isn't available yet, which waits for its download.

Instead, a custom cloud file manager like [Cloud File CLI (heichel/cloudfile)](https://github.com/heichel/cloudfile) can be used that offers a synchronous option. Just follow the installation instructions and set the `DOWNLOAD_COMMAND` env variable.

## Prerequisites

- macOS (includes `brctl`)
- [BorgBackup](https://www.borgbackup.org/) 1.2 or 1.4
- Set up a Borg repository (see [docs](https://borgbackup.readthedocs.io/en/1.4-maint/usage/init.html)). A great option for affordable backup storage compatible with Borg is a Storage Box from [Hetzner](https://hetzner.cloud/?ref=ikQf2yXpAaDp)*
- [1Password CLI (`op`)](https://developer.1password.com/docs/cli/)
- Add item with the Borg repository password to your 1Password vault
- Standard tools included in macOS: `find`, `stat`, `awk`, `sh`, …
- Optional: [Cloud File CLI (heichel/cloudfile)](https://github.com/heichel/cloudfile)

## Configuration

1. Copy `.env.example` to `.env`.
2. Fill in all required values.

Required variables:

- `BORG_REPO`: Borg repository URL/path
- `OP_REFERENCE_PASSWORD`: 1Password secret reference to the Borg passphrase

Optional variables:

- `ICLOUD_BACKUP_DIRS`: newline-delimited list of folder paths inside iCloud Drive, if you don't want to back up everything
- `ICLOUD_BATCH_SIZE_GB`: how many GB to download at once (whole number);
  defaults to half of the free disk space
- `ICLOUD_DRIVE_ROOT`: defaults to
  `$HOME/Library/Mobile Documents/com~apple~CloudDocs`
- `DOWNLOAD_COMMAND`: command used before backup for each new or changed file;
  defaults to `brctl download` (recommendation: use `cloudfile materialize-sync`)
- `EVICT_COMMAND`: command used after backup for each file that wasn't available offline before;
  defaults to `brctl evict` (recommendation: use `cloudfile evict`)

Example:

```env
BORG_REPO='ssh://backup/~/iCloud-Test'
OP_REFERENCE_PASSWORD='op://Personal/Borg/credential'
ICLOUD_DRIVE_ROOT="$HOME/Library/Mobile Documents/com~apple~CloudDocs"
DOWNLOAD_COMMAND="cloudfile materialize-sync"
EVICT_COMMAND="cloudfile evict"
```

## Usage

Run from the repository root:

```sh
sh backup.sh
```

The script loads `.env`, reads `BORG_PASSPHRASE` via `op read`, then backs up iCloud Drive.

## Notes

- Only files that were evicted before the backup are evicted again. If the script is interrupted, the next run evicts what was left over.
- iCloud's trash is not backed up. Neither is data that apps store in their own iCloud folders outside of `ICLOUD_DRIVE_ROOT` (e.g. Pages or Obsidian).
- `ICLOUD_BACKUP_DIRS` is newline-delimited so paths can include spaces.
- Missing folders are skipped with an error message.
- Archives are named `YYYY-MM-DDTHH-MM-SS-iCloud_Drive` with the local timestamp. When using `ICLOUD_BACKUP_DIRS`, each folder gets its own archive with the name of the folder instead (`/`, spaces, `:`, `{` and `}` in the folder become `_`).
- The Borg repository is checked before anything is downloaded. If the passphrase can't be read or the repository can't be accessed, the script stops right away.
- Borg warnings (e.g. a file changed during backup or couldn't be read) and folders that fail to back up don't stop the run.
- Exit status: `0` = success, `3` = finished with Borg warnings, `130` = interrupted with Ctrl-C, anything else = error (at least one folder wasn't backed up).
