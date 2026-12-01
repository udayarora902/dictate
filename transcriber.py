"""Model process for Dictate.app. Kept separate so the app can stop it when idle and free all model memory.

Protocol on stdin, one JSON line per message. "load" and "begin" carry "protocol": PROTOCOL; a mismatch (an app
and transcriber from different builds), a malformed message or any crash gets {"error": ...} and the process
exits at once, so the app fails fast instead of waiting for its watchdog.
  {"type": "load", "model", "device"}                          (re)load the model; no reply
  {"type": "begin", "model", "device", "language", "hindi_script", "rate", "live"}   start a dictation
  {"type": "audio", "samples": N} followed by N float32 mono samples at the dictation's rate
  {"type": "end"}     -> replies {"pending": seconds still to transcribe}, then {"text": ...}
  {"type": "cancel"}  -> drops the dictation; no reply ({"cancelled": true} if live)
language: null (auto-detect English/Hindi), "en-IN", or a Whisper code. hindi_script: "latin" (Hinglish) or
"devanagari". While the user is still talking, finished phrases (cut at short pauses) are transcribed in the
background, so on "end" only the last phrase is left. With "live": true each of those phrases is also sent at
once as {"partial": ...} (only before "end"), and "text" then holds just what no partial carried.
"""
# Run by Dictate.app as `.venv/bin/python Dictate.app/Contents/Resources/transcriber.py` (the copy setup.sh
# bundles), with stdin/stdout as the protocol pipe and stderr going to ~/Library/Logs/Dictate.log.
# Threads: reader() parses stdin and queues audio; worker() runs on the main thread and does all model work.

import json
import logging
import os
import sys
import threading

import ctranslate2
import numpy as np
from faster_whisper import WhisperModel
from faster_whisper.vad import VadOptions, get_speech_timestamps

# Hinglish mode decodes Hindi as "English" after this romanized-Hindi context, so Whisper writes Hindi in
# English letters and keeps English words as they are. It transliterates rather than translates, and was more
# accurate than Devanagari output run through a transliterator (which also mangles English words: "मीटिंग" -> "miting").
# Keep it generic chat: a prompt containing the user's own words can get copied into the output.
HINGLISH = "Haan yaar, sab theek hai. Tum batao, kya chal raha hai? Main abhi kaam kar raha hoon, thodi der mein call karta hoon."

# English (India): the multilingual model with a little Indian office-English context. Measured on Indian-accent
# clips: "ay-sap" -> "ASAP" instead of "is up"/"ISAP", plus FYI/PFA/EOD/lakh/crore, with US English unchanged.
# Generic on purpose (shares no sentence with what users say), so nothing from it gets copied into the output.
INDIAN_ENGLISH = "Hi, please check and confirm ASAP. FYI, PFA the details, I'll share the rest by EOD. Thanks and regards."

PROTOCOL = 3  # must match protocolVersion in Dictate.swift
# Audio lengths below are in samples at Whisper's 16 kHz input rate.
SR = 16000
MIN_CHUNK = 4 * SR     # transcribe a phrase once at least 4 s are waiting and the speaker pauses...
PAUSE_MS = 250         # ...for at least this long. Measured: same words as whole-clip, ~1 s left on release.
MAX_CHUNK = 28 * SR    # no pause at all: cut anyway, inside Whisper's 30 s window
CHECK_EVERY = SR // 2  # look for a pause after every 0.5 s of new audio
# 6 of the 10 cores: as fast as 10 on a quiet Mac, and far less erratic when other apps are busy.
THREADS = int(os.environ.get("DICTATE_THREADS", min(6, os.cpu_count() or 4)))  # env override for tests
# Custom words (menu "Custom words..."): one name or term per line, # comments. Folded into the prompt so
# Whisper spells them right. Capped well under Whisper's ~224-token prompt, which also holds the context.
WORDS = os.path.expanduser("~/Library/Application Support/Dictate/words.txt")
MAX_WORDS, MAX_WORDS_CHARS = 40, 300
ctranslate2.set_log_level(logging.ERROR)  # drop the "experimental MPS backend" tip on every load; keep errors

# The real stdout is kept for protocol replies only; reply() writes to it under a lock (reader and worker both reply).
out = sys.stdout
sys.stdout = sys.stderr  # keep library chatter off the protocol pipe
out_lock = threading.Lock()


words_cache = (None, "")  # (mtime, "Names and terms: ...") so an unchanged file isn't re-read


def custom_words():
    """The prompt suffix from words.txt, or "" when there is no file or no terms."""
    global words_cache
    try:
        mtime = os.stat(WORDS).st_mtime
    except OSError:
        return ""
    if mtime != words_cache[0]:
        terms = []
        with open(WORDS, encoding="utf-8", errors="replace") as f:
            for line in f:
                term = line.split("#", 1)[0].strip()
                if term and term not in terms:
                    terms.append(term)
        text = ", ".join(terms[:MAX_WORDS])
        if len(text) > MAX_WORDS_CHARS:  # cut at a term boundary
            text = text[:MAX_WORDS_CHARS].rsplit(",", 1)[0]
        words_cache = (mtime, f"Names and terms: {text}." if text else "")
    return words_cache[1]


# One JSON object per line on the protocol pipe.
def reply(obj):
    with out_lock:
        out.write(json.dumps(obj) + "\n")
        out.flush()


# One push-to-talk session: the 16 kHz audio still waiting (`pending`) and the phrases transcribed so far (`texts`).
class Dictation:
    def __init__(self, req):
        self.req = req
        self.rate = float(req["rate"])
        self.words = custom_words()  # read on each begin, so edits apply to the next dictation
        self.pending = np.zeros(0, np.float32)  # 16 kHz audio not yet transcribed
        self.checked = 0       # len(pending) at the last pause check
        self.busy = 0          # samples in the chunk being transcribed right now
        self.texts = []
        self.live = bool(req.get("live"))  # send each phrase as a partial while the user talks
        self.sent = 0          # texts already sent as partials
        self.lang = None       # (language, prompt), decided on the first chunk and kept for the whole dictation
        self.ended = self.cancelled = False
        self.next_pos, self.last = 0.0, None  # streaming resampler state
        self.n_in = 0

    def add(self, x):
        """Resample a block from the mic rate to 16 kHz (linear, continuous across blocks) and queue it."""
        if self.rate == SR:
            y = x
        else:
            seq = x if self.last is None else np.concatenate(([self.last], x))
            base = self.n_in - (len(seq) - len(x))  # global index of seq[0]
            step = self.rate / SR
            end = self.n_in + len(x) - 1
            k = int(np.floor((end - self.next_pos) / step)) + 1 if end >= self.next_pos else 0
            pos = self.next_pos + step * np.arange(k)
            y = np.interp(pos - base, np.arange(len(seq)), seq).astype(np.float32)
            self.next_pos += step * k
            self.last = x[-1]
        self.n_in += len(x)
        self.pending = np.concatenate((self.pending, y))


# State shared by the reader thread and the worker, guarded by cv; notify() wakes the worker after each change.
cv = threading.Condition()
dictations = []          # oldest first; the worker handles dictations[0]
want, eof = None, False  # model the app asked for, stdin closed


def fatal(msg):
    """Tell the app and exit the whole process (not just this thread), closing the pipe so the app sees it now."""
    print(f"[transcriber] {msg}", flush=True)
    try:
        reply({"error": msg})
    finally:
        os._exit(1)


# Any exception in a thread ends the whole process with an {"error"} reply, so the app never waits on a dead thread.
def guarded(f):
    def run():
        try:
            f()
        except BaseException as e:
            fatal(f"{f.__name__} crashed: {e!r}")
    return run


@guarded
def reader():
    """Reads stdin continuously so the app's pipe writes never stall, even while a chunk is transcribing."""
    global want, eof
    stdin = sys.stdin.buffer
    while True:
        line = stdin.readline()
        if not line:
            break
        req = json.loads(line)
        kind = req.get("type")
        if kind not in ("load", "begin", "audio", "end", "cancel"):
            fatal(f"unknown message {line[:80]!r}")
        if kind in ("load", "begin") and req.get("protocol") != PROTOCOL:
            fatal(f"protocol mismatch: app sent {req.get('protocol')!r}, transcriber speaks {PROTOCOL}")
        # The raw samples follow the JSON line; they are read even if the dictation is cancelled, to stay in sync.
        if kind == "audio":
            n = req["samples"] * 4
            data = stdin.read(n)
            if len(data) < n:
                break
            x = np.frombuffer(data, np.float32)
        with cv:
            if kind in ("load", "begin"):
                want = (req["model"], req["device"])
            if kind == "begin":
                for d in dictations:  # the app only begins after ending or cancelling the previous one
                    if not d.ended:
                        d.cancelled = True
                dictations.append(Dictation(req))
            elif dictations and not dictations[-1].ended and not dictations[-1].cancelled:
                d = dictations[-1]
                if kind == "audio":
                    d.add(x)
                elif kind == "end":
                    d.ended = True
                    left = (len(d.pending) + d.busy) / SR
                    if model_key != want:
                        left += 30  # model still loading
                    reply({"pending": round(left, 2)})
                elif kind == "cancel":
                    d.cancelled = True
                    d.pending = np.zeros(0, np.float32)
                    if d.live:  # lets the app's partial reader stop; no partial can follow (see worker)
                        reply({"cancelled": True})
            elif kind == "end":  # nothing to end (e.g. begin was never received): answer anyway
                reply({"pending": 0})
                reply({"text": ""})
            cv.notify()
    with cv:
        eof = True
        cv.notify()


# Set only by the worker thread; model_key is the (name, device) currently loaded.
model, model_key = None, None


# Worker thread only. If the GPU ("mps") load fails, it logs that and falls back to CPU int8.
def load(key):
    global model, model_key
    name, device = key
    model = None  # free the old weights before loading new ones
    try:
        model = WhisperModel(name, device=device, cpu_threads=THREADS,
                             compute_type="int8" if device == "cpu" else "float16")
    except Exception as e:
        print(f"[transcriber] {device} failed ({e!r}), using cpu", flush=True)
        model = WhisperModel(name, device="cpu", cpu_threads=THREADS, compute_type="int8")
    model_key = key
    print(f"[transcriber] loaded {name} on {model.model.device}", flush=True)
    # Warm-up pass while the user is still talking, so the real request doesn't pay first-run costs.
    list(model.transcribe(np.zeros(SR, np.float32), language="en", beam_size=1)[0])


def language_for(d, audio):
    """Same rules as a whole-clip transcription; auto-detect runs once, on the first phrase."""
    language, prompt = d.req.get("language"), None
    if language == "en-IN":
        language, prompt = "en", INDIAN_ENGLISH
    elif language is None:  # auto-detect, but only between English and Hindi (Whisper sometimes labels Hindi as Urdu)
        if model.model.is_multilingual:
            probs = dict(model.detect_language(audio, vad_filter=True)[2])
            language = "en" if probs.get("en", 0) > probs.get("hi", 0) + probs.get("ur", 0) else "hi"
        else:
            language = "en"
        if language == "en":
            prompt = INDIAN_ENGLISH
    # Hinglish trick: Hindi is decoded as English after the romanized prompt, so it comes out in Latin letters.
    if language == "hi" and d.req.get("hindi_script") != "devanagari":
        language, prompt = "en", HINGLISH
    if d.words and language == "en":  # English, en-IN and Hinglish; Latin names would push Devanagari to Latin
        prompt = " ".join(p for p in (prompt, d.words) if p)
    return language, prompt


# Transcribe one phrase and append its text; language and prompt are decided on the first phrase and reused.
def transcribe(d, audio):
    if d.lang is None:
        d.lang = language_for(d, audio)
    language, prompt = d.lang
    # Like a whole-clip pass, give each phrase the text before it as context. With the fixed prompt alone, a
    # Hinglish phrase sometimes came out as the prompt itself ("Haan yaar, sab theek hai.") instead of the speech.
    context = " ".join(d.texts)[-200:]
    prompt = " ".join(p for p in (prompt, context) if p) or None
    # temperature=0: no re-decoding fallback. Repetitive speech ("no, no, no") otherwise triggers up to 6
    # retries per 30 s window (measured: 72 s -> 8.5 s for a 60 s clip, same text).
    segments, _ = model.transcribe(audio, language=language, initial_prompt=prompt, beam_size=1, temperature=0.0,
                                   vad_filter=True, without_timestamps=True)
    text = " ".join(s.text.strip() for s in segments).strip()
    if text:
        d.texts.append(text)


def find_cut(audio):
    """(cut, has_speech): where to cut (middle of the first pause after MIN_CHUNK), or None to keep waiting."""
    speech = get_speech_timestamps(audio, VadOptions(min_silence_duration_ms=PAUSE_MS, speech_pad_ms=0))
    if not speech:  # only silence so far: drop it, but keep the last second in case a word is starting
        return max(0, len(audio) - SR) or None, False
    # Gaps between speech segments (in samples) are the candidate cut points.
    pause = PAUSE_MS * SR // 1000
    gaps = [(a["end"], b["start"]) for a, b in zip(speech, speech[1:])]
    if len(audio) - speech[-1]["end"] >= pause:  # the speaker is pausing right now
        gaps.append((speech[-1]["end"], len(audio)))
    for start, stop in gaps:
        if start >= MIN_CHUNK:
            return (start + stop) // 2, True
    if len(audio) >= MAX_CHUNK:  # no usable pause: cut at the longest short gap, else hard at 28 s
        gaps = [g for g in gaps if g[0] > SR]
        return ((max(gaps, key=lambda g: g[1] - g[0])[0]) if gaps else MAX_CHUNK), True
    return None, False


# Worker loop, in priority order: load a newly requested model, finish an ended dictation, otherwise check the
# pending audio for a pause worth cutting at. The slow work (load, VAD, transcribe) runs outside the lock.
@guarded
def worker():
    while True:
        with cv:
            while True:
                if eof:
                    return
                if want is not None and want != model_key:
                    job = ("load", want)
                    break
                while dictations and dictations[0].cancelled:
                    dictations.pop(0)
                d = dictations[0] if dictations else None
                if d and d.ended:
                    job = ("final", d, d.pending)
                    d.pending = np.zeros(0, np.float32)
                    d.busy = len(job[2])
                    break
                if d and len(d.pending) >= MIN_CHUNK and len(d.pending) - d.checked >= CHECK_EVERY:
                    d.checked = len(d.pending)
                    job = ("check", d, d.pending)
                    break
                cv.wait()
        if job[0] == "load":
            load(job[1])
            continue
        d, audio = job[1], job[2]
        # Released: transcribe what's left (unless under 0.25 s) and reply with every text no partial carried.
        if job[0] == "final":
            if len(audio) >= SR // 4:
                transcribe(d, audio)
            reply({"text": " ".join(d.texts[d.sent:])})
            with cv:
                d.busy = 0
                if dictations and dictations[0] is d:
                    dictations.pop(0)
            continue
        cut, has_speech = find_cut(audio)  # VAD on at most ~30 s of audio: 15-40 ms
        if not cut:
            continue
        with cv:  # pending only grows at the end (or is emptied by cancel), so its first `cut` samples are `audio[:cut]`
            d.pending = d.pending[cut:]
            d.checked = 0
            d.busy = cut if has_speech else 0
        # Audio with no speech is dropped without transcribing.
        if has_speech and not d.cancelled:
            transcribe(d, audio[:cut])
        with cv:
            d.busy = 0
            # Under cv, so it lands before the "pending" reply to "end" or not at all ("text" then carries it).
            if d.live and not d.ended and not d.cancelled and len(d.texts) > d.sent:
                reply({"partial": " ".join(d.texts[d.sent:])})
                d.sent = len(d.texts)


# Idle exit: the app closes stdin after its keep-in-memory timeout; the reader sets eof, the worker returns,
# and the process exits, giving all model memory back to the system.
threading.Thread(target=reader, daemon=True).start()
worker()
