#!/usr/bin/env python3
"""Build the vendored resource-path index from VanStorm's SQLite database.

MAINTAINER TOOL. Users never run this and never need Python - it exists so the
vendored artefact can be rebuilt from source when a new game version lands, and
so nobody has to take the binary on trust.

    py tools/Build-ResourcePathIndex.py <path-to>/cyberpunk2077-resource-paths.db \
        skills/cyberwise-conflicts/data/resource-paths-2.51.cwpx [--version 2510]

The upstream database is schema 2.0 (November 2026): one `files_<code>` table
per game version plus an `unshipped` table. `--version` picks which game
version the SHIPPED flag describes; it defaults to the newest one upstream has.
The old single-`paths` schema is gone upstream and is not read here.

WHAT "SHIPPED" MEANS, AND WHY THE FLAG EXISTS

Until schema 2.0 the upstream `paths` table mixed two kinds of row: files the
game ships, and ~207,000 valid CDPR paths it does NOT ship - cut content,
dev-only assets, and the source files cooked assets were built from (`.glb`,
`.xbm` and `.mlmask` sources, navmeshes, foliage). The 2.31 table vendored here
was 544,620 shipped paths plus 206,778 of those, and every reader treated a hit
as "the base game has this file". So a `.xl` patching a cut entity was reported
as patching something that exists, and Archive Anatomy counted a mod file
sitting at a cut path as "replaces vanilla". 19 of 20 randomly sampled unshipped
paths resolved as base game. The flag is the fix: a path is still NAMED either
way, because naming is what the table is for, but only a shipped path counts as
being in the game.

A path that shipped in an older version but not in the chosen one is also
flagged not-shipped: for the version this table describes, it is not there.

WHY NOT VENDOR THE .db ITSELF

Two reasons, and the second is the one that decided it:

- 79 MB against 11 MB (2.31; schema 2.0 is 283 MB). The same paths, because hierarchical paths share
  enormous prefixes and a database row does not exploit that.
- Reading SQLite needs a SQLite engine. This family's whole position is that
  PowerShell is already on the machine and nothing else should need installing,
  and hand-rolling a b-tree reader to dodge a dependency is a worse trade than
  writing a format that needs no reader at all beyond seek-and-read.

FORMAT (all little-endian; the whole file is raw-deflate compressed)

    magic       "CWPX2"  (CWPX1 is the same layout with no flag bit in use)
    u32 count           number of paths
    u32 blockSize       paths per front-coded block (64)
    u32 hashOff/hashLen 12 bytes per entry: i64 hash, u32 ordinal - sorted by hash.
                        Top bit of the ordinal (0x80000000) set = path known
                        but NOT shipped in this table's game version. Readers
                        mask it off before using the ordinal.
    u32 blkOff/blkLen   u32 per block: byte offset of the block within the body
    u32 bodyOff/bodyLen front-coded path text, in path-sorted order

    body, per block of `blockSize` paths:
        first entry:  u16 length, bytes
        later entries: u8 sharedPrefixLen, u16 suffixLen, suffix bytes

Front coding is per block rather than over the whole list so a lookup decodes at
most `blockSize` entries instead of all ~760,000. That is the entire reason the reader
can be a hundred lines of PowerShell.

Hashes are FNV-1a 64-bit over the UTF-8 path with backslash separators, stored
signed because SQLite has no unsigned 64-bit integer. The reader converts.

Source data: https://github.com/VanStorm/Cyberpunk-Modding - CC BY 4.0,
attribution VanStorm. See data/ATTRIBUTION.md; this script is the "what was
changed" that the licence asks you to state.
"""
from __future__ import annotations

import sqlite3
import struct
import sys
import zlib
from pathlib import Path

BLOCK = 64
MAGIC = b"CWPX2"
UNSHIPPED = 0x80000000


def build(db_path: Path, out_path: Path, version: int | None = None) -> None:
    db = sqlite3.connect(str(db_path))
    names = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    if "versions" not in names or "unshipped" not in names:
        raise SystemExit("not a schema-2.0 resource-path database (no `versions`/`unshipped` table)")
    versions = db.execute("SELECT game_version, table_name, product_version FROM versions ORDER BY game_version").fetchall()
    if version is None:
        version = versions[-1][0]
    chosen = [v for v in versions if v[0] == version]
    if not chosen:
        raise SystemExit(f"version {version} not in database; have {[v[0] for v in versions]}")
    table, product = chosen[0][1], chosen[0][2]

    shipped: dict[int, str] = dict(db.execute(f"SELECT hash, path FROM [{table}] WHERE path IS NOT NULL"))
    known: dict[int, str] = dict(db.execute("SELECT hash, path FROM unshipped"))
    for _, other, _ in versions:
        if other != table:
            for h, p in db.execute(f"SELECT hash, path FROM [{other}] WHERE path IS NOT NULL"):
                if h not in shipped:
                    known[h] = p
    db.close()
    if not shipped:
        raise SystemExit(f"no resolved rows in {table} - wrong database?")
    overlap = shipped.keys() & known.keys()
    if overlap:
        raise SystemExit(f"{len(overlap)} hashes both shipped and unshipped - upstream invariant broken")

    rows = [(h, p, True) for h, p in shipped.items()] + [(h, p, False) for h, p in known.items()]

    # Path order for the body, so front coding sees shared prefixes.
    paths = sorted({p for _, p, _ in rows})
    if len(paths) >= UNSHIPPED:
        raise SystemExit("too many paths for the flag bit")
    ordinal = {p: i for i, p in enumerate(paths)}

    body = bytearray()
    starts: list[int] = []
    prev = b""
    for i, p in enumerate(paths):
        b = p.encode("utf-8")
        if i % BLOCK == 0:
            starts.append(len(body))
            body += struct.pack("<H", len(b)) + b
        else:
            n = 0
            limit = min(len(b), len(prev), 255)
            while n < limit and b[n] == prev[n]:
                n += 1
            body += bytes([n]) + struct.pack("<H", len(b) - n) + b[n:]
        prev = b

    # Hash order for the index, so the reader can binary-search fixed records.
    # Duplicate hashes cannot happen (hash is the primary key upstream), but a
    # duplicate PATH can map from two hashes; both entries are kept.
    hashes = bytearray()
    for h, p, ships in sorted(rows):
        hashes += struct.pack("<qI", h, ordinal[p] | (0 if ships else UNSHIPPED))

    blocks = b"".join(struct.pack("<I", s) for s in starts)

    header_len = len(MAGIC) + 4 * 8
    hash_off = header_len
    blk_off = hash_off + len(hashes)
    body_off = blk_off + len(blocks)

    raw = bytearray()
    raw += MAGIC
    raw += struct.pack("<II", len(rows), BLOCK)
    raw += struct.pack("<II", hash_off, len(hashes))
    raw += struct.pack("<II", blk_off, len(blocks))
    raw += struct.pack("<II", body_off, len(body))
    raw += hashes + blocks + body

    # Raw deflate, not gzip: .NET's DeflateStream reads exactly this, with no
    # header handling in the reader.
    packed = zlib.compress(bytes(raw), 6)[2:-4]

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(packed)

    print(f"version    {product} ({table})")
    print(f"paths      {len(paths):,}")
    print(f"hash rows  {len(rows):,}  shipped {len(shipped):,}  not shipped {len(known):,}")
    print(f"raw        {len(raw):,} bytes")
    print(f"written    {out_path}  ({len(packed):,} bytes)")


if __name__ == "__main__":
    args = sys.argv[1:]
    ver = None
    if "--version" in args:
        i = args.index("--version")
        ver = int(args[i + 1])
        del args[i:i + 2]
    if len(args) != 2:
        raise SystemExit(__doc__.strip().splitlines()[0] + "\n\nusage: Build-ResourcePathIndex.py <db> <out.cwpx> [--version 2510]")
    build(Path(args[0]), Path(args[1]), ver)
