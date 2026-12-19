"""Objective checks of a processed microphone signal (used by tools/mic-lab.ps1).

All outputs are compared with the raw test signal on the same frames: speech frames are found on the raw signal
(so every variant is judged on identical ground), pauses are the room-noise stretches the test signal was built with.

Metrics (per output file):
  NQ/NOI/COL/DIS  NISQA (TU Berlin, 1..5) on the speech stretch: overall, noisiness, colouration (hollow / metallic /
           boomy), discontinuity, all at the same level (-26 dBFS, it marks louder files down). Matched the listener's
           ear here better than DNSMOS, so it comes first
  SIG/BAK/OVRL  DNSMOS P.835 (Microsoft's DNS Challenge model, 1..5) on the speech stretch: voice, background, overall
  P808     DNSMOS P.808 overall MOS, a second model as a cross-check (if model_v8.onnx and librosa are there)
  speech   active speech level, dBFS (mean RMS of 50 ms frames the raw signal marks as speech); target about -20
  peak     highest sample, dBFS; above -1 means clipping after a lossy codec
  pause    median level in the pauses, dBFS; -90 and below = digital silence, which sounds like the line drops out
  pjit     std of the pause level, dB; high = the noise floor pumps or the gate chatters
  hum      loudest room tone (found in the raw pauses: hum, fans) left in the pauses, dB below the speech
  humsp    the same under the voice (speech frames only): a drone heard while talking
  dry      level drop 100 ms after a word ends, dB; low = the room rings on, the "talking into a bucket" sound
  warble   std of the per-band gain in speech (1-8 kHz) minus the broadband gain, dB; noise suppression that
           flickers per band makes the voice itself metallic
  onset    level of the first 60 ms of each word against the raw signal, dB; strongly negative = cut word starts
  color    how much the chain colours the voice: RMS dB difference of the speech spectrum (1/3 octaves, 100 Hz..8 kHz)
           from the raw voice; a "smile" EQ (boomy lows, scooped mids, bright highs) reads as hollow and metallic
  tilt     speech spectrum, dB relative to 500-2000 Hz: <250 / 250-500 / 2-5k / 5-10k
"""
import sys, json, wave
import numpy as np

SR = 48000


def load(path):
    w = wave.open(path)
    ch, sw, n = w.getnchannels(), w.getsampwidth(), w.getnframes()
    raw = w.readframes(n)
    if sw == 2:
        a = np.frombuffer(raw, dtype=np.int16).astype(np.float64) / 32768
    elif sw == 4:
        a = np.frombuffer(raw, dtype=np.int32).astype(np.float64) / 2 ** 31
    else:
        raise SystemExit(f'{path}: {sw * 8}-bit not supported')
    return a.reshape(-1, ch)[:, 0]


def load_any(path):
    """WAV written by Benchmark.exe can be 32-bit float: read it through the header."""
    with open(path, 'rb') as f:
        b = f.read()
    fmt = b.find(b'fmt ')
    tag = int.from_bytes(b[fmt + 8:fmt + 10], 'little')
    if tag in (3, 0xFFFE) and int.from_bytes(b[fmt + 22:fmt + 24], 'little') == 32:
        ch = int.from_bytes(b[fmt + 10:fmt + 12], 'little')
        d = b.find(b'data')
        n = int.from_bytes(b[d + 4:d + 8], 'little')
        a = np.frombuffer(b[d + 8:d + 8 + n], dtype=np.float32).astype(np.float64)
        return a.reshape(-1, ch)[:, 0]
    return load(path)


def frames(x, n, hop):
    k = 1 + max(0, (len(x) - n) // hop)
    idx = np.arange(n)[None, :] + hop * np.arange(k)[:, None]
    return x[idx]


def db(v):
    return 10 * np.log10(np.maximum(v, 1e-12))


def align(raw, out):
    """Delay of out against raw (plugins add latency), by cross-correlation of the envelopes."""
    e1 = np.abs(raw[: SR * 10]); e2 = np.abs(out[: SR * 10])
    best, lag = -1, 0
    for d in range(0, 4800, 8):
        c = np.dot(e1[: len(e1) - d], e2[d:])
        if c > best:
            best, lag = c, d
    return out[lag:], lag


def stft_db(x, n=1024, hop=256):
    f = frames(x, n, hop) * np.hanning(n)
    return 20 * np.log10(np.abs(np.fft.rfft(f, axis=1)) + 1e-9)


def band_of(n):
    return np.fft.rfftfreq(n, 1 / SR)


THIRDS = [100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000]
HUM = []           # tonal peaks of the raw room noise, found once in main()
HN = 2 ** 18       # 5.5 s FFT: 0.18 Hz resolution, enough to see 127.5 vs 129 Hz


def long_spec(x):
    S = [20 * np.log10(np.abs(np.fft.rfft(x[s:s + HN] * np.hanning(HN))) + 1e-9) for s in range(0, len(x) - HN + 1, HN // 2)]
    return np.mean(S, axis=0) if S else None


def prominence(x, hz):
    """How far a tone stands above the noise within +-15 Hz, dB."""
    d = long_spec(x); res = SR / HN; i = int(round(hz / res)); k = int(15 / res)
    return d[i - 2:i + 3].max() - np.median(d[i - k:i + k])


def tone_db(x, hz):
    """Power of a tone in x, dB re full-scale mean square (summed over its few FFT bins)."""
    w = np.hanning(HN); res = SR / HN; i = int(round(hz / res)); acc = []
    for s in range(0, len(x) - HN + 1, HN // 2):
        X = np.abs(np.fft.rfft(x[s:s + HN] * w)) ** 2
        acc.append(X[i - 4:i + 5].sum() * 2 / (np.sum(w ** 2) * HN))
    return db(np.mean(acc)) if acc else float('nan')


def find_hum(x, top=6):
    d = long_spec(x); res = SR / HN; f = np.arange(len(d)) * res; k = int(15 / res)
    from numpy.lib.stride_tricks import sliding_window_view as sw
    med = np.median(sw(np.pad(d, (k, k), mode='edge'), 2 * k + 1), axis=1)
    p = d - med
    cand = [i for i in np.where((f > 40) & (f < 1500) & (p > 12))[0] if d[i] == d[max(0, i - 15):i + 16].max()]
    cand.sort(key=lambda i: -p[i])
    out = []
    for i in cand:
        if all(abs(f[i] - o) > 3 for o in out):
            out.append(round(float(f[i]), 2))
        if len(out) == top:
            break
    return out


def analyse(raw, out, pauses):
    out, lag = align(raw, out)
    m = min(len(raw), len(out)); raw, out = raw[:m], out[:m]
    hop = SR // 20                                   # 50 ms
    rf, of = frames(raw, hop, hop), frames(out, hop, hop)
    rl, ol = db((rf ** 2).mean(1)), db((of ** 2).mean(1))
    t = np.arange(len(rl)) * 0.05
    in_pause = np.zeros(len(rl), bool)
    for a, b in pauses:
        in_pause |= (t >= a) & (t + 0.05 <= b)
    floor = np.median(rl[in_pause]) if in_pause.any() else np.percentile(rl, 10)
    speech = (~in_pause) & (rl > floor + 15)
    r = {'lag_ms': round(lag / SR * 1000, 1)}
    r['speech'] = db(np.mean(10 ** (ol[speech] / 10)))
    r['peak'] = 20 * np.log10(np.max(np.abs(out)) + 1e-12)
    r['pause'] = np.median(ol[in_pause])
    r['pjit'] = np.std(ol[in_pause])

    # pauses: the loudest room tone left there, dB below the speech level
    pz = np.concatenate([out[int(a * SR):int(b * SR)] for a, b in pauses])
    r['hum'] = max(tone_db(pz, hz) for hz in HUM) - r['speech'] if HUM else float('nan')
    # the same room tones under the voice (speech frames glued together): what is heard as a drone while talking
    sz = np.concatenate([out[i * hop:(i + 1) * hop] for i in np.where(speech)[0]])
    r['humsp'] = max(tone_db(sz, hz) for hz in HUM) - r['speech'] if HUM and len(sz) > HN else float('nan')
    # dryness: median drop of the level 100 ms after a word ends; low = the room rings on ("talking into a bucket")
    ends = [i for i in range(1, len(speech) - 3) if speech[i - 1] and not speech[i:i + 3].any()]
    r['dry'] = float(np.median([ol[i - 1] - ol[i + 1] for i in ends])) if ends else float('nan')

    # speech: per-band gain flicker (after removing the broadband gain of compressor / limiter)
    Rs, Os = stft_db(raw), stft_db(out)
    k = min(len(Rs), len(Os)); Rs, Os = Rs[:k], Os[:k]
    fr = band_of(1024)
    tc = (np.arange(k) * 256 + 512) / SR                     # STFT frame centres -> 50 ms speech mask
    act = speech[np.minimum((tc / 0.05).astype(int), len(speech) - 1)]
    if act.sum() > 20:
        bands = [(1000, 1600), (1600, 2500), (2500, 4000), (4000, 6300), (6300, 8000)]
        G = np.stack([(Os[:, (fr >= a) & (fr < b)] - Rs[:, (fr >= a) & (fr < b)]).mean(1) for a, b in bands], 1)[act]
        wide = (Os[:, (fr >= 300) & (fr < 8000)] - Rs[:, (fr >= 300) & (fr < 8000)]).mean(1)[act]
        r['warble'] = float(np.mean(np.std(G - wide[:, None], axis=0)))
    else:
        r['warble'] = float('nan')

    # word starts
    on = np.where(speech[1:] & ~speech[:-1])[0] + 1
    d = []
    for i in on:
        if i + 6 < len(rl):
            d.append((ol[i] - ol[i + 2:i + 6].mean()) - (rl[i] - rl[i + 2:i + 6].mean()))
    r['onset'] = float(np.mean(d)) if d else float('nan')

    # spectrum of speech
    ls = np.mean(10 ** (Os[act] / 10), axis=0) if act.sum() else np.ones_like(fr)
    def band(a, b):
        return db(ls[(fr >= a) & (fr < b)].mean())
    mid = band(500, 2000)
    # colouring: RMS difference of the speech spectrum (1/3 octaves 100 Hz..8 kHz, level-matched) from the raw voice
    def ltas(x):
        seg = np.concatenate([x[i * hop:(i + 1) * hop] for i in np.where(speech)[0] if (i + 1) * hop <= len(x)])
        n = 8192; P = np.mean([np.abs(np.fft.rfft(seg[s:s + n] * np.hanning(n))) ** 2 for s in range(0, len(seg) - n, n // 2)], 0)
        ff = np.fft.rfftfreq(n, 1 / SR)
        v = np.array([10 * np.log10(P[(ff >= c / 2 ** (1 / 6)) & (ff < c * 2 ** (1 / 6))].sum() + 1e-20) for c in THIRDS])
        return v - v.mean()
    dv = ltas(out) - ltas(raw)
    r['color'] = float(np.sqrt(np.mean((dv - dv.mean()) ** 2)))
    r['tilt'] = '/'.join(f'{band(a, b) - mid:+.0f}' for a, b in ((60, 250), (250, 500), (2000, 5000), (5000, 10000)))
    # DNSMOS on the speech stretch only (its word gaps still carry the noise): on the room-only stretches
    # its "signal" score means nothing and dragged every variant down to the same ~3.2
    a, b = pauses[0][1] + 0.2, pauses[1][0] - 0.2
    r.update(dnsmos(out[int(a * SR):int(b * SR)]))
    return r


# DNSMOS P.835 (Microsoft DNS Challenge): a network trained on listener ratings of noise-suppressed speech.
# SIG = speech itself (distortion, "metal"), BAK = background, OVRL = overall; 1..5, higher is better.
# Model: DNSMOS/sig_bak_ovr.onnx from github.com/microsoft/DNS-Challenge, in <lab>\dnsmos (mic-lab.ps1 fetches it).
_sess = None
_p808 = None       # model_v8.onnx next to it, if present (needs librosa for its mel input): DNSMOS P.808 overall MOS
MODEL = None       # path of sig_bak_ovr.onnx, from the spec


def _to16k(x):
    """48 kHz -> 16 kHz: windowed-sinc low-pass at 7.2 kHz, then every third sample."""
    n = np.arange(-96, 97)
    h = np.sinc(2 * 7200 / SR * n) * np.hamming(len(n)); h /= h.sum()
    return np.convolve(x, h, mode='same')[::3]


def dnsmos(x):
    global _sess
    if _sess is None:
        import os, onnxruntime as ort
        p808 = os.path.join(os.path.dirname(MODEL), 'model_v8.onnx')
        if os.path.exists(p808):
            global _p808
            _p808 = ort.InferenceSession(p808, providers=['CPUExecutionProvider'])
        _sess = ort.InferenceSession(MODEL,
                                     providers=['CPUExecutionProvider'])
    a = _to16k(x)
    a = a * (10 ** (-26 / 20) / max(np.sqrt(np.mean(a ** 2)), 1e-9))   # same loudness for every variant
    L = int(9.01 * 16000)
    while len(a) < L:
        a = np.append(a, a)
    s, p = [], []
    for i in range(int(np.floor(len(a) / 16000) - 9.01) + 1):
        seg = a[i * 16000:i * 16000 + L]
        if len(seg) == L:
            s.append(_sess.run(None, {'input_1': seg.astype('float32')[None, :]})[0][0])
            if _p808 is not None:
                import librosa
                m = librosa.feature.melspectrogram(y=seg[:-160], sr=16000, n_fft=321, hop_length=160, n_mels=120)
                m = ((librosa.power_to_db(m, ref=np.max) + 40) / 40).T
                p.append(_p808.run(None, {'input_1': m.astype('float32')[None]})[0][0][0])
    sig, bak, ovr = np.mean(s, axis=0)
    return {'SIG': np.poly1d([-0.08397278, 1.22083953, 0.0052439])(sig),
            'BAK': np.poly1d([-0.13166888, 1.60915514, -0.39604546])(bak),
            'OVRL': np.poly1d([-0.06766283, 1.11546468, 0.04602535])(ovr),
            'P808': float(np.mean(p)) if p else float('nan')}


def nisqa(stretches, nd):
    """NISQA (github.com/gabrielmittag/NISQA, TU Berlin): MOS plus noisiness, discontinuity, colouration (hollow,
    tinny, metallic, boomy), loudness, 1..5. Rates all stretches in one go; needs torch, pandas, librosa."""
    import os, tempfile, contextlib, io
    sys.path.insert(0, nd)
    from nisqa.NISQA_model import nisqaModel
    tmp = tempfile.mkdtemp(prefix='miclab-nisqa-')
    names = {}
    for i, (n, x) in enumerate(stretches.items()):
        f = os.path.join(tmp, f'{i:02d}.wav'); names[f'{i:02d}.wav'] = n
        # NISQA marks louder files down (it was trained on calibrated levels): active speech to -26 dBFS for all
        fl = frames(x, SR // 20, SR // 20); e = (fl ** 2).mean(1); act = e > e.max() * 10 ** (-30 / 10)
        x = x * 10 ** (-26 / 20) / np.sqrt(e[act].mean() + 1e-20)
        w = wave.open(f, 'wb'); w.setnchannels(1); w.setsampwidth(2); w.setframerate(SR)
        w.writeframes(np.clip(np.round(x * 32767), -32768, 32767).astype(np.int16).tobytes()); w.close()
    args = {'mode': 'predict_dir', 'pretrained_model': os.path.join(nd, 'weights', 'nisqa.tar'), 'data_dir': tmp,
            'output_dir': None, 'num_workers': 0, 'bs': 1, 'ms_channel': None, 'tr_bs_val': 1, 'tr_num_workers': 0,
            'deg': None, 'csv_file': None, 'csv_deg': None}
    cwd = os.getcwd(); os.chdir(nd)
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            df = nisqaModel(args).predict()
    finally:
        os.chdir(cwd)
        for f in names: os.remove(os.path.join(tmp, f))
        os.rmdir(tmp)
    return {names[r['deg']]: {'NQ': r['mos_pred'], 'NOI': r['noi_pred'], 'COL': r['col_pred'], 'DIS': r['dis_pred']}
            for _, r in df.iterrows()}


def main():
    arg = sys.argv[1]                         # JSON or @file: {"raw", "pauses": [[a,b],..], "outputs": {name: path}, "dnsmos": model}
    spec = json.load(open(arg[1:], encoding='utf-8-sig')) if arg.startswith('@') else json.loads(arg)
    global MODEL
    MODEL = spec['dnsmos']
    raw = load_any(spec['raw'])
    pz = np.concatenate([raw[int(a * SR):int(b * SR)] for a, b in spec['pauses']])
    HUM.extend(find_hum(pz))
    print('room tones (Hz): ' + ', '.join(f'{h:g} (+{prominence(pz, h):.0f} dB)' for h in HUM))
    rows = []
    a, b = spec['pauses'][0][1] + 0.2, spec['pauses'][1][0] - 0.2
    stretches = {}
    for name, path in spec['outputs'].items():
        out = load_any(path)
        r = analyse(raw, out, spec['pauses'])
        rows.append((name, r))
        stretches[name] = align(raw, out)[0][int(a * SR):int(b * SR)]
    nd = spec.get('nisqa')
    if nd:
        q = nisqa(stretches, nd)
        for n, r in rows:
            r.update(q[n])
    cols = [(c, '{:4.2f}') for c in ('NQ', 'NOI', 'COL', 'DIS') if 'NQ' in rows[0][1]] + [('SIG', '{:4.2f}'), ('BAK', '{:4.2f}'), ('OVRL', '{:4.2f}'), ('P808', '{:4.2f}'),
            ('speech', '{:6.1f}'), ('peak', '{:5.1f}'), ('pause', '{:6.1f}'), ('pjit', '{:4.1f}'), ('hum', '{:5.0f}'), ('humsp', '{:5.0f}'), ('dry', '{:4.1f}'),
            ('warble', '{:6.2f}'), ('color', '{:5.1f}'), ('onset', '{:5.1f}'), ('tilt', '{:>15}')]
    w = max(len(n) for n, _ in rows)
    print(' ' * w + ' ' + ' '.join(f'{c:>{len(fmt.format(0) if c != "tilt" else "x" * 15)}}' for c, fmt in cols))
    for n, r in rows:
        print(f'{n:<{w}} ' + ' '.join(fmt.format(r[c]) for c, fmt in cols))


if __name__ == '__main__':
    main()
