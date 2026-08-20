# MiSTerRelease

Builds one self-contained `<Game>.vhd` per game for the openfpgaOS MiSTer core
and publishes the set — plus a stock-Downloader database — to an archive.org
item. Consoles subscribe once; `update_all` keeps every game current.

> The images contain licensed game data. This repo is tooling only: build
> output goes outside it (default `~/Repos/MiSTerVHD`), and the item name lives
> in an untracked `config.local`.

## Setup

Needs `gh` (authenticated), `python3`, `cc`, `7z`, `curl`, and a CSV of the
data files you own (`sd_path,url,size,md5,tags`). The image builder is
vendored in `vendor/mister` (see its `PROVENANCE.md`); set `SDK` to an
openfpgaSDK checkout to build against a newer image layout instead.

```sh
cp config.local.example config.local   # set IA_ITEM, paths; see the comments
```

Uploading also needs archive.org S3 keys (<https://archive.org/account/s3.php>)
in `config.local`, the environment, or `~/.config/ia.ini`. Without them the
script builds but writes nothing remote.

## Usage

```sh
./build-vhd-db.sh                     # rebuild + upload whatever is stale
GAMES="doom quake" ./build-vhd-db.sh  # limit to specific games
FORCE=1 ./build-vhd-db.sh             # ignore stamps
SKIP_UPLOAD=1 ./build-vhd-db.sh       # build only

./update-csv.py --dry-run             # data files the inis need but the CSV lacks
./update-csv.py                       # append them (size/md5 from the item)
```

The uploaded item is the source of truth: each game carries a stamp
(`release tag | data-set md5 | policy`), current games are neither rebuilt nor
re-uploaded, and the database regenerates from item metadata — so losing the
local build folder costs a metadata fetch, not a re-upload. `stamps.json`
uploads last, so a partial run self-heals next time.

Games are listed in `GAME_TABLE` as `app:Repo:GameFolder:policy`, where policy
is `bake` (data inside the image, sub-paths preserved) or `data-vhds`
(engine-only image + one data vhd per file on S2, for libraries past FAT32's
4 GB cap).

## On the console

1. Install the openfpgaOS core as usual — this ships games only.
2. Add to `/media/fat/downloader.ini`, and remove any per-game or wad-only
   database sections (they would double-deliver):

   ```ini
   [openfpgaos-vhd]
   db_url = https://archive.org/download/<IA_ITEM>/mister-vhd/openfpgaos-vhd.json.zip
   ```

3. Run `update_all`, then `Scripts → openfpgaos_seed_saves` once to create the
   saves volumes. Existing saves are never overwritten.
