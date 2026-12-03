# πfs — hybrid filesystem on π digits

An experimental store that keeps blocks as **references into the hex expansion
of π**, falling back to a literal **`raw`** file when no reference can be
proven. Written in V (Vlang 0.5.2, stdlib only).

The design priority is **data safety and reversibility**, not proving anything
about π. If the digit computation were wrong, the store would still return the
original bytes, because a π address is only accepted after the bytes have been
re-extracted and compared, and every read is checksummed.

```
$ pifs put store file.bin
0	pi	0	2	0657de64      # bytes 24 3F were found at digit 0 of pi
1	raw	0	300	739aeee9     # 300 random bytes: no reference, stored literally
$ pifs check store
ok=2 bad=0
```

## Address model

A block location is `(kind, position, length, checksum)`. **The units differ by
kind and are never interchangeable:**

| kind  | `position` means                       | `length` means   | digit span           |
|-------|----------------------------------------|------------------|----------------------|
| `pi`  | index of the first **hex digit** of π  | bytes of payload | `2 * length` digits  |
| `raw` | **byte** offset inside `raw`           | bytes of payload | —                    |

`position 0` is the first hex digit after the radix point (`2`, then `4`, `3`,
`F`). It is not a byte offset and not a file offset. `checksum` is CRC-32 over
the payload bytes, stored so that a location can be verified without knowing
what it should contain.

A hex-digit *position* is not a *byte* offset: one byte of payload is two hex
digits, and the `raw` offset counts payload bytes only.

## Layout

```
pi/        BBP hex digits of pi: certified windows + a block cache
search/    KMP, fed block by block so a needle may straddle a boundary
index/     append-only record log (versioned, CRC per record, torn tail truncated)
raw/       append-only byte blob with fsync
storage/   the public store: routing between pi and raw, locking, checksums
cmd/pifs/  CLI: put, get, cat, ls, export, check, hex, bench, gc
tools/     pi_reference.py (independent cross-check), bench_scan.v
tests/     CLI-level tests + reference digit files
```

`pi`/`raw`/`index`/`search`/`storage` are top-level V modules; `cmd/pifs` is the
only `main`.

## Numerics

Digits come from the Bailey–Borwein–Plouffe series in **exact fixed point**:

```
pi = sum_k 16^-k * ( 4/(8k+1) - 2/(8k+4) - 1/(8k+5) - 1/(8k+6) )
```

Options that were measured before choosing:

| approach | verdict |
|---|---|
| `f64` | **rejected.** 53-bit mantissa; a float BBP emits silently wrong digits well before `n = 10^5`, with no signal that it did. |
| `math.big` fixed point | correct, but **unusable**: every operator allocates a fresh `Integer`, and V 0.5.2 has no GC (and `-autofree` is unavailable in this environment). Measured ~163 MB leaked per 4096-digit window; a full 16384-digit scan reached ~5.5 GB. |
| hand-rolled fixed point (`pi/fixed.v`) | **chosen.** Same exact semantics, 32-bit limbs in flat `[]u64`, allocated once per window and mutated in place. Five 4096-digit windows: constant ~0.4 MB instead of 818 MB. |
| interval estimates | used *on top* of the chosen path, not instead of it: the result is certified, see below. |
| ready-made implementations | not used at runtime; an independent Python reference (`tools/pi_reference.py`, Chudnovsky + exact-rational BBP, cross-checked against each other) exists **only for tests**. |

**Certification.** Each term is truncated below `2^-scale`, so the true value
lies in `[F-err, F+err]` for a computed bound `err` (`error_units`). A digit is
released only if both endpoints agree on its nibble; otherwise a
`PrecisionError` is returned. Digits are never "fixed" by clamping to `0..15`,
and a digit that cannot be certified is never the sole copy of data — the write
path falls back to `raw`.

**Cost.** BBP is `O(position)` terms per window. Extracting digits "at an
arbitrary position" does **not** make searching for an arbitrary sequence cheap;
the whole cost curve below is the consequence. One wide window serves a whole
range (a window's cost depends on its *start*, not its length), and sequential
reads reuse the cache.

Measured on this machine (4096-digit window, one call, single thread):

| start position | time |
|---|---|
| 0 | 365 ms |
| 1024 | 481 ms |
| 4096 | 758 ms |
| 8192 | 1157 ms |
| 16384 | 1945 ms |

A cold scan of the whole default range `0..16384` takes ~5.7 s with a peak RSS
of ~3.1 MB (measured: 5656 ms, 3132 kB). That measurement, not a guess, is why
`search_end` defaults to `16_384`: the same scan to 100 000 digits would cost a
minute and a half, which would make a store appear hung on its first write.
Raise it explicitly when hit rate matters more than latency.

## Write path

1. Split the payload into `block_bytes` chunks (default 1024).
2. Hex-encode the chunk (uppercase, 2 digits per byte).
3. Search for that hex string inside the configured π range with KMP, which is
   fed cached 4096-digit blocks so a match may straddle a block boundary.
4. On a hit, **re-extract** the digits through the same code path a later read
   will use and compare them to the needle. Only an exact match produces a `pi`
   location; a candidate that fails read-back is an error, never a silent
   fallthrough.
5. On a miss, append the original bytes to `raw` (`O_APPEND` + `fsync`) and
   record a `raw` location.
6. Append the index record and `fsync` it.

A technical failure during search or evaluation is reported as an error and
leaves the metadata untouched — it is never recorded as "not found".

## Metadata and crash safety

`index` is an append-only log of fixed 64-byte records:

```
0..4   magic "PIFS"      20..28  kind (0=pi, 1=raw)
4..6   format version    28..36  position
6..8   record length     36..44  length
8..12  CRC-32 of 12..64  44..48  payload checksum
12..20 block id          48..64  reserved
```

On open, the log is read up to the first record that fails magic, version,
length or CRC; the file is then **truncated to the last good record**, and the
number of discarded bytes is reported. This makes a torn tail harmless.

Ordering is data-before-metadata: the raw bytes are on disk before the record
that references them exists. A crash between the two leaves **orphan bytes that
nothing points at** — wasted space, never wrong data. The reverse order would
leave a record pointing at bytes that were never written, which is the failure
that actually returns wrong results, so it is not used. `pifs gc` reports how
many bytes are reclaimable; it does not remove them, because reclaiming raw
space means rewriting the file and renumbering offsets, and a partially applied
rewrite is exactly the kind of thing that loses data.

The store takes an exclusive `LOCK` file lock (POSIX record lock via
`filelock.new_file`) on open, so two processes cannot interleave index appends.

## Guarantees and limits

* `read(store(x)) == x` for any payload up to `block_bytes`, verified on every
  read by CRC-32 and covered by tests including zero bytes, `0xFF`, and empty
  input.
* A π location is never trusted on the strength of a search hit alone; it is
  re-derived and byte-compared at write time and re-derived again at read time.
* Corrupt, truncated, or unreadable `raw` data is a hard error, never a silent
  short read.
* `max_position` = 1 000 000 hex digits; digits are validated against an
  independent reference up to 65 536 (the `pi_hex_65536.txt` deep-sample test),
  and the default search range stays at 16 384 for the cost reason above.
* `max_digits` = 4096 per call; `block_bytes` default 1024.
* Deleting a block is not implemented, and `gc` only reports reclaimable
  bytes without removing them. There is no
  block reuse/dedup: storing the same payload twice yields two ids (both
  readable).
* This is a prototype: no compression, no directory hierarchy, no permissions.

## Mounting it as a disk

The store has no filenames and no directory tree, so it cannot be mounted
directly — a filesystem driver needs `readdir` and `stat`, which have nothing to
map onto a block index. What it can do is export a contiguous block range back
into a file, after which any format that the kernel already understands can
carry it.

There are two targets, and they differ only in whether the volume can be
*labelled*:

```
make image FILE=Readme.txt   # -> bin/image/Readme.txt.sqfs (squashfs)
make disk  FILE=Readme.txt   # -> bin/image/Readme.txt.iso  (ISO 9660, labelled)
```

`make disk` is the one that shows up in the desktop with a name. squashfs has no
volume-label field in its superblock at all, so Ubuntu can only call it
"Volume 4.1 KB"; ISO 9660 carries a volume label, and Joliet lets non-ASCII
survive into it. Both formats are read-only by construction, which matches what
the store can guarantee: it appends blocks and never rewrites them.

```
$ make disk FILE=Readme.txt LABEL="Жесткий диск π"
$ udisksctl loop-setup -f bin/image/Readme.txt.iso
Mapped file .../Readme.txt.iso as /dev/loop34.
$ lsblk
NAME    SIZE FSTYPE  LABEL          MOUNTPOINT
loop34   64K iso9660 Жесткий диск π /run/media/io/Жесткий диск π
```

udisks2 mounts it automatically and it appears in the volume list (`gio mount
-l`) that Nautilus' sidebar reads. Unmount with `udisksctl unmount -b
/dev/loop34`, detach with `udisksctl loop-delete -b /dev/loop34`.

Without root, `udisksctl loop-setup` is enough: udisks2 mounts the image and
adds it to the volume list, no sudo involved. squashfs additionally mounts
through `squashfuse` if udisks is not running. Everything above was verified
unprivileged through udisks2, not as root.

The blocks must be stored one byte per block for the payload to land in π at
all, and that is why this works for small files only. Measured on real files, a
4-byte block found zero matches in 120 samples against the default 16 384-digit
window, and a 1024-byte block has a probability of about `16^-2044`. At one byte
per block the index costs 64 bytes per payload byte, so "Привет мир!" (20 bytes)
is 20 π-blocks and a 1280-byte index.

## Testing

```
make test                  # all module suites + CLI test
make bench                 # the numbers above
make image FILE=Readme.txt # a mountable squashfs of one exported file
make disk  FILE=Readme.txt # the same as a labelled ISO, named in the desktop
```

The suite covers known π prefixes and deep windows against an independent
reference, ranges of different lengths, hits and misses, fallback to `raw`,
binary payloads with zero bytes, empty payloads, both address kinds, invalid
positions/lengths/offsets, integer overflow at `2^64-1`, corrupt `raw`, corrupt
and truncated index, restart recovery, a crash injected between the raw append
and the index write, repeated identical blocks, and cross-process locking
(verified against an unrelated `lockf` holder, which is what V's file lock
uses — `flock` does *not* interoperate).

Reference data lives in `tests/testdata/` and is regenerated only by
`tools/pi_reference.py`, never by the code under test.
