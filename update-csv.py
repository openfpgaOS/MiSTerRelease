#!/usr/bin/env python3
"""update-csv.py — complete the licensed-data CSV from what the games need.

Parses every cached release ini for the data files its instances reference
(quake PAK_* entries, doom-family -iwad/-merge/-deh/-file arguments, scummvm
data_file), looks each one up in the archive.org item's file metadata
(authoritative size + md5), and appends any missing rows to the CSV.  Rows
keep subpaths (games/OpenfpgaOS/Quake/wads/HIPNOTIC/PAK0.PAK) so mission-pack
style layouts bake correctly.  Never rewrites existing rows; never guesses —
a referenced file absent from the item is reported and skipped.

Usage:  ./update-csv.py [--item <archive.org item>] [--csv <path>]
                        [--cache <dir>] [--dry-run]

The item defaults to IA_ITEM from config.local (untracked).
"""
import argparse
import csv
import json
import os
import re
import sys
import urllib.request
from pathlib import Path

GAMES = {  # app -> (Game folder, item prefixes to try, ini glob)
    "quake":   ("Quake",   ["quake/", ""],   "quake-mister-v*"),
    "doom":    ("Doom",    ["doom/", ""],    "doom-mister-v*"),
    "heretic": ("Heretic", ["heretic/", ""], "heretic-mister-v*"),
    "hexen":   ("Hexen",   ["hexen/", ""],   "hexen-mister-v*"),
    "duke3d":  ("Duke3D",  ["duke3d/", ""],  "duke3d-mister-v*"),
    "diablo":  ("Diablo",  ["diablo/", ""],  "diablo-mister-v*"),
    "scummvm": ("ScummVM", ["scummvm/", ""], "scummvm-mister-v*"),
}

ARG_FILE_RE = re.compile(r'"([^"]+\.(?:wad|deh|pk3|grp|mpq|pak|iso))"', re.I)

# Games whose engine finds its data by naming convention rather than naming it
# in the ini (ECWolf derives AUDIOHED.<ext>, VSWAP.<ext>, ... from the variant).
# For these, take everything under the item's own folder for the game.
ITEM_FOLDER_GAMES = {  # app -> (Game folder, item prefix)
    "wolfenstein": ("Wolfenstein", "wolfenstein/"),
    "diablo":      ("Diablo",      "diablo/"),
    "duke3d":      ("Duke3D",      "duke3d/"),
}

# Engine-owned assets that ride in the release's boot template already — they
# must not also be listed as user data, or they would be baked twice.
ENGINE_ASSETS = {"wolfmidi.zip", "sfxcache.ofx", "bank.ofsf", "devilutionx.mpq"}


def local_setting(key, default=""):
    """Read KEY from the untracked config.local (shell-style KEY=value), so
    site-specific settings stay out of this public repo."""
    cfg = Path(__file__).resolve().parent / "config.local"
    if cfg.exists():
        for line in cfg.read_text().splitlines():
            line = line.strip()
            if line.startswith(f"{key}=") and not line.startswith("#"):
                return line.split("=", 1)[1].strip().strip('"').strip("'")
    return os.environ.get(key, default)


def ini_needs(path: Path):
    """Data files an instance ini references (relative names, may hold '/')."""
    needs = set()
    for line in path.read_text(errors="replace").splitlines():
        line = line.strip()
        if re.match(r"PAK_[A-Za-z0-9_]+=", line):
            needs.add(line.split("=", 1)[1].strip())
        elif line.lower().startswith("data_file="):
            needs.add(line.split("=", 1)[1].strip())
        elif line.startswith("ARGS="):
            needs.update(m.group(1) for m in ARG_FILE_RE.finditer(line))
    return {n for n in needs if n}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--item", default=local_setting("IA_ITEM", ""),
                    help="archive.org item holding your data files "
                         "(or set IA_ITEM in config.local)")
    ap.add_argument("--csv", default=str(Path.home() / "openfpgaos-personal-db/commercial_files.csv"))
    ap.add_argument("--cache", default=str(Path.home() / "Repos/MiSTerVHD/cache/rel"))
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    meta = json.load(urllib.request.urlopen(
        f"https://archive.org/metadata/{args.item}", timeout=60))
    item = {f["name"]: f for f in meta.get("files", []) if f.get("md5")}
    item_lower = {k.lower(): k for k in item}

    have = set()
    for row in csv.DictReader(
            l for l in open(args.csv) if not l.lstrip().startswith("#")):
        have.add(row["sd_path"])
    have_ci = {p.lower() for p in have}

    new_rows, missing = [], []

    for app, (game, pfx) in ITEM_FOLDER_GAMES.items():
        for name in sorted(n for n in item if n.startswith(pfx) and "/" not in n[len(pfx):]):
            base = name[len(pfx):]
            if not base or base.lower() in ENGINE_ASSETS:
                continue
            sd = f"games/OpenfpgaOS/{game}/wads/{base}"
            if sd.lower() in have_ci:
                continue
            have_ci.add(sd.lower())
            f = item[name]
            new_rows.append((sd, f"https://archive.org/download/{args.item}/{name}",
                             f["size"], f["md5"], f"{app} owned"))

    for app, (game, prefixes, glob) in GAMES.items():
        rels = sorted(Path(args.cache).glob(glob))
        if not rels:
            continue
        needs = set()
        for ini in rels[-1].glob("*.ini"):        # newest cached release
            if ini.name.endswith("downloader.ini"):
                continue
            needs |= ini_needs(ini)
        for name in sorted(needs):
            # Streamed CD-music wads (hundreds of MB) stay out of the images
            # until S2 music mounting is wired; the engine plays without them.
            if name.lower().endswith("mus.wad"):
                continue
            sd = f"games/OpenfpgaOS/{game}/wads/{name}"
            # ci-dedupe: FAT and the firmware registry are case-insensitive,
            # and mkgame refuses case-colliding basenames (doom.wad/DOOM.WAD).
            if sd.lower() in have_ci:
                continue
            have_ci.add(sd.lower())
            hit = None
            for pfx in prefixes:                  # exact case first, then ci
                if pfx + name in item:
                    hit = pfx + name
                    break
            if not hit:
                for pfx in prefixes:
                    hit = item_lower.get((pfx + name).lower())
                    if hit:
                        break
            if not hit:
                missing.append((app, name))
                continue
            f = item[hit]
            new_rows.append((sd,
                             f"https://archive.org/download/{args.item}/{hit}",
                             f["size"], f["md5"], f"{app} owned"))

    for sd, url, size, md5, tags in new_rows:
        print(f"  + {sd}  <-  {url.split('/download/')[-1]} ({size} B)")
    for app, name in missing:
        print(f"  ! {app}: '{name}' referenced by an instance ini but NOT in "
              f"the item — instance stays dataless until uploaded")
    if not new_rows:
        print("CSV already covers every referenced file.")
        return
    if args.dry_run:
        print(f"(dry run: {len(new_rows)} rows NOT written)")
        return
    with open(args.csv, "a") as f:
        for row in new_rows:
            f.write(",".join(str(x) for x in row) + "\n")
    print(f"appended {len(new_rows)} row(s) to {args.csv}")


if __name__ == "__main__":
    main()
