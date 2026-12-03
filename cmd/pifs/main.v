// pifs -- hybrid pi/raw storage.
//
// The CLI is deliberately thin: every operation is one call into the storage module,
// so what the tests exercise is what the tool runs.
module main

import os
import time
import pi
import storage
import raw

const usage = 'usage:
  pifs put   <dir> <file>   store a file, print its block ids
  pifs get   <dir> <id> <out>  read a block back
  pifs cat   <dir> <id>     read a block to stdout
  pifs ls    <dir>          list blocks
  pifs export <dir> <from> <to> <out>  reassemble a block range into a file
  pifs check <dir>          verify every block in the index
  pifs hex   <pos> <len>    print pi digits
  pifs bench <dir>          measure store/read
  pifs gc    <dir>          report reclaimable bytes
'

struct Opts {
mut:
	kind  string
	dir   string
	rest  []string
	start u64
	// Must match storage.Config's measured default (see the comment there):
	// a 100k-digit scan costs about 90 s per miss, which makes a CLI that
	// silently does it unusable. Raise with --end when that trade is wanted.
	end   u64 = 16_384
	block int = 1024
	cache int = 262_144
}

fn config_of(o Opts) storage.Config {
	return storage.Config{
		search_start: o.start
		search_end:   o.end
		block_bytes:  o.block
		cache_digits: o.cache
	}
}

fn open_store(dir string, o Opts) !storage.Store {
	return storage.open(dir, config_of(o))
}

// put splits the file into block-sized chunks and stores each one.
fn cmd_put(o Opts) ! {
	path := o.rest[0]
	data := os.read_bytes(path)!
	mut s := open_store(o.dir, o)!
	defer {
		s.close() or {}
	}
	if data.len == 0 {
		loc := s.store([]u8{})!
		println('${loc.id}\t${loc.kind}\t${loc.position}\t${loc.length}\t${loc.checksum:08x}')
		return
	}
	mut off := 0
	for off < data.len {
		end := if off + o.block < data.len { off + o.block } else { data.len }
		chunk := data[off..end]
		loc := s.store(chunk)!
		println('${loc.id}\t${loc.kind}\t${loc.position}\t${loc.length}\t${loc.checksum:08x}')
		off = end
	}
	s.flush()!
}

fn find_or_fail(s &storage.Store, id string) !storage.Location {
	n := id.u64()
	loc := s.lookup(n) or { return error('no such block: ${id}') }
	return loc
}

fn cmd_get(o Opts) ! {
	mut s := open_store(o.dir, o)!
	defer {
		s.close() or {}
	}
	loc := find_or_fail(s, o.rest[0])!
	data := s.read(loc)!
	os.write_bytes(o.rest[1], data)!
}

fn cmd_cat(o Opts) ! {
	mut s := open_store(o.dir, o)!
	defer {
		s.close() or {}
	}
	loc := find_or_fail(s, o.rest[0])!
	data := s.read(loc)!
	print(data.bytestr())
}

// cmd_export reassembles a contiguous run of block ids into one file.
//
// The store records blocks, not files: a `put` of one file appends its blocks in
// order, so the file is exactly the id range that put printed. Exporting a range
// is therefore unambiguous, where guessing "all blocks" would silently glue two
// unrelated files together.
fn cmd_export(o Opts) ! {
	from := o.rest[0].u64()
	to := o.rest[1].u64()
	if to < from {
		return error('export: id range ${from}..${to} is inverted')
	}
	mut s := open_store(o.dir, o)!
	defer {
		s.close() or {}
	}
	mut out := []u8{}
	mut id := from
	for id <= to {
		loc := s.lookup(id) or { return error('export: no such block: ${id}') }
		data := s.read(loc)!
		out << data
		id++
	}
	os.write_bytes(o.rest[2], out)!
	println('${out.len}')
}

fn cmd_ls(o Opts) ! {
	mut s := open_store(o.dir, o)!
	defer {
		s.close() or {}
	}
	for b in s.blocks() {
		println('${b.id}\t${b.kind}\t${b.position}\t${b.length}\t${b.checksum:08x}')
	}
}

// cmd_check re-reads every block and compares it with its recorded checksum.
// This is the operation that must never report success for corrupt data.
fn cmd_check(o Opts) ! {
	mut s := open_store(o.dir, o)!
	defer {
		s.close() or {}
	}
	mut ok := 0
	mut bad := 0
	for b in s.blocks() {
		s.read(b) or {
			println('FAIL\t${b.id}\t${err}')
			bad++
			continue
		}
		ok++
	}
	println('ok=${ok} bad=${bad}')
	if bad > 0 {
		return error('${bad} block(s) failed verification')
	}
}

fn cmd_hex(o Opts) ! {
	pos := o.rest[0].u64()
	len := o.rest[1].u64()
	println(pi.hex(pos, len)!)
}

// cmd_bench measures the two costs the defaults were chosen from: one cold
// window at the far end of the search range, and this store's own throughput.
fn cmd_bench(o Opts) ! {
	sw := time.new_stopwatch()
	_ := pi.hex(o.end, 4096)!
	window_ms := sw.elapsed().milliseconds()

	mut s := open_store(o.dir, o)!
	defer {
		s.close() or {}
	}
	mut payload := []u8{len: o.block, init: 0}
	for i in 0 .. payload.len {
		payload[i] = u8((i * 37) & 0xFF)
	}
	sw2 := time.new_stopwatch()
	reps := 8
	for _ in 0 .. reps {
		_ = s.store(payload)!
	}
	store_ms := sw2.elapsed().milliseconds()

	mut ids := s.blocks()
	if ids.len > reps {
		ids = ids[ids.len - reps..]
	}
	sw3 := time.new_stopwatch()
	for b in ids {
		_ = s.read(b)!
	}
	read_ms := sw3.elapsed().milliseconds()

	println('window at ${o.end} (4096 digits): ${window_ms} ms')
	println('store ${reps}x${o.block} bytes: ${store_ms} ms')
	println('read  ${reps}x${o.block} bytes: ${read_ms} ms')
}

fn cmd_gc(o Opts) ! {
	mut s := open_store(o.dir, o)!
	defer {
		s.close() or {}
	}
	mut used := u64(0)
	for b in s.blocks() {
		if b.kind == .raw {
			used += b.length
		}
	}
	raw_size := if os.exists(os.join_path(o.dir, 'raw')) {
		u64(os.file_size(os.join_path(o.dir, 'raw')))
	} else {
		u64(0)
	}
	println('raw file: ${raw_size} bytes, live blocks: ${used} bytes, reclaimable: ${raw_size - used} bytes')
}

fn main() {
	args := os.args
	if args.len < 2 {
		print(usage)
		exit(1)
	}
	mut o := Opts{
		kind: args[1]
	}
	mut pos := []string{}
	mut i := 2
	for i < args.len {
		a := args[i]
		if a == '--start' && i + 1 < args.len {
			o.start = args[i + 1].u64()
			i += 2
			continue
		}
		if a == '--end' && i + 1 < args.len {
			o.end = args[i + 1].u64()
			i += 2
			continue
		}
		if a == '--block' && i + 1 < args.len {
			o.block = args[i + 1].int()
			i += 2
			continue
		}
		if a == '--cache' && i + 1 < args.len {
			o.cache = args[i + 1].int()
			i += 2
			continue
		}
		pos << a
		i++
	}
	// Positionals mean different things per command: `hex` takes no store
	// directory, everything else takes one first.
	if o.kind != 'hex' && pos.len > 0 {
		o.dir = pos[0]
		o.rest = pos[1..]
	} else {
		o.rest = pos
	}
	res := match o.kind {
		'put' { cmd_put(o) }
		'get' { cmd_get(o) }
		'cat' { cmd_cat(o) }
		'ls' { cmd_ls(o) }
		'export' { cmd_export(o) }
		'check' { cmd_check(o) }
		'hex' { cmd_hex(o) }
		'bench' { cmd_bench(o) }
		'gc' { cmd_gc(o) }
		else {
			print(usage)
			exit(1)
		}
	}
	res or {
		eprintln('error: ${err}')
		exit(1)
	}
}
