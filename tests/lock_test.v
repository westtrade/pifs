// Cross-process locking and concurrency tests.
//
// The store's lock is only meaningful against ANOTHER process, so it cannot be
// tested with two stores opened in one process: a POSIX record lock is
// per-process and would be re-entered silently. Everything here runs the built
// binary as a child process.
//
// The lock holder is python3 using fcntl.lockf, NOT flock. V's filelock uses
// fcntl record locks, and flock and lockf do not exclude each other, so a
// flock-based holder would prove nothing.
module main

import os

const exe = 'tests/tmp/bin/pifs_lock'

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

fn fresh(name string) !string {
	dir := os.join_path('tests', 'tmp', name)
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	return dir
}

// A second process must be refused while another holds the lock, and must be
// allowed again once the holder exits. The whole choreography runs inside one
// shell so the holder is a real, independent process.
fn test_second_process_is_refused_while_locked() {
	build_once() or {
		assert false, err.msg()
		return
	}
	dir := fresh('lock_busy')!
	defer {
		os.rmdir_all(dir) or {}
	}
	// Create the store so LOCK exists.
	assert run('ls ${dir}').exit_code == 0

	holder := os.join_path(dir, 'holder.py')
	lock_path := os.join_path(dir, 'LOCK')
	os.write_file(holder, 'import fcntl, sys, time\n' +
		"f = open(r'${lock_path}', 'r+')\n" +
		'fcntl.lockf(f, fcntl.LOCK_EX)\n' +
		'time.sleep(5)\n')!

	// The holder takes the lock, the store must refuse, then the holder is
	// killed and the store must open again.
	// The choreography goes in a script file rather than a nested `sh -c "..."`:
	// inside double quotes the OUTER shell would expand $! and $? before the
	// inner shell ever saw them, and the holder would never be waited for.
	// The holder's stdout is redirected so os.execute() does not block on a pipe
	// the background process inherited.
	script := os.join_path(dir, 'run.sh')
	os.write_file(script, 'dir=\$1; exe=\$2\n' +
		'python3 "\$dir/holder.py" > "\$dir/holder.log" 2>&1 &\n' +
		'h=\$!\n' +
		'sleep 0.5\n' +
		'"\$exe" ls "\$dir" > "\$dir/busy.out" 2>&1\n' +
		'echo busy=\$?\n' +
		'kill -9 \$h 2>/dev/null\n' +
		'wait \$h 2>/dev/null\n' +
		'"\$exe" ls "\$dir" > "\$dir/free.out" 2>&1\n' +
		'echo free=\$?\n')!
	r := os.execute("sh '${script}' '${dir}' '${exe}'")
	out := r.output.trim_space()
	assert out.contains('busy=1'), 'a locked store was opened by a second process: ${out}'
	assert out.contains('free=0'), 'the store stayed locked after the holder exited: ${out}'
	busy_out := os.read_file(os.join_path(dir, 'busy.out')) or { '' }
	assert busy_out.contains('locked by another process'), busy_out
}

// Three separate processes writing in sequence: every block must land and stay
// readable, with no lost index records.
fn test_sequential_processes_do_not_lose_blocks() {
	build_once() or {
		assert false, err.msg()
		return
	}
	dir := fresh('lock_seq')!
	defer {
		os.rmdir_all(dir) or {}
	}
	for i in 0 .. 3 {
		src := os.join_path(dir, 'w${i}.bin')
		mut data := []u8{len: 16}
		for j in 0 .. 16 {
			data[j] = u8((i * 50 + j * 3) % 256)
		}
		os.write_bytes(src, data)!
		r := run('put ${dir} ${src} --end 64')
		assert r.exit_code == 0, r.output
	}
	ls := run('ls ${dir}')
	assert ls.exit_code == 0
	assert ls.output.trim_space().split_into_lines().len == 3, ls.output
	check := run('check ${dir}')
	assert check.exit_code == 0, check.output
	assert check.output.contains('ok=3'), check.output
}

// Killing a writer mid-scan must leave a store that still opens and reports no
// bad blocks: the unfinished block is either absent or fully valid.
fn test_killed_writer_leaves_a_readable_store() {
	build_once() or {
		assert false, err.msg()
		return
	}
	dir := fresh('lock_kill')!
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'big.bin')
	os.write_bytes(src, []u8{len: 4096, init: 0xAB})!
	// A large --end keeps the run busy long enough to be interrupted mid-scan.
	// `timeout -s KILL` is used instead of a hand-rolled background-kill: killing
	// the pid of a shell-backgrounded binary does not reliably reach the binary,
	// and the test then silently measures an uninterrupted run.
	killed := os.execute("timeout -s KILL 1 '${exe}' put '${dir}' '${src}' --end 16384 > '${dir}/put.out' 2>&1")
	// coreutils timeout reports 124 when it had to kill the command (137 with
	// --preserve-status); either way it must NOT be 0, which would mean the writer
	// finished and the test proved nothing about interruption.
	assert killed.exit_code in [124, 137], 'writer was not interrupted: exit ${killed.exit_code}'

	c := run('check ${dir}')
	assert c.exit_code == 0, 'store unreadable after a killed writer: ${c.output}'
	assert c.output.contains('bad=0'), c.output
}
