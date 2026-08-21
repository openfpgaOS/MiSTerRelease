#!/bin/bash
#------------------------------------------------------------------------------
# build-vhd-db.sh — full-content single-vhd builder + archive.org publisher
# for openfpgaOS MiSTer.
#
# This repo holds TOOLING ONLY.  Everything the script produces (the images,
# the staging tree, the download cache) contains licensed game data and lands
# OUTSIDE the repo (default: ~/Repos/MiSTerVHD) — never commit build output,
# and never point OUT= inside a checkout that gets pushed anywhere public.
#
# THE UPLOADED ITEM IS THE SOURCE OF TRUTH.  Per game the script computes a
# stamp (latest release tag + the licensed-data set) and compares it against
# the item's stamps.json: current games are neither rebuilt nor re-uploaded —
# even when the local folder is gone — and the Downloader DB regenerates from
# a merge of the local staging (games rebuilt this run) and the item's own
# file metadata (md5/size from https://archive.org/metadata/<item>).  Deleting
# the whole OUT folder therefore costs one metadata fetch, not a re-upload.
#
# The single-vhd deployment model (per game):
#   games/OpenfpgaOS/<Game>/<Game>.vhd    ONE immutable image with EVERYTHING:
#       /<Game>/common/app.elf(+aliases)  engine(s) — --all-elfs bakes every
#                                         shipped engine so per-instance ELF=
#                                         names resolve (ScummVM ships four)
#       /<Game>/common/<data>             licensed wads/paks/mpqs (from CSV)
#       /<Game>/common/<Game>.saves.vhd   saves TEMPLATE riding inside
#   games/OpenfpgaOS/<Game>/<inst>.ini    loose instance inis (F-load index 1)
#   games/OpenfpgaOS/<Game>/<Inst>.mgl    launchers: S0=<Game>.vhd, S1=abs
#                                         saves path, F1=ini (NO F2 line)
#   _Computer/_OpenfpgaOS/_<Game>/*.mgl   menu copies (DB-delivered)
#   Scripts/openfpgaos_seed_saves.sh      creates saves/OpenfpgaOS/<Game>.vhd
#                                         from the embedded template iff absent
#
# ScummVM exception: FAT32's 4 GB file cap forbids a full image with an ISO
# library — engine-only vhd, ISO rows pass through as loose DB entries.
#
# Upload: plain curl against the archive.org S3 API — no `ia` CLI needed.
# Credentials (get them at https://archive.org/account/s3.php), either:
#     export IA_ACCESS=... IA_SECRET=...
# or  ~/.config/internetarchive/ia.ini / ~/.config/ia.ini with an [s3] section.
# Without credentials the script still builds and generates everything, warns,
# and touches nothing remote (stamps only upload after a fully-uploaded run,
# so a crashed/partial upload self-heals into a rebuild next time).
#
# Usage:
#   ./build-vhd-db.sh                       # sync: build+upload what's stale
#   IA_ITEM=my-item ./build-vhd-db.sh       # target item (PARAMETRIZED)
#   GAMES="doom quake" ./build-vhd-db.sh    # limit build set
#   FORCE=1 ...                             # ignore stamps, rebuild selected
#   SKIP_UPLOAD=1 ...                       # build only, no remote writes
#
# Requires: gh (authed), python3, cc, 7z, curl.  No root, no ia CLI.
#------------------------------------------------------------------------------
set -euo pipefail
export LC_ALL=C

# Local, UNTRACKED settings (see config.local.example): keeps the item name,
# data paths and anything else site-specific out of this public repo.
[ -f "$(dirname "$0")/config.local" ] && . "$(dirname "$0")/config.local"

PDB="${PDB:-$HOME/openfpgaos-personal-db}"
# Image builder: vendored (vendor/mister) so this repo stands alone.  Point
# SDK at an openfpgaSDK checkout to build against a newer layout instead.
SDK="${SDK:-$(cd "$(dirname "$0")" && pwd)/vendor/mister}"
CSV="${CSV:-$PDB/commercial_files.csv}"
OUT="${OUT:-$HOME/Repos/MiSTerVHD}"
CACHE="$OUT/cache"
STAGE="$OUT/upload"                        # local mirror of the item folder
WORK="$OUT/work"
DB_ID="${DB_ID:-openfpgaos-vhd}"
IA_ITEM="${IA_ITEM:-}"                     # archive.org item identifier
ITEM_PREFIX="${ITEM_PREFIX:-mister-vhd}"   # folder inside the item
BASE_URL="https://archive.org/download/$IA_ITEM/$ITEM_PREFIX"
S3_URL="https://s3.us.archive.org/$IA_ITEM"
GH_ORG="${GH_ORG:-openfpgaOS}"

# app : repo : Game folder : policy(bake|loose-data)
GAME_TABLE=(
    "doom:Doom:Doom:bake"
    "heretic:Doom:Heretic:bake"
    "hexen:Doom:Hexen:bake"
    "duke3d:Duke3D:Duke3D:bake"
    "diablo:Diablo:Diablo:bake"
    "quake:Quake:Quake:bake"
    # data-vhds: engine-only main image; each ISO ships as its own FAT data
    # vhd mounted on S2 by the launcher (the full set would blow FAT32's
    # 4 GB image cap, and per-ISO images never re-download on engine updates).
    "scummvm:ScummVM:ScummVM:data-vhds"
    # multi-variant: five data variants (wl6/sod/sd2/sd3/n3d) share one image;
    # their file extensions keep the baked names unique.
    "wolfenstein:Wolfenstein:Wolfenstein:bake"
)

GREEN='\033[92m'; YELLOW='\033[93m'; RED='\033[91m'; RESET='\033[0m'
ok()   { echo -e "  ${GREEN}+${RESET} $1"; }
warn() { echo -e "  ${YELLOW}!${RESET} $1"; }
fail() { echo -e "  ${RED}x${RESET} $1"; exit 1; }

[ -n "$IA_ITEM" ]          || fail "no archive.org item set — export IA_ITEM=<item> or put it in config.local (see config.local.example)"
[ -f "$CSV" ]              || fail "licensed-data CSV not found: $CSV"
[ -x "$SDK/mkgame.sh" ]    || fail "image builder not found: $SDK/mkgame.sh"
command -v 7z >/dev/null   || fail "7z required (FAT extraction without root)"
command -v gh >/dev/null   || fail "gh required"

mkdir -p "$CACHE/rel" "$CACHE/data" "$STAGE/games/OpenfpgaOS" "$STAGE/Scripts" "$WORK"

# ── archive.org S3 credentials (env > ia.ini) ────────────────────────────────
IA_ACCESS="${IA_ACCESS:-}"; IA_SECRET="${IA_SECRET:-}"
if [ -z "$IA_ACCESS" ] || [ -z "$IA_SECRET" ]; then
    for ini in "$HOME/.config/internetarchive/ia.ini" "$HOME/.config/ia.ini"; do
        [ -f "$ini" ] || continue
        IA_ACCESS="$(sed -n '/^\[s3\]/,/^\[/{s/^access *= *//p}' "$ini" | head -1)"
        IA_SECRET="$(sed -n '/^\[s3\]/,/^\[/{s/^secret *= *//p}' "$ini" | head -1)"
        [ -n "$IA_ACCESS" ] && break
    done
fi
CAN_UPLOAD=1
if [ -n "${SKIP_UPLOAD:-}" ]; then
    CAN_UPLOAD=0; warn "SKIP_UPLOAD set — building only, no remote writes"
elif [ -z "$IA_ACCESS" ] || [ -z "$IA_SECRET" ]; then
    CAN_UPLOAD=0
    warn "no archive.org S3 keys (env IA_ACCESS/IA_SECRET or [s3] in ~/.config/ia.ini)"
    warn "get them at https://archive.org/account/s3.php — building only this run"
fi

ia_put() {   # <local file> <remote path within item>
    curl -fsS --retry 3 --retry-all-errors --connect-timeout 30 \
        -H "authorization: LOW $IA_ACCESS:$IA_SECRET" \
        -H "x-amz-auto-make-bucket:1" \
        -H "x-archive-ignore-preexisting-bucket:1" \
        -H "x-archive-queue-derive:0" \
        -H "x-archive-keep-old-version:0" \
        -T "$1" "$S3_URL/$2" >/dev/null
}

# ── remote state: file listing (md5/size) + stamps ───────────────────────────
REMOTE_FILES="$WORK/remote_files.tsv"      # relpath \t md5 \t size (under prefix)
REMOTE_STAMPS="$WORK/remote_stamps.json"
echo -n > "$REMOTE_FILES"; echo '{}' > "$REMOTE_STAMPS"
if curl -fsS --retry 2 "https://archive.org/metadata/$IA_ITEM" -o "$WORK/item_meta.json" 2>/dev/null; then
    python3 - "$WORK/item_meta.json" "$ITEM_PREFIX" > "$REMOTE_FILES" <<'EOF'
import json, sys
meta = json.load(open(sys.argv[1])); pfx = sys.argv[2] + "/"
for f in meta.get("files", []):
    n = f.get("name", "")
    if n.startswith(pfx) and f.get("md5"):
        print(f"{n[len(pfx):]}\t{f['md5']}\t{f.get('size','0')}")
EOF
    # /download/ 302-redirects to a storage node — follow it, and treat any
    # non-JSON body (error page, missing file) as "no stamps yet".
    if ! curl -fsSL --retry 2 "$BASE_URL/stamps.json" -o "$REMOTE_STAMPS" 2>/dev/null \
       || ! python3 -c "import json;json.load(open('$REMOTE_STAMPS'))" 2>/dev/null; then
        echo '{}' > "$REMOTE_STAMPS"
    fi
    ok "remote state: $(wc -l < "$REMOTE_FILES") file(s) under $IA_ITEM/$ITEM_PREFIX/, $(python3 -c "import json;print(len(json.load(open('$REMOTE_STAMPS'))))") stamp(s)"
else
    warn "item '$IA_ITEM' has no metadata yet (new item?) — treating remote as empty"
fi

remote_stamp() {  # <app> -> stamp string or ""
    python3 -c "import json,sys;print(json.load(open('$REMOTE_STAMPS')).get(sys.argv[1],''))" "$1"
}
remote_has_game() {  # <Game> -> 0 iff the game's vhd is listed remotely
    grep -q "^games/OpenfpgaOS/$1/$1\.vhd	" "$REMOTE_FILES"
}

# ── helpers ──────────────────────────────────────────────────────────────────
md5f() { md5sum "$1" | cut -d' ' -f1; }

fetch_data() {   # <url> <size> <md5> -> cached path (cache key = md5)
    local url="$1" size="$2" md5="$3" dst="$CACHE/data/$3"
    if [ -f "$dst" ] && [ "$(stat -c%s "$dst")" = "$size" ]; then
        echo "$dst"; return 0
    fi
    echo -e "  ${YELLOW}↓${RESET} $(basename "$url") ($((size/1024/1024)) MB)" >&2
    curl -fsSL --retry 3 -o "$dst.part" "$url" >&2 || return 1
    [ "$(md5f "$dst.part")" = "$md5" ] || { rm -f "$dst.part"; echo "md5 mismatch: $url" >&2; return 1; }
    mv "$dst.part" "$dst"; echo "$dst"
}

csv_rows() {   # <Game> -> tab-separated sd_path,url,size,md5,tags
    python3 - "$CSV" "$1" <<'EOF'
import csv, sys
pfx = f"games/OpenfpgaOS/{sys.argv[2]}/"
rows = [l for l in open(sys.argv[1]) if not l.lstrip().startswith('#')]
for r in csv.DictReader(rows):
    if r["sd_path"].startswith(pfx):
        print("\t".join([r["sd_path"], r["url"], r["size"], r["md5"], r.get("tags","")]))
EOF
}

latest_tag() {   # <repo> <app> -> newest "<app>-mister-v*" tag or "" (never fails)
    { gh release list --repo "$GH_ORG/$1" --limit 100 --json tagName \
        -q '.[].tagName' 2>/dev/null | grep -E "^$2-mister-v[0-9.]+$" | sort -V | tail -1; } || true
}

EXTERNAL_CSV="$WORK/external_rows.csv"     # loose-data rows folded into the DB
echo "sd_path,url,size,md5,tags" > "$EXTERNAL_CSV"

declare -A GAME_VER=()      # app -> version (built this run OR remote-current)
declare -A GAME_STAMP=()    # app -> stamp for stamps.json
declare -A GAME_STATE=()    # app -> built | remote-current
declare -A GAME_LOCAL=()    # Game -> 1 when this run's staging is authoritative
UPLOAD_FAILED=0
SELECTED="${GAMES:-}"

# ── per-game: stamp check → (re)build → upload ───────────────────────────────
for spec in "${GAME_TABLE[@]}"; do
    IFS=: read -r app repo game policy <<< "$spec"
    if [ -n "$SELECTED" ]; then
        case " $SELECTED " in *" $app "*) : ;; *) continue ;; esac
    fi

    echo "=== $game ($app @ $GH_ORG/$repo, $policy) ==="
    tag="$(latest_tag "$repo" "$app")"
    [ -n "$tag" ] || { warn "no $app-mister-v* release — SKIPPED"; continue; }
    ver="${tag#"$app"-mister-v}"
    ok "latest release: $tag"

    # loose-data rows always fold into the DB (independent of build state)
    rows="$(csv_rows "$game" || true)"
    if [ "$policy" = "loose-data" ] && [ -n "$rows" ]; then
        while IFS=$'\t' read -r sd url size md5 tags; do
            [ -n "$sd" ] && echo "$sd,$url,$size,$md5,$tags" >> "$EXTERNAL_CSV"
        done <<< "$rows"
        ok "$(echo "$rows" | wc -l) data file(s) stay loose (Downloader -> wads/)"
    fi

    stamp="$tag|$(echo "$rows" | md5sum | cut -d' ' -f1)|$policy"
    GAME_STAMP[$app]="$stamp"; GAME_VER[$app]="$ver"

    # REMOTE is the reference: current there (and actually present) = done.
    if [ -z "${FORCE:-}" ] && [ "$(remote_stamp "$app")" = "$stamp" ]; then
        if remote_has_game "$game"; then
            ok "remote is current ($tag) — no rebuild, no upload"
            GAME_STATE[$app]="remote-current"
            continue
        fi
        warn "remote stamp current but $game.vhd missing from item — rebuilding"
    fi
    GAME_STATE[$app]="built"

    # -- release assets -------------------------------------------------------
    adir="$CACHE/rel/$tag"
    mkdir -p "$adir"
    gh release download "$tag" --repo "$GH_ORG/$repo" --dir "$adir" --skip-existing \
        -p '*.ini' -p '*.mgl' -p '*.elf' -p 'boot*.vhd.gz' -p '*.saves.vhd' \
        || fail "asset download failed for $tag"

    tmpl=("$adir"/boot*.vhd.gz)
    [ -f "${tmpl[0]}" ] || fail "$tag has no boot*.vhd.gz template asset"
    # A game with several data variants (Wolfenstein: wl6/sod/sd2/sd3/n3d)
    # ships one boot template per variant, but they are the SAME engine shell —
    # the split exists only so on-device injection can route files by
    # extension.  Baking every variant's data into one image needs just one of
    # them, and the variants' file extensions keep the names unique.
    [ ${#tmpl[@]} -gt 1 ] && ok "${#tmpl[@]} variant templates — using $(basename "${tmpl[0]}") (identical engine shells)"
    saves=("$adir"/*.saves.vhd)
    [ -f "${saves[0]}" ] || fail "$tag has no *.saves.vhd asset"

    # -- assemble the common tree --------------------------------------------
    work="$WORK/$app"; rm -rf "$work"
    mkdir -p "$work/common" "$work/inis" "$work/tmplfs"

    gunzip -c "${tmpl[0]}" > "$work/tmpl.vhd"
    ( cd "$work/tmplfs" && 7z x -y "../tmpl.vhd" >/dev/null ) \
        || fail "7z extraction of the boot template failed"
    src="$work/tmplfs/$game/common"
    [ -d "$src" ] || fail "template has no /$game/common tree"
    find "$src" -maxdepth 1 -type f -exec cp {} "$work/common/" \;
    ok "engine assets from template: $(ls "$work/common" | tr '\n' ' ')"

    cp "$adir"/*.elf "$work/common/"
    for i in "$adir"/*.ini; do
        case "$(basename "$i")" in *downloader.ini) continue ;; esac
        cp "$i" "$work/inis/"
    done
    cp "${saves[0]}" "$work/common/$game.saves.vhd"

    if [ "$policy" = "bake" ] && [ -n "$rows" ]; then
        n=0
        while IFS=$'\t' read -r sd url size md5 tags; do
            [ -n "$sd" ] || continue
            f="$(fetch_data "$url" "$size" "$md5")" || fail "download failed: $url"
            rel="${sd#games/OpenfpgaOS/$game/wads/}"       # keep sub-paths
            mkdir -p "$work/common/$(dirname "$rel")"      # (HIPNOTIC/PAK0.PAK)
            cp "$f" "$work/common/$rel"
            n=$((n+1))
        done <<< "$rows"
        ok "$n licensed data file(s) baked"
    elif [ "$policy" = "bake" ]; then
        warn "no commercial CSV rows for $game — image will be engine-only"
    fi

    nfiles=$(ls "$work/common" | wc -l)
    [ "$nfiles" -gt 45 ] && warn "$nfiles files in common/ — nearing the 64-name FTAB budget (incl. nv names)"

    # -- build the image ------------------------------------------------------
    elf_opt=""
    [ "$(ls "$work/common"/*.elf 2>/dev/null | wc -l)" -gt 1 ] && elf_opt="--all-elfs"
    gdir="$STAGE/games/OpenfpgaOS/$game"
    rm -rf "$gdir"; mkdir -p "$gdir"
    "$SDK/mkgame.sh" --with-wads --no-saves $elf_opt \
        "$game" "$work/inis" "$work/common" "$gdir/$game.vhd" \
        || fail "mkgame failed for $game"

    # -- data-vhds policy: one FAT vhd per ISO, mounted on S2 by the mgl -----
    if [ "$policy" = "data-vhds" ] && [ -n "$rows" ]; then
        MKIMAGE="$SDK/.mkimage"
        [ -x "$MKIMAGE" ] || fail "SDK .mkimage missing (run any mkgame first)"
        mkdir -p "$gdir/data"
        while IFS=$'\t' read -r sd url size md5 tags; do
            [ -n "$sd" ] || continue
            name="$(basename "$sd")"; stem="${name%.*}"
            if [ ! -f "$CACHE/data/$md5" ] || [ "$(stat -c%s "$CACHE/data/$md5" 2>/dev/null)" != "$size" ]; then
                warn "ISO not cached: $name — data/$stem.vhd not built this run"
                continue
            fi
            mb=$(( (size * 105 / 100 + 16*1024*1024 - 1) / (16*1024*1024) * 16 ))
            [ "$mb" -lt 48 ] && mb=48
            "$MKIMAGE" --no-default-nv "$gdir/data/$stem.vhd" "$mb" \
                "$CACHE/data/$md5=/$game/common/$name" >/dev/null \
                || fail "data vhd build failed: $stem"
            ok "data vhd: data/$stem.vhd (${mb} MB, $name)"
        done <<< "$rows"
    fi

    cp "$work/inis/"*.ini "$gdir/"
    for m in "$adir"/*.mgl; do
        # S0 mounts the single image; the F2 engine line goes away (the OS
        # resolves app.elf / the ini's ELF= name on the S0 common tree).
        sed -e "s|path=\"$game/boot[^\"]*\.vhd\"|path=\"$game/$game.vhd\"|" \
            -e "/type=\"f\" index=\"2\"/d" \
            "$m" > "$gdir/$(basename "$m")"
        # data-vhds: mount this instance's ISO wrapper on S2 (stem from the
        # ini's data_file; the ini is named on the mgl's F1 line).
        if [ "$policy" = "data-vhds" ]; then
            ini_name="$(sed -n 's|.*type="f" index="1" path="[^"]*/\([^"]*\)".*|\1|p' "$m")"
            iso="$(sed -n 's/^data_file=//p' "$work/inis/$ini_name" 2>/dev/null | head -1)"
            if [ -n "$iso" ]; then
                stem="${iso%.*}"
                sed -i "/index=\"1\" path=\"\/media\/fat\/saves/a\\\t<file delay=\"3\" type=\"s\" index=\"2\" path=\"$game/data/$stem.vhd\"/>" \
                    "$gdir/$(basename "$m")"
            fi
        fi
    done
    GAME_LOCAL[$game]=1
    ok "staged: $game.vhd ($(du -h "$gdir/$game.vhd" | cut -f1)), $(ls "$work/inis"/*.ini | wc -l) ini(s), $(ls "$adir"/*.mgl | wc -l) mgl(s)"

    # -- upload this game's folder -------------------------------------------
    if [ "$CAN_UPLOAD" = 1 ]; then
        # -type f + relative path: staging may hold subdirectories (data/),
        # and curl -T on a directory fails.
        while IFS= read -r f; do
            rel="${f#$gdir/}"
            rp="$ITEM_PREFIX/games/OpenfpgaOS/$game/$rel"
            echo -e "  ${YELLOW}↑${RESET} $rp ($(du -h "$f" | cut -f1))"
            ia_put "$f" "$rp" || { warn "UPLOAD FAILED: $rp"; UPLOAD_FAILED=1; }
        done < <(find "$gdir" -type f | sort)
    fi
done

[ "${#GAME_VER[@]}" -gt 0 ] || fail "nothing to do (no releases found?)"

# ── on-console saves seeder ──────────────────────────────────────────────────
cat > "$STAGE/Scripts/openfpgaos_seed_saves.sh" <<'SEED'
#!/bin/bash
# openfpgaOS — seed each game's writable saves image from the template that
# ships INSIDE its game vhd.  Idempotent: an existing saves image is NEVER
# touched.  Safe at every boot (user-startup hook) or from the Scripts menu.
set -u
MEDIA_PATHS=(/media/usb0 /media/usb1 /media/usb2 /media/usb3 /media/usb4
             /media/usb5 /media/network /media/fat/cifs /media/fat)
ROOT=/media/fat/games/OpenfpgaOS
for p in "${MEDIA_PATHS[@]}"; do
    [ -e "$p/games/OpenfpgaOS" ] && { ROOT="$p/games/OpenfpgaOS"; break; }
done
SAVES_DIR=/media/fat/saves/OpenfpgaOS
MNT=/tmp/ofs_seed_mnt
mkdir -p "$SAVES_DIR" "$MNT"
for vhd in "$ROOT"/*/[A-Za-z]*.vhd; do
    [ -f "$vhd" ] || continue
    game="$(basename "${vhd%.vhd}")"
    [ "$(basename "$(dirname "$vhd")")" = "$game" ] || continue
    dest="$SAVES_DIR/$game.vhd"
    [ -f "$dest" ] && { echo "  [+] $game: saves image present — untouched"; continue; }
    umount "$MNT" 2>/dev/null
    mount -o loop,ro "$vhd" "$MNT" || { echo "  [x] $game: mount failed"; continue; }
    tmpl="$MNT/$game/common/$game.saves.vhd"
    if [ -f "$tmpl" ]; then
        if cp "$tmpl" "$dest.part" && mv "$dest.part" "$dest"; then
            echo "  [+] $game: seeded saves image ($(stat -c%s "$dest") B)"
        else
            rm -f "$dest.part"; echo "  [x] $game: seeding failed (disk full?)"
        fi
    else
        echo "  [!] $game: no saves template inside image — old vhd?"
    fi
    umount "$MNT" 2>/dev/null
done
rmdir "$MNT" 2>/dev/null
sync
echo "openfpgaOS saves seeding done."
SEED
chmod +x "$STAGE/Scripts/openfpgaos_seed_saves.sh"

# ── stamps + versions (merged: this run + remote-current games) ──────────────
python3 - "$REMOTE_STAMPS" "$STAGE/stamps.json" "$STAGE/versions.json" <<EOF
import json, sys
stamps = json.load(open(sys.argv[1]))
stamps.update({k: v for k, v in [
$(for app in "${!GAME_STAMP[@]}"; do printf '    ("%s", "%s"),\n' "$app" "${GAME_STAMP[$app]}"; done)
]})
json.dump(stamps, open(sys.argv[2], "w"), indent=1)
vers = {a: s.split("|")[0].split("-mister-v")[-1] for a, s in stamps.items()}
json.dump(vers, open(sys.argv[3], "w"), indent=1)
EOF

# ── Downloader DB from the MERGED view (local staging ∪ remote metadata) ─────
python3 - "$STAGE" "$REMOTE_FILES" "$EXTERNAL_CSV" "$BASE_URL" "$DB_ID" \
          "$(date +%s)" $(for g in "${!GAME_LOCAL[@]}"; do echo "$g"; done) <<'EOF'
import csv, hashlib, io, json, os, sys, zipfile
stage, remote_tsv, ext_csv, base, db_id, ts = sys.argv[1:7]
local_games = set(sys.argv[7:])          # staging authoritative for these

def md5(p):
    h = hashlib.md5()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1 << 20), b""):
            h.update(c)
    return h.hexdigest()

files = {}   # sd_path -> {hash, size}
# 1) games rebuilt this run: local staging is truth
groot = os.path.join(stage, "games", "OpenfpgaOS")
for game in sorted(local_games):
    gdir = os.path.join(groot, game)
    # Recurse: a game may stage subdirectories (data-vhds puts one FAT image
    # per data file under <Game>/data/), and those must reach the console too.
    for root, dirs, names in os.walk(gdir):
        dirs.sort()
        for f in sorted(names):
            p = os.path.join(root, f)
            rel = os.path.relpath(p, gdir).replace(os.sep, "/")
            files[f"games/OpenfpgaOS/{game}/{rel}"] = {
                "hash": md5(p), "size": os.path.getsize(p)}
# 2) every other remote file under games/: the item is truth
for line in open(remote_tsv):
    rel, h, size = line.rstrip("\n").split("\t")
    if not rel.startswith("games/OpenfpgaOS/"):
        continue
    game = rel.split("/")[2]
    if game in local_games:
        continue
    files[rel] = {"hash": h, "size": int(size)}

db = {"v": 1, "db_id": db_id, "timestamp": int(ts),
      "base_files_url": base + "/", "files": {}, "folders": {}}

def folders_for(sd):
    parts = sd.split("/")[:-1]
    for i in range(len(parts)):
        d = "/".join(parts[: i + 1])
        db["folders"].setdefault(d, {"path": "pext"} if parts[0] == "games" else {})

for sd, e in files.items():
    entry = {"hash": e["hash"], "size": e["size"], "path": "pext"}
    db["files"][sd] = entry
    folders_for(sd)
    if sd.lower().endswith(".mgl"):                     # menu copy
        game, name = sd.split("/")[2], sd.split("/")[-1]
        m = f"_Computer/_OpenfpgaOS/_{game}/{name}"
        db["files"][m] = {"hash": e["hash"], "size": e["size"], "url": f"{base}/{sd}"}
        folders_for(m)

seed = os.path.join(stage, "Scripts", "openfpgaos_seed_saves.sh")
db["files"]["Scripts/openfpgaos_seed_saves.sh"] = {
    "hash": md5(seed), "size": os.path.getsize(seed),
    "url": f"{base}/Scripts/openfpgaos_seed_saves.sh"}
folders_for("Scripts/x")

with open(ext_csv) as f:                               # loose data (ScummVM ISOs)
    for r in csv.DictReader(f):
        e = {"hash": r["md5"], "size": int(r["size"]), "url": r["url"], "path": "pext"}
        if r.get("tags"):
            e["tags"] = r["tags"].split()
        db["files"][r["sd_path"]] = e
        folders_for(r["sd_path"])

db["files"] = {k: db["files"][k] for k in sorted(db["files"])}
db["folders"] = {k: db["folders"][k] for k in sorted(db["folders"])}
buf = io.BytesIO()
with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr(f"{db_id}.json", json.dumps(db, indent=1))
open(os.path.join(stage, f"{db_id}.json.zip"), "wb").write(buf.getvalue())
nloc = sum(1 for p in db["files"] if p.startswith("games/"))
print(f"  + DB: {len(db['files'])} entries ({nloc} game files, "
      f"{len(local_games)} game(s) from local staging) — {db_id}.json.zip")
EOF

cat > "$OUT/$DB_ID.downloader.ini" <<EOF
[$DB_ID]
db_url = $BASE_URL/$DB_ID.json.zip
EOF

# ── upload the control files LAST (stamps only after a clean file upload) ────
if [ "$CAN_UPLOAD" = 1 ]; then
    for f in "Scripts/openfpgaos_seed_saves.sh" "versions.json" "$DB_ID.json.zip"; do
        echo -e "  ${YELLOW}↑${RESET} $ITEM_PREFIX/$f"
        ia_put "$STAGE/$f" "$ITEM_PREFIX/$f" || { warn "UPLOAD FAILED: $f"; UPLOAD_FAILED=1; }
    done
    if [ "$UPLOAD_FAILED" = 0 ]; then
        echo -e "  ${YELLOW}↑${RESET} $ITEM_PREFIX/stamps.json"
        ia_put "$STAGE/stamps.json" "$ITEM_PREFIX/stamps.json" \
            || { warn "UPLOAD FAILED: stamps.json"; UPLOAD_FAILED=1; }
    else
        warn "an upload failed — stamps.json NOT updated (next run re-syncs the failed game)"
    fi
fi

# ── summary ──────────────────────────────────────────────────────────────────
echo
echo "================================================================"
echo "Item: $IA_ITEM   prefix: $ITEM_PREFIX/   db_id: $DB_ID"
for app in "${!GAME_VER[@]}"; do
    echo "  $app v${GAME_VER[$app]} (${GAME_STATE[$app]:-?})"
done
echo
if [ "$CAN_UPLOAD" = 1 ] && [ "$UPLOAD_FAILED" = 0 ]; then
    echo "Remote is in sync.  Console downloader.ini section:"
elif [ "$CAN_UPLOAD" = 1 ]; then
    echo "SOME UPLOADS FAILED — re-run to resync.  Console section:"
else
    echo "NOT UPLOADED (no credentials / SKIP_UPLOAD).  Local tree: $STAGE"
    echo "Console downloader.ini section (valid once uploaded):"
fi
cat "$OUT/$DB_ID.downloader.ini"
echo
echo "On consoles adopting this DB, remove the per-game public DB sections and"
echo "the wad-only commercial DB section (double delivery otherwise).  First"
echo "run: Scripts -> openfpgaos_seed_saves (or add it to user-startup.sh)."
echo "================================================================"
