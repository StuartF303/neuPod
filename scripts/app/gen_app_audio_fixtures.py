#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Generates the phone app's audio fixtures (format and gapless tests, phase 4).

    python3 scripts/app/gen_app_audio_fixtures.py [OUTDIR]     (default mobile/integration_test/assets/audio)

Pure standard library. Tools: flac, metaflac, lame, oggenc, opusenc, opusdec, ogg123 (brew install flac vorbis-tools
opus-tools lame) and macOS afconvert (AAC, ALAC). The sources are generated sine tones, nothing is sampled.

Writes the files and manifest.json (see README.md beside them). Lossless files are byte-identical on every run; lossy
files are deterministic for the same encoder versions (stream serial numbers are pinned), recorded in the manifest.
Every lossless file is decoded again and compared with the source, every lossy file is decoded with a reference decoder
and checked against the manifest's frame and level ranges, so a bad encoder fails the run.
"""
import hashlib, json, math, os, shutil, subprocess, sys, tempfile, wave

OUT = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else
                      os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "mobile",
                                   "integration_test", "assets", "audio"))
TMP = tempfile.mkdtemp(prefix="neupod_audio_")
FULL = {16: 32767, 24: 8388607}
# Most frames a decoder may add when it ignores the gapless header (encoder delay plus padding), per codec.
SLACK = {"mp3": 2304, "aac": 3072, "vorbis": 0, "opus": 960}
EXT = {"FLAC": "flac", "MP3": "mp3", "AAC": "m4a", "Ogg Vorbis": "ogg"}


def sine(rate, bits, freq, amp, n0, n):
    """Integer samples of amp * sin(2 pi freq i / rate) for sample indexes n0 .. n0+n-1 (phase kept exact by integer mod)."""
    full = FULL[bits]
    return [round(amp * full * math.sin(2 * math.pi * ((int(freq * 1000) * i) % (rate * 1000)) / (rate * 1000)))
            for i in range(n0, n0 + n)]


def make(rate, bits, ch, n, n0=0, freq=440.0):
    """Frames. Channel 0: amp 0.5 at freq; channel 1: amp 0.25 at freq * 1.5 (a fifth up), so a swap shows."""
    cols = [sine(rate, bits, freq * (1.5 ** c), 0.5 / (2 ** c), n0, n) for c in range(ch)]
    return [list(f) for f in zip(*cols)]


def pcm_bytes(frames, bits):
    w = bits // 8
    return b"".join(v.to_bytes(w, "little", signed=True) for f in frames for v in f)


def md5(frames, bits):
    return hashlib.md5(pcm_bytes(frames, bits)).hexdigest()


def write_wav(path, frames, rate, bits, ch):
    with wave.open(path, "wb") as w:
        w.setnchannels(ch); w.setsampwidth(bits // 8); w.setframerate(rate)
        w.writeframes(pcm_bytes(frames, bits))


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
    "version": 1,
    "pcm_md5_convention": (
        "MD5 of the decoded PCM: interleaved channels, little-endian signed integers, bits/8 bytes per sample "
        "(24-bit is 3 bytes, no padding), no header. This is FLAC's STREAMINFO convention and that of "
        "tests/assets/audio/*.md5 (whose files hold: md5 rate channels bits frames)."),
    "signal": ("Channel 0 is a sine of amplitude 0.5 full scale at the file's tone_hz; channel 1 is a sine of "
               "amplitude 0.25 at 1.5 x tone_hz. Sample i is round(A * full * sin(2 pi f i / rate)). In a "
               "gapless pair track B carries on from the sample index where A stops."),
    "lossy_notes": ("frames is the exact length of the source. frames_min..frames_max is what a decoder may return "
                    "(one that ignores the gapless header returns up to the encoder delay and padding more). "
                    "rms_db is the source's RMS in dB of full scale, rms_tolerance_db the allowed difference after "
                    "decoding. bits is the depth of the source the lossy file was made from."),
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


def lossy(name, kind, fmt, rate, ch, secs, freq=440.0, **kw):
    n = round(rate * secs)
    frames = make(rate, 16, ch, n, freq=freq)
    wav = os.path.join(TMP, name + ".wav")
    write_wav(wav, frames, rate, 16, ch)
    dest = os.path.join(OUT, name)
    encode(kind, wav, dest)
    info = check_lossy(name, kind, frames, decode(kind, dest), rate, ch)
    entry(name, fmt, rate, 16, ch, n, tone_hz=freq, **kw, **info)


def pair(name, kind, fmt, rate_a, rate_b, secs, freq):
    """Tracks A and B of one continuous tone. Same rate: sample-exact continuation; else continues in time."""
    bits, ch = 16, 2
    na, nb = round(rate_a * secs), round(rate_b * secs)
    A = make(rate_a, bits, ch, na, 0, freq)
    B = make(rate_b, bits, ch, nb, na if rate_a == rate_b else round(na / rate_a * rate_b), freq)
    parts = []
    for tag, fr, rate in (("a", A, rate_a), ("b", B, rate_b)):
        fname = "%s_%s.%s" % (name, tag, EXT[fmt])
        wav = os.path.join(TMP, fname + ".wav")
        write_wav(wav, fr, rate, bits, ch)
        dest = os.path.join(OUT, fname)
        encode(kind, wav, dest)
        if kind == "flac":
            assert decode(kind, dest)[0] == fr, fname
            info = dict(lossless=True, pcm_md5=md5(fr, bits))
        else:
            info = check_lossy(fname, kind, fr, decode(kind, dest), rate, ch)
        entry(fname, fmt, rate, bits, ch, len(fr), tone_hz=freq, gapless_pair=name, **info)
        parts.append(fname)
    gapless = rate_a == rate_b
    full = A + B
    MANIFEST["gapless_pairs"].append({
        "name": name, "format": fmt, "a": parts[0], "b": parts[1], "rate_a": rate_a, "rate_b": rate_b,
        "bits": bits, "channels": ch, "tone_hz": freq, "gapless": gapless,
        "join_frame": na, "total_frames": na + nb,
        "last_a": A[-1], "first_b": B[0],
        # Channel 0 step across the join in the source, and the largest step anywhere (16-bit units).
        # The sine is continuous, so the first is an ordinary step; None for the mismatched pair.
        "join_step_ch0": abs(B[0][0] - A[-1][0]) if gapless else None,
        "max_step_ch0": max(abs(full[i + 1][0] - full[i][0]) for i in range(len(full) - 1)) if gapless else None,
        "note": ("Same rate and format: A then B is one unbroken sine. Join the decoded outputs, take channel 0's step "
                 "from A's last frame to B's first and require it to stay within max_step_ch0 plus a codec "
                 "allowance (a gap shows as a jump to silence, a wrongly trimmed edge as a larger step)."
                 if gapless else
                 "Rates differ (44.1 kHz then 48 kHz): the output may be reopened, so a gap is allowed. Both "
                 "tracks must play, in order, to their ends.")})


def main():
    os.makedirs(OUT, exist_ok=True)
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
    pair("gapless_flac", "flac", "FLAC", 44100, 44100, 0.75, 441.0)
    pair("gapless_mp3", "mp3", "MP3", 44100, 44100, 0.75, 441.0)
    pair("gapless_aac", "aac", "AAC", 44100, 44100, 0.75, 441.0)
    pair("gapless_vorbis", "vorbis", "Ogg Vorbis", 44100, 44100, 0.75, 441.0)
    pair("mismatch_flac", "flac", "FLAC", 44100, 48000, 0.5, 441.0)
    MANIFEST["tools"] = {
        "flac": tool_version("flac", "--version"), "lame": tool_version("lame", "--version"),
        "oggenc": tool_version("oggenc", "--version"), "opusenc": tool_version("opusenc", "--version"),
        "afconvert": "macOS afconvert (system)"}
    with open(os.path.join(OUT, "manifest.json"), "w") as f:
        json.dump(MANIFEST, f, indent=1)
        f.write("\n")
    shutil.rmtree(TMP)


main()
