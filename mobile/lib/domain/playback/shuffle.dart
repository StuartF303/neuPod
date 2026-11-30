// SPDX-License-Identifier: MPL-2.0

/// The shuffle arithmetic of the firmware's play queue, ported bit for bit
/// from `app/runtime/play_queue.c` (constitution II; ADR 0022: port, don't
/// reimplement): the xorshift32 generator with its multiply-shift
/// `rnd_below`, and the keyed Feistel permutation that shuffles a library
/// range without an array.
///
/// Every value is an unsigned 32-bit number held in a Dart `int` and masked
/// after each step, as `uint32_t` arithmetic wraps. The app runs on the Dart
/// VM, whose 64-bit ints hold every intermediate product here exactly; the
/// one product that can pass 2^63 (`reseed`'s multiply) is reduced first.
///
/// Checked against the compiled C by
/// `test/domain/playback/play_queue_vectors_test.dart`.
library;

const int _m32 = 0xFFFFFFFF;

/// The state xorshift32 starts from when it would otherwise be 0
/// (`0x9E3779B9u` in `rnd()` and `pq_seed()`).
const int _zeroSeed = 0x9E3779B9;

/// `rnd()` and `rnd_below()` of play_queue.c: xorshift32, 4 bytes of state,
/// "enough for a shuffle (not security relevant)".
final class XorShift32 {
  XorShift32([int state = 0]) : _state = state & _m32;

  int _state;

  /// The generator's state (`q->rng`); 0 only before the first seed.
  int get state => _state;
  set state(int value) => _state = value & _m32;

  /// `pq_seed()`: 0 is replaced by a constant, then three outputs are
  /// discarded, because small seeds (a tick count) start xorshift in a weak
  /// patch.
  void seed(int seed) {
    final s = seed & _m32;
    _state = s != 0 ? s : _zeroSeed;
    for (var i = 0; i < 3; i++) {
      next();
    }
  }

  /// `rnd()`: the next value, 0 to 2^32 - 1.
  int next() {
    var x = _state != 0 ? _state : _zeroSeed;
    x ^= (x << 13) & _m32;
    x ^= x >> 17;
    x ^= (x << 5) & _m32;
    return _state = x;
  }

  /// `rnd_below()`: a value in [0, n) by multiply-shift (the bias is at most
  /// n / 2^32). [n] is at most 2^31 - 1 here (the longest library queue), so
  /// the product stays below 2^63.
  int below(int n) => (next() * n) >> 32;
}

/// `feistel_round()`: the round function, a 32-bit mix of the right half.
int _round(int r, int key, int round) {
  var v = (r * 0x9E3779B1 + key + round * 0x85EBCA6B) & _m32;
  v ^= v >> 15;
  v = (v * 0x2C1B3C6D) & _m32;
  v ^= v >> 12;
  v = (v * 0x297A2D39) & _m32;
  v ^= v >> 15;
  return v;
}

/// `half_bits()`: bits per half, so that both halves together hold n - 1.
int feistelHalfBits(int n) {
  var bits = 1;
  while (bits < 32 && ((n - 1) & _m32) >> bits != 0) {
    bits++;
  }
  return (bits + 1) ~/ 2;
}

int _once(int x, int h, int key, bool inverse) {
  final mask = (1 << h) - 1;
  var l = (x >> h) & mask, r = x & mask;
  if (!inverse) {
    for (var i = 0; i < 4; i++) {
      final t = l ^ (_round(r, key, i) & mask);
      l = r;
      r = t;
    }
  } else {
    for (var i = 3; i >= 0; i--) {
      final t = r ^ (_round(l, key, i) & mask);
      r = l;
      l = t;
    }
  }
  return (l << h) | r;
}

/// `perm()`: a keyed permutation of [0, n) (its inverse with [inverse]): a
/// balanced 4-round Feistel network over the smallest even number of bits
/// that holds n, cycle-walked (applied again while the result is outside
/// [0, n)). 0 when n < 2.
int feistelPermute(int x, int n, int key, {bool inverse = false}) {
  if (n < 2) return 0;
  final h = feistelHalfBits(n);
  final k = key & _m32;
  do {
    x = _once(x, h, k, inverse);
  } while (x >= n);
  return x;
}

/// `reseed()` of `app/runtime/player.c`: the firmware seeds the generator
/// from the tick count at the user's action, mixed with its previous state
/// (`os_tick_ms() * 2654435761u ^ g_q.rng`). The app passes its own
/// [entropy] (a clock, or a fixed value in tests) where the C reads the tick.
int reseedValue(int entropy, int state) =>
    _mul32(entropy & _m32, 2654435761) ^ (state & _m32);

/// a * b mod 2^32 without passing 2^63 (both are below 2^32).
int _mul32(int a, int b) =>
    (a * (b & 0xFFFF) + (((a * (b >> 16)) & 0xFFFF) << 16)) & _m32;
