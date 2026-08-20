# MiSTerRelease — openfpgaOS single-vhd release pipeline

Builds one **self-contained `<Game>.vhd` per game** for the openfpgaOS MiSTer
core and publishes the set — plus a stock-Downloader database — to an
archive.org item. Consoles subscribe to the database once; after that
`update_all` keeps every game current.

> **Private data.** The images contain licensed game data. This repo holds
> tooling only; all build output lands outside the repo (default
> `~/Repos/MiSTerVHD`). Keep the target archive.org item and the database URL
> to yourself.

## The model

Each game ships as a single immutable image plus a few loose files:

| Path on card | What |
|---|---|
| `games/OpenfpgaOS/<Game>/<Game>.vhd` | everything: engine(s) baked as `app.elf` (+ per-engine `ELF=` names), engine assets, licensed data files, and the **saves template** at `/<Game>/common/<Game>.saves.vhd` |
| `games/OpenfpgaOS/<Game>/<inst>.ini` | per-instance launch config (F-loaded, index 1) |
| `games/OpenfpgaOS/<Game>/<Inst>.mgl` + `_Computer/_OpenfpgaOS/_<Game>/` | launchers: S0 = the game image, S1 = absolute saves path, F1 = ini — **no F2 engine line**; the OS resolves the engine inside the image |
| `Scripts/openfpgaos_seed_saves.sh` | creates `saves/OpenfpgaOS/<Game>.vhd` from the embedded template **only if absent** — saves are never touched by updates |

Because nothing on the console ever mutates the game image (saves live on
their own volume), the Downloader owns it outright: an update is a plain
hash-driven re-download, with no injection or setup step.

**Exceptions.** ScummVM gets an engine-only image (all four engines baked);
its ISOs would blow FAT32's 4 GB file cap, so they pass through as loose
Downloader entries into `wads/`. Wolfenstein is skipped automatically until a
`wolfenstein-mister-v*` release exists.

## The uploaded item is the source of truth

Per game the script computes a stamp — `release tag | data-set md5 | policy` —
and compares it against `stamps.json` in the item:

- stamp current **and** the image is listed in the item → no rebuild, no upload;
- anything stale (new game release, changed data set) → that game only is
  rebuilt and re-uploaded;
- the database regenerates from local staging (games rebuilt this run) merged
  with the item's own file metadata (everything else) — so deleting the local
  build folder costs one metadata fetch, not a re-upload;
- `stamps.json` uploads **last**, only after a fully clean run: a crashed or
  partial upload self-heals into a rebuild on the next run.

## Requirements

`gh` (authenticated), `python3`, `cc`, `7z`, `curl`. No root, no `ia` CLI.
Also expects the openfpgaSDK checkout (`mkgame.sh` & friends) and the
commercial CSV listing your licensed data files
(`sd_path,url,size,md5,tags` — see `CSV` below).

Uploading needs archive.org S3 keys (<https://archive.org/account/s3.php>):

```sh
export IA_ACCESS=... IA_SECRET=...
# or put them under an [s3] section in ~/.config/ia.ini
```

Without keys the script still builds everything and touches nothing remote.

## Usage

```sh
./build-vhd-db.sh                       # sync: rebuild + upload whatever is stale
IA_ITEM=my-item ./build-vhd-db.sh       # target archive.org item (set BEFORE the
                                        #   first real upload: DB URLs bake it in)
GAMES="doom quake" ./build-vhd-db.sh    # limit to specific games
FORCE=1 ./build-vhd-db.sh               # ignore stamps, rebuild selection
SKIP_UPLOAD=1 ./build-vhd-db.sh         # build only, no remote writes
```

Variables (env-overridable, defaults in the script header):

Settings live in an untracked **`config.local`** (copy `config.local.example`),
and every one of them can also be overridden per-run in the environment. The
item name and the location of your data stay out of this repo by design.

| Var | Default | Meaning |
|---|---|---|
| `IA_ITEM` | *(required)* | archive.org item identifier |
| `ITEM_PREFIX` | `mister-vhd` | folder inside the item |
| `DB_ID` | `openfpgaos-vhd` | Downloader db_id / database file name |
| `OUT` | `~/Repos/MiSTerVHD` | build folder (cache + upload mirror) — disposable |
| `CSV` | `~/openfpgaos-personal-db/commercial_files.csv` | licensed-data manifest |
| `SDK` | `~/Repos/openfpgaSDK/src/sdk/platforms/mister` | SDK tooling |
| `GH_ORG` | `openfpgaOS` | GitHub org holding the game repos |

Games are declared in `GAME_TABLE` inside the script as
`app:Repo:GameFolder:policy`:

- **`bake`** — data files go inside the game image. Sub-paths are preserved, so
  mission-pack layouts (`HIPNOTIC/PAK0.PAK`) land as real subdirectories.
- **`data-vhds`** — engine-only main image plus one FAT data vhd per data file,
  mounted on S2 by the launcher. For libraries too large for FAT32's 4 GB image
  cap (ScummVM's ISOs), and it means data never re-downloads on an engine update.

## Keeping the data manifest complete — `update-csv.py`

The CSV of files you own drives what gets baked. `update-csv.py` fills it in
for you: it reads every cached release ini, extracts the data files each
instance actually references (Quake `PAK_*`, Doom-family `-iwad`/`-merge`/
`-deh`, ScummVM `data_file`), looks each one up in your archive.org item for
authoritative size and md5, and appends the missing rows.

```sh
./update-csv.py --dry-run     # show what's missing, write nothing
./update-csv.py               # append the rows
```

It never rewrites existing rows and never guesses: a file referenced by an ini
but absent from the item is reported and skipped, so you know exactly which
instance will launch without data.

## Console setup

1. Install the openfpgaOS **core** as usual (its own public database or
   release zip) — this pipeline ships games only.
2. Add the game database to `/media/fat/downloader.ini`:

   ```ini
   [openfpgaos-vhd]
   db_url = https://archive.org/download/<IA_ITEM>/mister-vhd/openfpgaos-vhd.json.zip
   ```

3. **Remove** the per-game public database sections and any wad-only database
   section — this database replaces both (they would double-deliver).
4. Run `update_all`.
5. Run `Scripts → openfpgaos_seed_saves` once (or append it to
   `/media/fat/linux/user-startup.sh`) so each game's saves volume gets
   created. Existing saves volumes are never overwritten.

## How a game update reaches players

Publish the game's normal GitHub release (the public pipeline), then run this
script: it notices the new tag, rebuilds that game's image from the release
assets + your data set, uploads it, and refreshes the database. Consoles pick
it up on their next `update_all`. Saves survive every update by construction.
