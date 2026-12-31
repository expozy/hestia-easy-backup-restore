# hestia easy backup restore

Two scripts for **Hestia Control Panel** that make it easy to back up accounts to SFTP storage and restore them on another server (or on the same one), from a menu. They also bring over what the account archives do not contain: PHP versions and extensions, `php.ini`, database settings, templates.

| Script | Where it runs | What it does |
|---|---|---|
| `hestia-export.sh` | Server A (the old or source server) | Collects the server settings into one file and uploads it next to the backups. With `--backup` it also makes fresh archives of all or chosen accounts. |
| `hestia-pull.sh` | Server B (the new or target server) | Shows the archives in the storage, restores one, some or all accounts, aligns the server settings and checks the sites. |

> **Status: tested in a lab with stand-ins, not on a production pair.** See "How it was tested". Try it with one small account first.

## How it works

![How it works: Server A uploads archives and settings to SFTP storage, Server B downloads and restores them](docs/how-it-works.svg)

`hestia-pull.sh` also works without `hestia-export.sh`. If the archives are already in the storage, you can restore accounts right away. You only miss the "Align" step.

## Mandatory requirements

| Requirement | Where |
|---|---|
| HestiaCP installed, and you are root | both servers |
| Hestia backups kept on an SFTP server that both servers can reach (host, port, user, password or key) | storage |
| The SFTP backup set up in Hestia (`/usr/local/hestia/conf/sftp.backup.conf` exists) | Server A, for `hestia-export.sh` (or use `-o` and upload the file yourself) |
| The user can log in over SSH/SFTP and list the folder with the archives | storage |
| `ssh` and `sftp` | both servers |
| Free disk space for the downloaded archives (in `/backup`) and for the restored accounts | Server B |
| A terminal: the pull script is interactive | Server B |
| `curl` and `jq`, and a Cloudflare API token with Zone → DNS → Edit and Zone → Zone → Read | Server B, only to change the address in Cloudflare |

Recommended: the same operating system and Hestia version on both servers. With different ones some packages may not match.

**Keep the storage private.** The archives contain whole sites, mail and databases. Do not keep them in a folder that a web server can open.

## Quick start

**On Server A** (as root):

```bash
wget https://raw.githubusercontent.com/expozy/hestia-easy-backup-restore/main/hestia-export.sh
chmod +x hestia-export.sh
./hestia-export.sh                  # the settings only
./hestia-export.sh --backup all     # the settings + a fresh backup of all accounts
```

**On Server B** (as root):

```bash
wget https://raw.githubusercontent.com/expozy/hestia-easy-backup-restore/main/hestia-pull.sh
chmod +x hestia-pull.sh
./hestia-pull.sh
```

1. Fill in host, port, user and BPATH (the folder with the archives), then choose **Connect** and type the password.
2. Choose **Align** first, if you ran `hestia-export.sh` on Server A.
3. Choose accounts to restore, or restore all.
4. Choose **Check the sites here**.
5. When everything works, point DNS to Server B, by hand or from the Cloudflare item.

With many or large archives, run it in `screen` or `tmux`. An interrupted download continues from where it stopped.

## The menu of hestia-pull.sh

1. Choose accounts to restore
2. Restore ALL accounts
3. Align Server B with Server A (also a report without changes, and undo)
4. Check the sites here, without waiting for DNS
5. Report on DNS, Cloudflare and SSL
6. Cloudflare: change the address of Server A to the address of Server B
7. Refresh the list of archives
8. Change the connection

## Options

`hestia-export.sh`

| Option | Meaning |
|---|---|
| `-o FOLDER` | only save the file there, no upload |
| `--backup all` or `--backup a,b` | also make fresh backups with `v-backup-user` |
| `-y` | no confirmation question before the backup |

`hestia-pull.sh`

| Option | Meaning |
|---|---|
| `-H HOST -p PORT -u USER -b PATH` | the connection |
| `-i FILE` | SSH key instead of a password |
| `-a ivan,petar` / `--all` | go directly to these accounts / to all of them |
| `--src-name` / `--dst-name` | the names shown for the two servers |
| `--cf-token-file FILE` | Cloudflare token from a file (`chmod 600`) |
| `--cf-old-ip` / `--cf-new-ip` | the old and the new address |
| `--plain` | numbered menus instead of arrows |

You can also put your own defaults at the top of `hestia-pull.sh`. Do not put a password there.

## What "Align" brings over

Applied item by item, after a question:

- PHP versions, packages, extensions from outside apt (such as ionCube), `php.ini`, the default PHP version;
- Hestia templates and hosting packages that are missing;
- database settings: compatibility, performance, and others set in `my.cnf`;
- extra apt packages, Apache modules, panel settings, firewall rules, time zone.

Shown for comparison only: the global configurations of nginx, Apache, mail, Redis and other services. They contain addresses and names of the old server, so they are not overwritten.

Most of these changes can be undone from the same menu. Installed packages and PHP versions are listed, but you remove them yourself.

## Safety

- `hestia-export.sh` changes nothing on Server A unless you use `--backup`. A fresh backup can make Hestia delete the oldest archive of the account, according to its package limit.
- `hestia-pull.sh` only reads from the storage.
- The storage password is typed into SSH itself and is not saved. The export script reads it from Hestia's own configuration at the moment of upload and does not print it.
- Passwords and keys in the collected configurations are replaced with `<removed>`. **Exception:** `php.ini` is taken whole, so check it if you keep passwords there. The profile is not encrypted.
- A restore over an existing account overwrites its files, databases and mail. The script asks first.
- Cloudflare records change only after you see the list and answer yes. The last change can be undone from the menu. The token is not saved and cannot be given on the command line.

## Limitations

- It is not a scheduler. Regular backups are still made by Hestia; these scripts add a fresh backup on demand and an easy restore.
- Only Hestia `.tar` archives named `account.YYYY-MM-DD_HH-MM-SS.tar` on SFTP storage. Restic/incremental backups are not supported.
- Anything written on Server A after the archive was made is not in it. For a final move, stop changes on the sites and use `--backup`.
- PostgreSQL settings are collected but not applied automatically.

Need a second server that is always ready to take over? See [Hestia-replica-server](https://github.com/expozy/Hestia-replica-server).

## How it was tested

- 156 automated checks were run on these English scripts, and all passed. They cover: the connection and wrong passwords, interrupted downloads, restore of one, several and all accounts, missing PHP versions, a full alignment and its undo, a damaged or missing settings file, rejected `php.ini` and database settings, site checks, the DNS report, and changing and undoing Cloudflare records.
- Not done: no run on a production pair of Hestia servers, no real Cloudflare account, no real `v-restore-user` with live services in these tests. The Hestia commands, the package manager, the database and the Cloudflare API were stand-ins. SSH and SFTP were real.

## Disclaimer

Provided as is, without warranty. It runs as root, restores over accounts when you allow it, and can change server settings and DNS records. Keep your own backups and test with one small account first.
