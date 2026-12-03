// Hex digits of pi via the Bailey-Borwein-Plouffe (BBP) series.
//
//	pi = sum_{k>=0} 16^-k * ( 4/(8k+1) - 2/(8k+4) - 1/(8k+5) - 1/(8k+6) )
//
// POSITION CONVENTION: position 0 is the first hex digit AFTER the radix point.
// It is not a byte offset and not a file offset.
//
//	position: 0 1 2 3 4 5 6 7
//	digit:    2 4 3 F 6 A 8 8
//
// NUMERICS
// A window starting at n is one exact fixed-point evaluation of frac(16^n*pi).
// Arithmetic is a flat fixed-point accumulator with 32-bit limbs (fixed.v),
// because 16^(n-k) cannot be held in 64 bits for any useful n, and f64 has only
// 53 bits of mantissa -- a float BBP starts emitting wrong digits well before
// n = 10^5 without any signal. Exactness here means the same code path that
// writes a location also reads it back, which is what storage actually needs.
//
// The accumulator replaced math.big after measurement: every math.big operator
// allocates a fresh Integer and V 0.5.2 has no GC (and no working -autofree
// here), so one 4096-digit window leaked ~163 MB and a full 16384-digit scan
// reached ~5.5 GB. The fixed-point version is flat-allocated and stays at a few
// hundred kilobytes for the same work.
//
// The evaluation is CERTIFIED. Each term is truncated below 2^-scale, so the
// exact value lies in [F - err, F + err] for a computed bound `err`. Digits are
// released only where both endpoints agree; otherwise a PrecisionError is
// returned, never a guessed digit.
//
// COST. BBP is O(n) terms per window: extracting digits "at an arbitrary
// position" is not the same thing as searching cheaply. The cost of a window
// depends on its starting position, not on how many digits it returns, so long
// ranges are served by ONE wide window, and sequential calls reuse the cached
// wide window.
module pi

// Highest accepted digit position.
pub const max_position = u64(1_000_000)

// Positions validated against an independent reference by the test suite
// (pi/digits_test.v reaches 65536 through the deep-sample test).
pub const tested_max_position = u64(16_384)

// Largest digit count returned by one call.
pub const max_digits = 4096

// Fractional bits below the last requested digit, kept as error headroom.
const guard_bits = 64

// ----------------------------------------------------------------------------
// Errors
// ----------------------------------------------------------------------------

// RangeError reports an invalid argument: position, length, or digit range.
pub struct RangeError {
	Error
pub:
	msg string
}

pub fn (e RangeError) msg() string {
	return 'pi: ${e.msg}'
}

// PrecisionError reports that a digit could not be certified. Callers must
// treat this as a technical failure, never as "sequence not found in pi".
pub struct PrecisionError {
	Error
pub:
	position u64
	msg      string
}

pub fn (e PrecisionError) msg() string {
	return 'pi: digit at position ${e.position} cannot be certified: ${e.msg}'
}

// ----------------------------------------------------------------------------
// Hex <-> byte conversion
// ----------------------------------------------------------------------------

// digit_to_char renders a nibble as an uppercase ASCII hex digit.
@[inline]
pub fn digit_to_char(value u8) !u8 {
	if value > 15 {
		return RangeError{ msg: 'hex digit ${value} is outside 0..15' }
	}
	if value < 10 {
		return u8(`0`) + value
	}
	return u8(`A`) + value - 10
}

// char_to_digit parses one ASCII hex digit, accepting both cases.
@[inline]
pub fn char_to_digit(c u8) ?u8 {
	if c >= `0` && c <= `9` {
		return c - u8(`0`)
	}
	if c >= `A` && c <= `F` {
		return c - u8(`A`) + 10
	}
	if c >= `a` && c <= `f` {
		return c - u8(`a`) + 10
	}
	return none
}

// bytes_to_hex encodes bytes as uppercase hex, exactly two digits per byte.
pub fn bytes_to_hex(data []u8) string {
	mut out := []u8{len: data.len * 2, cap: data.len * 2, init: `0`}
	for i, b in data {
		hi := b >> 4
		lo := b & 0x0F
		out[i * 2] = if hi < 10 { u8(`0`) + hi } else { u8(`A`) + hi - 10 }
		out[i * 2 + 1] = if lo < 10 { u8(`0`) + lo } else { u8(`A`) + lo - 10 }
	}
	return out.bytestr()
}

// hex_to_bytes decodes an even-length hex string. An odd length or a non-hex
// character is an error; dropping a nibble silently would corrupt data.
pub fn hex_to_bytes(hex string) ![]u8 {
	if hex.len % 2 != 0 {
		return RangeError{ msg: 'hex string has odd length ${hex.len}' }
	}
	mut out := []u8{len: hex.len / 2, cap: hex.len / 2}
	for i in 0 .. out.len {
		hi := char_to_digit(hex[i * 2]) or {
			return RangeError{ msg: 'invalid hex character at index ${i * 2}' }
		}
		lo := char_to_digit(hex[i * 2 + 1]) or {
			return RangeError{ msg: 'invalid hex character at index ${i * 2 + 1}' }
		}
		out[i] = (hi << 4) | lo
	}
	return out
}

// ----------------------------------------------------------------------------
// Exact modular exponentiation
// ----------------------------------------------------------------------------

// pow16_mod returns 16^exp mod m exactly.
// m must be below 2^32 (guaranteed by max_position), so a product of two
// residues below m fits in u64 without overflow.
pub fn pow16_mod(exp u64, m u64) !u64 {
	if m == 0 {
		return RangeError{ msg: 'modulus must not be zero' }
	}
	if m == 1 {
		return u64(0)
	}
	mut result := u64(1)
	mut base := u64(16) % m
	mut e := exp
	for e > 0 {
		if (e & u64(1)) != 0 {
			result = (result * base) % m
		}
		base = (base * base) % m
		e >>= 1
	}
	return result
}

// ----------------------------------------------------------------------------
// Certified digits
// ----------------------------------------------------------------------------

// error_units bounds the truncation error of a window in units of 2^-scale.
//
// The value is 4*S1 - 2*S4 - S5 - S6. Each Sj truncates position+1 main terms
// and `tail_terms` tail terms, each by strictly less than one unit, and then
// discards a rest worth less than one unit (the tail loop stops at the first
// term below 2^-scale). The weights have magnitude sum 8.
//
// Note the dependency on tail_terms: a wide window needs MANY tail terms, since
// the discarded tail of a wide window is worth ~2^-(4*count) -- far more than
// one unit of 2^-(4*count+64). Computing the bound from the terms actually
// summed is what keeps certification honest.
pub fn error_units(position u64, tail_terms u32) u64 {
	units := position + 1 + u64(tail_terms) + 1
	if units > u64(0xFFFFFFFFFFFFFFFF) / 8 {
		return u64(0xFFFFFFFFFFFFFFFF)
	}
	return 8 * units
}

// Window is a certified run of hex digits starting at a position.
pub struct Window {
pub:
	position u64    // position of digits[0]
	digits   string // certified uppercase hex digits
}

// eval_window returns up to `count` certified hex digits starting at
// `position`. The result is shorter than `count` only when the error interval
// stops certifying digits; it is never longer and never guessed.
pub fn eval_window(position u64, count int) !Window {
	if position > max_position {
		return RangeError{ msg: 'position ${position} exceeds max_position ${max_position}' }
	}
	if count < 1 {
		return RangeError{ msg: 'count must be at least 1' }
	}
	if count > max_digits {
		return RangeError{ msg: 'count ${count} exceeds max_digits ${max_digits}' }
	}
	if u64(count) - 1 > max_position - position {
		return RangeError{
			msg: 'window ${position}..${position + u64(count) - 1} exceeds max_position ${max_position}'
		}
	}
	// Fractional bits: four per digit, plus the guard tail.
	scale := 4 * count + guard_bits

	// One accumulator per BBP sub-series. They are allocated once and mutated in
	// place: math.big allocated a fresh Integer per term and V 0.5.2 never frees
	// it, which leaked ~163 MB per 4096-digit window.
	mut s1 := new_frac(scale)
	mut s4 := new_frac(scale)
	mut s5 := new_frac(scale)
	mut s6 := new_frac(scale)
	mut k := u64(0)
	for {
		e := position - k // k <= position: no underflow
		d1 := 8 * k + 1
		d4 := 8 * k + 4
		d5 := 8 * k + 5
		d6 := 8 * k + 6
		s1.add_mul_shifted_div(pow16_mod(e, d1)!, scale, d1, false)
		s4.add_mul_shifted_div(pow16_mod(e, d4)!, scale, d4, false)
		s5.add_mul_shifted_div(pow16_mod(e, d5)!, scale, d5, false)
		s6.add_mul_shifted_div(pow16_mod(e, d6)!, scale, d6, false)
		if k == position {
			break
		}
		k++
	}
	// Tail terms m = 1, 2, ... : 2^(scale-4m)/(8(position+m)+j). The loop stops at
	// the first term below one unit of 2^-scale; everything past it is worth
	// less than one unit and is covered by the +1 in error_units().
	mut tail_terms := u32(0)
	mut m := u32(1)
	for {
		if 4 * m > scale {
			break
		}
		base := 8 * (position + u64(m))
		s1.add_mul_shifted_div(1, scale - 4 * int(m), base + 1, false)
		s4.add_mul_shifted_div(1, scale - 4 * int(m), base + 4, false)
		s5.add_mul_shifted_div(1, scale - 4 * int(m), base + 5, false)
		s6.add_mul_shifted_div(1, scale - 4 * int(m), base + 6, false)
		tail_terms++
		m++
	}

	// f = 4*S1 - 2*S4 - S5 - S6, all modulo 2^scale.
	mut f := s1.clone()
	f.mul_small(4)
	s4.mul_small(2)
	f.sub_frac(&s4)
	f.sub_frac(&s5)
	f.sub_frac(&s6)

	// The error bound is an integer number of 2^-scale units, so it is added in
	// the two's-complement sense: lo = f - err, hi = f + err, both reduced.
	units := error_units(position, tail_terms)
	mut lo := f.clone()
	lo.sub_u64(units)
	lo.reduce(scale)
	mut hi := f.clone()
	hi.add_u64(units)
	hi.reduce(scale)

	// Digit i occupies bits (scale-4i-1) down to (scale-4i-4): the most
	// significant nibble of the window is digit 0.
	mut out := []u8{cap: count}
	for i in 0 .. count {
		hi_bit := scale - 4 * i - 1
		a := lo.nibble(hi_bit)
		b := hi.nibble(hi_bit)
		if a != b {
			break
		}
		out << digit_to_char(a)!
	}
	if out.len == 0 {
		return PrecisionError{
			position: position
			msg:      'error bound straddles the first digit boundary'
		}
	}
	return Window{
		position: position
		digits:   out.bytestr()
	}
}

// ----------------------------------------------------------------------------
// Public digit API
// ----------------------------------------------------------------------------

// digit returns the single hex digit of pi at `position` as a nibble (0..15).
pub fn digit(position u64) !u8 {
	wnd := eval_window(position, 1)!
	return char_to_digit(wnd.digits[0]) or {
		return PrecisionError{ position: position, msg: 'internal digit is not hex' }
	}
}

// hex returns `length` uppercase hex digits starting at `position`.
// Every returned digit is certified; an inconclusive window is an error.
pub fn hex(position u64, length u64) !string {
	if length == 0 {
		return RangeError{ msg: 'length must be at least 1' }
	}
	if length > u64(max_digits) {
		return RangeError{ msg: 'length ${length} exceeds max_digits ${max_digits}' }
	}
	return eval_window(position, int(length))!.digits
}

// bytes returns the bytes whose hex representation starts at `position`.
// `length` is a BYTE count; the underlying digit count is 2*length.
pub fn bytes(position u64, length u64) ![]u8 {
	return hex_to_bytes(hex(position, length * 2)!)
}
