#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Generates the phone app's audio fixtures (format and gapless tests, phase 4).

    python3 scripts/app/gen_app_audio_fixtures.py [OUTDIR]     (default mobile/integration_test/assets/audio)

Pure standard library. Tools: flac, metaflac, lame, oggenc, opusenc, opusdec, ogg123 (brew install flac vorbis-tools
opus-tools lame) and macOS afconvert (AAC, ALAC). The sources are generated tones and sweeps, nothing is sampled.

Writes the files and manifest.json (see README.md beside them). Lossless files are byte-identical on every run; lossy
files are deterministic for the same encoder versions (stream serial numbers are pinned), recorded in the manifest.
Every lossless file is decoded again and compared with the source, every lossy file is decoded with a reference decoder
and checked against the manifest's frame and level ranges, so a bad encoder fails the run.

OUTDIR must be empty, absent, or hold only earlier fixtures (known extensions and README.md); anything else aborts.
"""
import hashlib, json, math, os, shutil, subprocess, sys, tempfile

OUT = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else
                      os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "mobile",
                                   "integration_test", "assets", "audio"))
TMP = tempfile.mkdtemp(prefix="neupod_audio_")
FULL = {16: 32767, 24: 8388607}
# Gapless means an exact length: a decoder must return the source's frame count, for every codec (Opus included: its
# pre-skip and end granule give the exact count). A decoder that cannot is not gapless for that format.
SLACK = {"mp3": 0, "aac": 0, "vorbis": 0, "opus": 0}
KNOWN_EXT = (".flac", ".m4a", ".mp3", ".ogg", ".opus", ".wav", ".json")
EXT = {"FLAC": "flac", "MP3": "mp3", "AAC": "m4a", "Ogg Vorbis": "ogg"}
F0, F1 = 300.0, 3000.0  # sweep range, Hz


def sine(rate, bits, freq, amp, n0, n):
    """Integer samples of amp * sin(2 pi freq i / rate) for sample indexes n0 .. n0+n-1 (phase kept exact by integer mod)."""
    full = FULL[bits]
    return [round(amp * full * math.sin(2 * math.pi * ((int(freq * 1000) * i) % (rate * 1000)) / (rate * 1000)))
            for i in range(n0, n0 + n)]


def make(rate, bits, ch, n, n0=0, freq=440.0):
    """Frames. Channel 0: amp 0.5 at freq; channel 1: amp 0.25 at freq * 1.5 (a fifth up), so a swap shows."""
    cols = [sine(rate, bits, freq * (1.5 ** c), 0.5 / (2 ** c), n0, n) for c in range(ch)]
    return [list(f) for f in zip(*cols)]


def chirp(rate, bits, amp, total, n0, n):
    """Linear sweep F0 -> F1 Hz over `total` frames: sample i is round(amp * full * sin(phase(i))),
    phase(i) = 2 pi (F0 i + (F1 - F0) i^2 / (2 total)) / rate, i the index in the whole signal (n0 .. n0+n-1).
    Unlike a steady tone it never repeats, so an offset of any size changes the samples."""
    full = FULL[bits]
    k = (F1 - F0) / total
    return [round(amp * full * math.sin(2 * math.pi * (F0 * i + k * i * i / 2) / rate)) for i in range(n0, n0 + n)]


def make_chirp(rate, bits, ch, total, n0, n):
    """Channel 0 amp 0.5, channel 1 the same sweep at amp 0.25 (so a channel swap shows)."""
    cols = [chirp(rate, bits, 0.5 / (2 ** c), total, n0, n) for c in range(ch)]
    return [list(f) for f in zip(*cols)]


def pcm_bytes(frames, bits):
    w = bits // 8
    return b"".join(v.to_bytes(w, "little", signed=True) for f in frames for v in f)


def md5(frames, bits):
    return hashlib.md5(pcm_bytes(frames, bits)).hexdigest()


def write_wav(path, frames, rate, bits, ch):
    """Plain PCM WAV (the wave module is avoided so the bytes are exactly what the header below says)."""
    data = pcm_bytes(frames, bits)
    hdr = (b"RIFF" + (36 + len(data)).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little")
           + (1).to_bytes(2, "little") + ch.to_bytes(2, "little") + rate.to_bytes(4, "little")
           + (rate * ch * bits // 8).to_bytes(4, "little") + (ch * bits // 8).to_bytes(2, "little")
           + bits.to_bytes(2, "little") + b"data" + len(data).to_bytes(4, "little"))
    with open(path, "wb") as f:
        f.write(hdr + data)


def read_wav(path):
    """(frames, rate, channels) of a PCM WAV; walks the chunks itself because decoders write WAVE_FORMAT_EXTENSIBLE."""
    d = open(path, "rb").read()
    pos, fmt, raw = 12, None, b""
    while pos + 8 <= len(d):
        tag, size = d[pos:pos + 4], int.from_bytes(d[pos + 4:pos + 8], "little")
        body = d[pos + 8:pos + 8 + size]
        if tag == b"fmt ":
            fmt = (int.from_bytes(body[2:4], "little"), int.from_bytes(body[4:8], "little"),
                   int.from_bytes(body[14:16], "little") // 8)
        elif tag == b"data":
            raw = body
        pos += 8 + size + (size & 1)
    ch, rate, width = fmt
    vals = [int.from_bytes(raw[i:i + width], "little", signed=True) for i in range(0, len(raw) - width + 1, width)]
    return [vals[i:i + ch] for i in range(0, len(vals) - ch + 1, ch)], rate, ch


def rms_db(frames, bits):
    """RMS over all channels, dB relative to full scale of `bits`."""
    s = sum(v * v for f in frames for v in f) / (len(frames) * len(frames[0]))
    return round(20 * math.log10(math.sqrt(s) / FULL[bits]), 2)


def run(*cmd):
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def tool_version(*cmd):
    p = subprocess.run(cmd, capture_output=True, text=True)
    return (p.stdout + p.stderr).strip().splitlines()[0]


MANIFEST = {
    "version": 2,
    "pcm_md5_convention": (
        "MD5 of the decoded PCM: interleaved channels, little-endian signed integers, bits/8 bytes per sample "
        "(24-bit is 3 bytes, no padding), no header. This is FLAC's STREAMINFO convention and that of "
        "tests/assets/audio/*.md5 (whose files hold: md5 rate channels bits frames)."),
    "signal": ("Files with tone_hz: channel 0 is a sine of amplitude 0.5 full scale, channel 1 a sine of amplitude "
               "0.25 at 1.5 x tone_hz; sample i is round(A * full * sin(2 pi f i / rate)). Files with sweep: a "
               "linear sweep sweep.f0 to sweep.f1 Hz over sweep.total frames (the generator's chirp()), channel 0 "
               "amplitude 0.5, channel 1 the same sweep at 0.25; sweep.start is the index of the file's first frame "
               "in the whole signal (0 for a single file and for track A, the join frame for track B)."),
    "lossy_notes": ("frames is the exact length of the source and a decoder must return exactly that many "
                    "(frames_min == frames_max == frames): the codec's delay and padding must be trimmed. rms_db is "
                    "the source's RMS in dB of full scale, rms_tolerance_db the allowed difference after decoding. "
                    "bits is the depth of the source the lossy file was made from. align (single lossy files) and "
                    "join_window (pairs) hold source samples to align the decoded output against: see the README."),
    "tools": {},
    "files": [],
    "gapless_pairs": [],
}
FILES = MANIFEST["files"]


def entry(name, fmt, rate, bits, ch, n, **kw):
    e = {"path": name, "format": fmt, "rate": rate, "bits": bits, "channels": ch, "frames": n}
    e.update(kw)
    FILES.append(e)


def zero_mp4_times(path):
    """afconvert stamps the current time into mvhd, tkhd and mdhd; zero it so the output is reproducible."""
    d = bytearray(open(path, "rb").read())

    def walk(s, e):
        p = s
        while p + 8 <= e:
            size, tag = int.from_bytes(d[p:p + 4], "big"), bytes(d[p + 4:p + 8])
            if tag in (b"mvhd", b"tkhd", b"mdhd"):
                assert d[p + 8] == 0, "version 1 header"
                d[p + 12:p + 20] = bytes(8)  # creation and modification time
            elif tag in (b"moov", b"trak", b"mdia"):
                walk(p + 8, p + size)
            p += size
    walk(0, len(d))
    open(path, "wb").write(d)


def encode(kind, wav, dest):
    if kind == "flac":
        run("flac", "-8", "-s", "-f", "--no-padding", "-o", dest, wav)
    elif kind == "alac":
        run("afconvert", wav, dest, "-f", "m4af", "-d", "alac")
    elif kind == "mp3":
        run("lame", "--quiet", "-b", "128", "-m", "j", "--noreplaygain", wav, dest)
    elif kind == "aac":
        run("afconvert", wav, dest, "-f", "m4af", "-d", "aac", "-b", "128000", "-q", "127")
    elif kind == "vorbis":
        run("oggenc", "-Q", "-q", "4", "-s", "1", "-o", dest, wav)
    elif kind == "opus":
        run("opusenc", "--quiet", "--bitrate", "96", "--serial", "1", wav, dest)
    else:
        raise ValueError(kind)
    if kind in ("alac", "aac"):
        zero_mp4_times(dest)


def decode(kind, path, bits=16):
    """Reference decode to a WAV in TMP; returns (frames, rate, channels)."""
    out = os.path.join(TMP, "dec_" + os.path.basename(path) + ".wav")
    if kind == "flac":
        run("flac", "-d", "-s", "-f", "-o", out, path)
    elif kind in ("alac", "aac"):
        run("afconvert", path, out, "-f", "WAVE", "-d", "LEI%d" % bits)
    elif kind == "mp3":
        run("lame", "--quiet", "--decode", path, out)
    elif kind == "vorbis":
        run("ogg123", "-q", "-d", "wav", "-f", out, path)
    elif kind == "opus":
        run("opusdec", "--quiet", path, out)
    return read_wav(out)


def check_lossy(name, kind, src, dec_rate_ch, rate, ch, bits=16):
    dec, drate, dch = dec_rate_ch
    assert (drate, dch) == (rate, ch), (name, drate, dch)
    n = len(src)
    assert n <= len(dec) <= n + SLACK[kind], (name, "decoder returned", len(dec), "frames, source", n)
    assert abs(rms_db(src, bits) - rms_db(dec, bits)) <= 1.0, (name, "RMS", rms_db(src, bits), rms_db(dec, bits))
    return dict(lossless=False, frames_min=n, frames_max=n + SLACK[kind], rms_db=rms_db(src, bits),
                rms_tolerance_db=1.0, reference_decode_frames=len(dec))


LAGS = 16


def correlation(seg, dec, first, lag):
    """Normalised correlation (both channels) of seg with the decoded frames shifted by `lag` frames."""
    xy = xx = yy = 0
    for i, f in enumerate(seg):
        g = dec[first + i + lag]
        for c in (0, 1):
            xy += f[c] * g[c]; xx += f[c] * f[c]; yy += g[c] * g[c]
    return xy / math.sqrt(xx * yy)


def window(name, src, dec, first, length, lossless):
    """Source samples src[first:first+length] (both channels) to align decoded output against.
    Lossless: the decode must equal them exactly (max_abs_error 0). Lossy: perceptual codecs move sample values by
    several percent, more than a one-frame shift moves a slow wave, so the test must align by correlation: over lags
    -lag_search..+lag_search the best must be lag 0 (expected_lag) and its correlation at least min_correlation, which
    a decoder some hundred frames late, a gap or a dropped or added frame at the join cannot reach."""
    seg = src[first:first + length]
    if lossless:
        assert dec[first:first + length] == seg, name
        return {"first_frame": first, "length": length, "ch0": [f[0] for f in seg], "ch1": [f[1] for f in seg],
                "max_abs_error": 0}
    cs = {lag: correlation(seg, dec, first, lag) for lag in range(-LAGS, LAGS + 1)}
    assert max(cs, key=cs.get) == 0, (name, "reference decode is not aligned", cs)
    other = max(v for k, v in cs.items() if k != 0)
    assert cs[0] - other > 0.005, (name, "lag 0 not distinct enough", cs[0], other)
    measured = max(abs(a - b) for x, y in zip(seg, dec[first:first + length]) for a, b in zip(x, y))
    return {"first_frame": first, "length": length, "ch0": [f[0] for f in seg], "ch1": [f[1] for f in seg],
            "lag_search": LAGS, "expected_lag": 0, "min_correlation": math.floor((cs[0] - 0.01) * 1000) / 1000,
            "measured_correlation": round(cs[0], 4), "best_other_lag_correlation": round(other, 4),
            "measured_max_abs_error": measured}


def lossless(name, kind, rate, bits, ch, secs, freq=440.0):
    n = round(rate * secs)
    frames = make(rate, bits, ch, n, freq=freq)
    wav = os.path.join(TMP, name + ".wav")
    write_wav(wav, frames, rate, bits, ch)
    dest = os.path.join(OUT, name)
    if kind == "wav":
        shutil.copyfile(wav, dest)
    else:
        encode(kind, wav, dest)
        assert decode(kind, dest, bits)[0] == frames, name + ": round trip differs from the source"
        if kind == "flac":
            fm = subprocess.run(["metaflac", "--show-md5sum", dest], capture_output=True, text=True).stdout.strip()
            assert fm == md5(frames, bits), name + ": FLAC STREAMINFO md5 differs from the source"
    entry(name, {"flac": "FLAC", "alac": "ALAC", "wav": "WAV"}[kind], rate, bits, ch, n, lossless=True,
          tone_hz=freq, pcm_md5=md5(frames, bits))


def lossy(name, kind, fmt, rate, ch, secs, **kw):
    n = round(rate * secs)
    frames = make_chirp(rate, 16, ch, n, 0, n)
    wav = os.path.join(TMP, name + ".wav")
    write_wav(wav, frames, rate, 16, ch)
    dest = os.path.join(OUT, name)
    encode(kind, wav, dest)
    dec = decode(kind, dest)
    info = check_lossy(name, kind, frames, dec, rate, ch)
    info["align"] = window(name, frames, dec[0], n * 3 // 4 - 128, 256, lossless=False)
    entry(name, fmt, rate, 16, ch, n, sweep=dict(f0=F0, f1=F1, total=n, start=0), **kw, **info)


def pick_join(rate, ch0_total_frames, near):
    """Join frame within 100 frames of `near`: where channel 0 of the sweep crosses zero (the steep part of the
    wave), so a dropped or added frame shows as a large step. Returns the index J with x[J-1] < 0 <= x[J] closest to 0."""
    total = ch0_total_frames
    xs = chirp(rate, 16, 0.5, total, near - 100, 200)
    best = min((abs(xs[i - 1]) + abs(xs[i]), near - 100 + i) for i in range(1, 200) if xs[i - 1] < 0 <= xs[i])
    return best[1]


def pair_sweep(name, kind, fmt, rate, secs, b_secs=None):
    """Gapless pair: one sweep over secs + b_secs (b_secs defaults to secs), cut at a zero crossing near secs; B
    carries on at the next index."""
    bits, ch = 16, 2
    a_frames = round(rate * secs)
    total = a_frames + round(rate * (secs if b_secs is None else b_secs))
    join = pick_join(rate, total, a_frames)
    A = make_chirp(rate, bits, ch, total, 0, join)
    B = make_chirp(rate, bits, ch, total, join, total - join)
    full = A + B
    decoded, parts = [], []
    for tag, fr, start in (("a", A, 0), ("b", B, join)):
        fname = "%s_%s.%s" % (name, tag, EXT[fmt])
        wav = os.path.join(TMP, fname + ".wav")
        write_wav(wav, fr, rate, bits, ch)
        dest = os.path.join(OUT, fname)
        encode(kind, wav, dest)
        dec = decode(kind, dest)
        decoded += dec[0]
        if kind == "flac":
            assert dec[0] == fr, fname
            info = dict(lossless=True, pcm_md5=md5(fr, bits))
        else:
            info = check_lossy(fname, kind, fr, dec, rate, ch)
        entry(fname, fmt, rate, bits, ch, len(fr), gapless_pair=name, **info,
              sweep=dict(f0=F0, f1=F1, total=total, start=start))
        parts.append(fname)
    jw = window(name, full, decoded, join - 128, 256, lossless=(kind == "flac"))
    MANIFEST["gapless_pairs"].append({
        "name": name, "format": fmt, "a": parts[0], "b": parts[1], "rate_a": rate, "rate_b": rate,
        "bits": bits, "channels": ch, "gapless": True, "sweep": dict(f0=F0, f1=F1, total=total),
        "join_frame": join, "total_frames": total,
        "last_a": A[-1], "first_b": B[0],
        # Step of channel 0 across the join in the source: a zero crossing, so a steep part of the wave.
        "join_step_ch0": abs(B[0][0] - A[-1][0]),
        "join_window": jw,
        "note": ("Decode A and B, concatenate the output, and compare join_window.ch0/ch1 with the decoded frames "
                 "join_window.first_frame .. +length (frame numbers of the concatenation, A's first frame is 0): "
                 "for FLAC every sample must equal the source; for the lossy formats align by correlation as described in "
                 "lossy_notes and the README (best lag 0, correlation at least min_correlation).")})


def pair_mismatch(name, kind, fmt, rate_a, rate_b, secs, freq):
    """44.1 kHz track then 48 kHz track of one 441 Hz tone. Time continues across the join, so B starts at the sample
    index of B's rate that falls at the same instant as the frame after A's last: b_start = round(na / rate_a * rate_b)
    (22050 frames at 44.1 kHz is 0.5 s, which is frame 24000 at 48 kHz). A gap is allowed here."""
    bits, ch = 16, 2
    na, nb = round(rate_a * secs), round(rate_b * secs)
    b_start = round(na / rate_a * rate_b)
    A = make(rate_a, bits, ch, na, 0, freq)
    B = make(rate_b, bits, ch, nb, b_start, freq)
    parts = []
    for tag, fr, rate in (("a", A, rate_a), ("b", B, rate_b)):
        fname = "%s_%s.%s" % (name, tag, EXT[fmt])
        wav = os.path.join(TMP, fname + ".wav")
        write_wav(wav, fr, rate, bits, ch)
        dest = os.path.join(OUT, fname)
        encode(kind, wav, dest)
        assert decode(kind, dest)[0] == fr, fname
        entry(fname, fmt, rate, bits, ch, len(fr), tone_hz=freq, gapless_pair=name, lossless=True,
              pcm_md5=md5(fr, bits))
        parts.append(fname)
    MANIFEST["gapless_pairs"].append({
        "name": name, "format": fmt, "a": parts[0], "b": parts[1], "rate_a": rate_a, "rate_b": rate_b,
        "bits": bits, "channels": ch, "tone_hz": freq, "gapless": False, "join_frame": na, "total_frames": na + nb,
        "b_start_index": b_start, "b_start_formula": "round(join_frame / rate_a * rate_b)",
        "note": ("Rates differ (44.1 kHz then 48 kHz): the output may be reopened, so a gap is allowed. Both tracks "
                 "must play, in order, to their ends.")})


def main():
    os.makedirs(OUT, exist_ok=True)
    stray = [f for f in os.listdir(OUT) if f != "README.md" and not f.endswith(KNOWN_EXT)]
    if stray:
        sys.exit("refusing to clean %s: not a fixture directory (found %s)" % (OUT, stray[:5]))
    for f in os.listdir(OUT):
        if f != "README.md":
            os.remove(os.path.join(OUT, f))
    lossless("flac16_44k_st.flac", "flac", 44100, 16, 2, 1.0)
    lossless("flac24_96k_st.flac", "flac", 96000, 24, 2, 0.5)
    lossless("flac24_192k_st.flac", "flac", 192000, 24, 2, 0.5)
    lossless("alac16_44k_st.m4a", "alac", 44100, 16, 2, 1.0)
    lossless("alac24_48k_st.m4a", "alac", 48000, 24, 2, 0.5)
    lossless("wav16_44k_st.wav", "wav", 44100, 16, 2, 0.5)
    lossless("wav24_48k_st.wav", "wav", 48000, 24, 2, 0.5)
    lossy("mp3_44k_st.mp3", "mp3", "MP3", 44100, 2, 1.0, gapless_header="LAME/Xing")
    lossy("aac_44k_st.m4a", "aac", "AAC", 44100, 2, 1.0, gapless_header="iTunSMPB")
    lossy("vorbis_44k_st.ogg", "vorbis", "Ogg Vorbis", 44100, 2, 1.0)
    lossy("opus_48k_st.opus", "opus", "Opus", 48000, 2, 1.0)
    pair_sweep("gapless_flac", "flac", "FLAC", 44100, 0.75)
    pair_sweep("gapless_mp3", "mp3", "MP3", 44100, 0.75)
    pair_sweep("gapless_aac", "aac", "AAC", 44100, 0.75)
    pair_sweep("gapless_vorbis", "vorbis", "Ogg Vorbis", 44100, 0.75)
    # A long A (12.5 s), so a queue edit can come before the iOS engine lines up B in A's last 10 s (owner,
    # 2026-12-17); B is short, to keep the capture small.
    pair_sweep("gapless_flac_long", "flac", "FLAC", 44100, 12.5, b_secs=1.0)
    pair_mismatch("mismatch_flac", "flac", "FLAC", 44100, 48000, 0.5, 441.0)
    MANIFEST["tools"] = {
        "flac": tool_version("flac", "--version"), "lame": tool_version("lame", "--version"),
        "oggenc": tool_version("oggenc", "--version"), "opusenc": tool_version("opusenc", "--version"),
        "afconvert": "macOS afconvert (system)"}
    with open(os.path.join(OUT, "manifest.json"), "w") as f:
        json.dump(MANIFEST, f, indent=1)
        f.write("\n")
    shutil.rmtree(TMP)


main()
