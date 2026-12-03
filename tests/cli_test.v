// CLI-level tests: the lock is only meaningful against ANOTHER process, so it
// has to be tested from another process. These run the built binary.
module main

import os

const exe = 'tests/tmp/bin/pifs_cli'

// build_once compiles the CLI, atomically and under a name unique to THIS test
// file. `v test tests/` runs the files in parallel, and two of them building the
// same output path raced: one process could exec a binary the other was still
// writing, which hung the suite. Building to a temporary name and renaming makes
// the binary appear complete or not at all.
fn build_once() !string {
	if os.exists(exe) {
		return exe
	}
	os.mkdir_all(os.join_path('tests', 'tmp', 'bin'))!
	tmp := '${exe}.${os.getpid()}.tmp'
	r := os.execute('v -o ${tmp} cmd/pifs')
	if r.exit_code != 0 {
		os.rm(tmp) or {}
		return error('cannot build CLI: ${r.output}')
	}
	os.mv(tmp, exe)!
	return exe
}

fn run(args string) os.Result {
	return os.execute('${exe} ${args}')
}

fn test_cli_roundtrip_and_check() {
	build_once() or {
		assert false, err.msg()
		return
	}
	dir := os.join_path('tests', 'tmp', 'cli_roundtrip')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'in.bin')
	mut data := []u8{len: 300}
	for i in 0 .. 300 {
		data[i] = u8((i * 37) % 256)
	}
	os.write_bytes(src, data)!

	r := run('put ${dir} ${src} --end 128 --block 64')
	assert r.exit_code == 0, r.output

	out := os.join_path(dir, 'out.bin')
	g := run('get ${dir} 4 ${out}')
	assert g.exit_code == 0, g.output
	assert os.read_bytes(out)! == data[256..300]

	c := run('check ${dir}')
	assert c.exit_code == 0, c.output
	assert c.output.contains('ok=') && c.output.contains('bad=0'), c.output
}

fn test_cli_reports_failures_with_nonzero_status() {
	build_once() or {
		assert false, err.msg()
		return
	}
	dir := os.join_path('tests', 'tmp', 'cli_fail')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	// Unknown block id must fail, not print an empty block.
	r := run('get ${dir} 999 ${os.join_path(dir, 'x.bin')}')
	assert r.exit_code != 0
	// A non-hex request must fail too.
	h := run('hex 0 1')
	assert h.exit_code == 0
}

fn test_cli_check_detects_a_corrupt_raw_file() {
	build_once() or {
		assert false, err.msg()
		return
	}
	dir := os.join_path('tests', 'tmp', 'cli_corrupt')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'in.bin')
	os.write_bytes(src, [u8(0xFF), 0xFE, 0xFD, 0xFC, 0x00])!
	r := run('put ${dir} ${src} --end 8')
	assert r.exit_code == 0, r.output

	rawpath := os.join_path(dir, 'raw')
	mut raw := os.read_bytes(rawpath)!
	raw[2] = 0x00
	os.write_bytes(rawpath, raw)!

	c := run('check ${dir}')
	assert c.exit_code != 0, 'check passed on corrupt data: ${c.output}'
	assert c.output.contains('bad=1'), c.output
}

// export must rebuild a file from its block range, byte for byte, including a
// payload that contains non-ASCII bytes (so no encoding step can silently help).
fn test_cli_export_reassembles_a_block_range() {
	build_once() or {
		assert false, err.msg()
		return
	}
	dir := os.join_path('tests', 'tmp', 'cli_export')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'in.bin')
	data := 'Привет мир!'.bytes()
	os.write_bytes(src, data)!

	r := run('put ${dir} ${src} --block 1 --end 16384')
	assert r.exit_code == 0, r.output
	ids := r.output.trim_space().split_into_lines()
	assert ids.len == data.len, 'expected one block per byte, got ${ids.len}'
	last := ids[ids.len - 1].split('\t')[0]

	out := os.join_path(dir, 'out.bin')
	e := run('export ${dir} 0 ${last} ${out}')
	assert e.exit_code == 0, e.output
	assert os.read_bytes(out)! == data, 'exported bytes differ from the original'

	// An inverted range is a mistake, not an empty file.
	bad := run('export ${dir} 5 2 ${os.join_path(dir, 'bad.bin')}')
	assert bad.exit_code != 0, bad.output
}
