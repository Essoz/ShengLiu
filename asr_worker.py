#!/usr/bin/env python3
"""Offline-only Qwen ASR worker. stdin/stdout JSONL; audio lives only in RAM.

Inference is single-threaded; a bounded reader queue keeps microphone capture
independent. Thinking pauses flush words without closing the acoustic context.
Language changes stay in the same acoustic window, bounded at 24 seconds.
"""
import argparse
import base64
import contextlib
import ctypes
import json
import os
import queue
import re
import sys
import threading
import time
from collections import deque
from pathlib import Path

# The optional text model has an isolated dependency directory in the bundle.
# Exact MLX/numpy versions match the ASR runtime.
polish_packages = Path(__file__).parent / 'PolishPackages'
if polish_packages.is_dir():
    sys.path.append(str(polish_packages))

os.environ['HF_HUB_OFFLINE'] = '1'
os.environ['TRANSFORMERS_OFFLINE'] = '1'
os.environ['HF_HUB_DISABLE_TELEMETRY'] = '1'
os.environ['DO_NOT_TRACK'] = '1'

# Short hesitations belong to the same utterance. Resetting the acoustic
# context after a 160-450 ms gap made the decoder punctuate incomplete phrases.
ENDPOINT_SILENCE_SECONDS = 1.2


def emit(**event):
    print(json.dumps(event, ensure_ascii=False), flush=True)


def footprint():
    # rusage_info_v4 begins with a 16-byte UUID followed by 35 uint64 fields.
    raw = ctypes.create_string_buffer(512)
    lib = ctypes.CDLL('/usr/lib/libproc.dylib')
    if lib.proc_pid_rusage(os.getpid(), 4, ctypes.byref(raw)) == 0:
        values = ctypes.cast(ctypes.byref(raw, 16), ctypes.POINTER(ctypes.c_uint64))
        return int(values[7]), int(values[28])
    return 0, 0


def join_text(prefix, suffix):
    if not prefix: return suffix
    if not suffix: return prefix
    space = prefix[-1].isascii() and suffix[0].isascii() and not prefix[-1].isspace() and suffix[0].isalnum()
    return prefix + (' ' if space else '') + suffix


class Spellings:
    """Correct complete recognized forms of opted-in names; never prompt the model."""
    # Exact, reported near-misses only. Do not fuzzy-match arbitrary speech.
    mishearings = {'adaptguard': ('a depth guard',)}

    def __init__(self, setting=''):
        self.names = {}
        for name in setting.split():
            if not re.fullmatch(r'[A-Za-z][A-Za-z0-9_+#.\-]{0,63}', name):
                continue
            spaced = re.sub(r'([A-Z])([A-Z][a-z])', r'\1 \2', name)
            spaced = re.sub(r'([a-z0-9])([A-Z])', r'\1 \2', spaced)
            for alias in (name, spaced, *self.mishearings.get(name.lower(), ())):
                self.names.setdefault(alias.lower(), name)
        aliases = sorted(self.names, key=len, reverse=True)
        self.full = re.compile('(?:' + '|'.join(map(re.escape, aliases)) + r')(?![A-Za-z0-9_])',
                               re.ASCII | re.IGNORECASE) if aliases else None
        self.partial = {a[:n] for a in aliases for n in range(1, len(a) + 1)}
        self.longest = max(map(len, aliases), default=0)

    def render(self, text, final):
        if not self.full: return text
        pieces, cursor = [], 0
        for start in re.finditer(r'(?<![A-Za-z0-9_])[A-Za-z]', text):
            i = start.start()
            if i < cursor: continue
            # A committed "adapt " cannot later be rewritten to "AdaptGuard".
            # Only hold a possible name suffix; release it at a boundary or endpoint.
            if not final and len(text) - i <= self.longest and text[i:].lower() in self.partial:
                return ''.join(pieces) + text[cursor:i]
            match = self.full.match(text, i)
            if match:
                pieces.extend((text[cursor:i], self.names[match.group().lower()]))
                cursor = match.end()
        return ''.join(pieces) + text[cursor:]


class FixedPrefix:
    """Only expose text that the next decode is forced to retain.

    Raw tokenizer offsets include the ASR language/header tokens. A word or a
    UTF-8 character may span multiple tokens, so back off to a readable boundary.
    The rollback budget can shrink on a short decode; it must never reach back
    into a prefix already sent to an application that cannot retract text.
    """
    def __init__(self, tail_tokens=12):
        self.tail_tokens = tail_tokens
        self.count = 0
        self.text = ''

    def rollback(self, raw_ids):
        return min(self.tail_tokens, max(0, len(raw_ids) - self.count))

    def observe(self, raw_ids, full_text, decode, parse, *, flush=False):
        end = max(self.count, len(raw_ids) - (0 if flush else self.tail_tokens))
        while end > self.count:
            raw = decode(raw_ids[:end])
            candidate = parse(raw)
            suffix = full_text[len(candidate):]
            split_word = candidate and suffix and candidate[-1].isascii() and candidate[-1].isalnum() and suffix[0].isascii() and suffix[0].isalnum()
            if candidate and '\ufffd' not in raw and candidate.startswith(self.text) and full_text.startswith(candidate) and not split_word:
                self.count = end; self.text = candidate
                break
            end -= 1
        return self.text

    def verify_final(self, text):
        if not text.startswith(self.text):
            raise RuntimeError('Streaming decoder revised its fixed prefix')
        return text


class StreamingDecoder:
    """Adapter for the bundled mlx-qwen3-asr 0.4.3 prefix-rollback decoder.

    Its convenience stable_text field splits on whitespace, which is unsuitable
    for mixed Chinese/English. Use exact raw-token prefixes instead, and pin the
    rollback floor. These state fields are covered by the pinned-runtime replay.
    """
    def __init__(self, session, context, language):
        from mlx_qwen3_asr.tokenizer import parse_asr_output
        self.session = session
        self.auto = not language
        self.parse = lambda raw: (parse_asr_output(raw, user_language=language)[1]
                                  if language or '<asr_text>' in raw else '')
        self.probe_failed = False
        # Stream owns a hard 24-second window. This slightly larger SDK limit
        # prevents its implicit rollover; Stream finalizes every byte explicitly.
        self.state = session.init_streaming(context=context, language=language,
            chunk_size_sec=1.2, max_context_sec=25.2, unfixed_chunk_num=2,
            unfixed_token_num=12, finalization_mode='accuracy')
        self.fixed = FixedPrefix()
        self.preview = ''
        self.stable = ''
        self.revisable = False
        self.revision_language = None

    @property
    def pending_samples(self):
        return len(self.state.buffer)

    def trim_pending(self, count):
        if count < 0 or count > self.pending_samples:
            raise RuntimeError('Cannot roll back already encoded audio')
        if count: self.state.buffer = self.state.buffer[:-count]

    def rollback(self):
        raw = self.state._window_raw_ids
        if self.revisable:
            # Preserve only a Chinese language tag once Mandarin is established.
            # All transcript words remain free to change within this window.
            if self.auto:
                header = self.session.tokenizer.decode(raw).partition('<asr_text>')[0]
                if header.strip() == 'language Chinese':
                    self.revision_language = 'Chinese'
            prefix = ('language Chinese<asr_text>' if self.revision_language else '')
            self.state._window_raw_ids = self.session.tokenizer.encode(prefix)
            return 0
        # In auto mode lock only tokens behind actual confirmed words. A language
        # tag on its own must not condition the rest of the recording.
        return max(0, len(raw) - self.fixed.count) if self.auto else self.fixed.rollback(raw)

    def reconsider_english_header(self, samples):
        # A Chinese window can already transcribe embedded English. Only an
        # immutable English header needs attention when Mandarin resumes.
        if self.probe_failed or not self.auto: return
        if not self.revisable and not self.fixed.count: return
        tok = self.session.tokenizer
        raw = self.state._window_raw_ids
        prefix = tok.decode(raw if self.revisable else raw[:self.fixed.count])
        header, marker, words = prefix.partition('<asr_text>')
        if not marker or header.strip() != 'language English': return
        try:
            result = self.session.transcribe(samples, language=None, context='', max_new_tokens=16)
        except (ValueError, RuntimeError):
            self.probe_failed = True
            return
        if result.language != 'Chinese' or len(re.findall(r'[\u3400-\u9fff]', result.text)) < 2:
            return
        if self.revisable:
            self.revision_language = 'Chinese'
            return
        # Change only the private language tag. The next regular decode hears
        # both sides of the switch and may revise all not-yet-committed text.
        updated = tok.encode('language Chinese<asr_text>' + words)
        if self.parse(tok.decode(updated)) == self.fixed.text:
            self.state._window_raw_ids = updated
            self.fixed.count = len(updated)

    def feed(self, samples):
        before = self.state.chunk_id
        offset = 0
        while offset < len(samples):
            # At most one decode per call, so the fixed-token floor is refreshed
            # even when inference caused several microphone chunks to queue up.
            space = self.state.chunk_size_samples - len(self.state.buffer)
            end = min(len(samples), offset + space)
            if end - offset == space:
                self.state.unfixed_token_num = self.rollback()
            self.session.feed_audio(samples[offset:end], self.state)
            offset = end
            self.preview = self.state.window_text
            if not self.revisable and self.state._window_chunk_id >= self.state.unfixed_chunk_num:
                self.stable = self.fixed.observe(self.state._window_raw_ids, self.preview,
                                                 self.session.tokenizer.decode, self.parse)
        return self.state.chunk_id != before

    def finish(self):
        if self.pending_samples:
            self.state.unfixed_token_num = self.rollback()
        self.session.finish_streaming(self.state)
        self.preview = self.fixed.verify_final(self.state.window_text)
        self.stable = self.preview
        return self.preview

    def finish_boundary(self):
        # A technical window boundary alone is not evidence for a full stop.
        # Preserve punctuation already supported by the preceding decode.
        before = self.preview
        full = self.finish()
        if (full.endswith(('.', '。')) and not before.endswith(('.', '。')) and
                not re.search(r'(?:[A-Za-z]\.){2,}$|\.{2,}$', full) and full[:-1].startswith(self.fixed.text)):
            self.preview = self.stable = full[:-1]

    def pause(self):
        # Flush pending audio, not the utterance. The SDK leaves its audio window
        # alive after finish_streaming(), so later words can clarify punctuation.
        full = self.finish()
        body = re.sub(r'[.!?,;:…。，、！？；：]+[”’」』）)\]"\']*\s*$', '', full)
        if self.revisable:
            self.preview = body
            self.stable = ''
            return
        if not body.startswith(self.fixed.text): body = full
        raw = self.state._window_raw_ids
        self.stable = self.fixed.observe(raw, body, self.session.tokenizer.decode, self.parse, flush=True)
        pinned = list(raw[:self.fixed.count])
        if self.stable != body:
            # Some tokens contain both the last word and punctuation. Preserve the
            # already pinned IDs and encode only the missing suffix, then round-trip
            # before exposing it. Never lock a language tag in lieu of a word.
            head = self.session.tokenizer.decode(pinned)
            if not self.auto or '<asr_text>' in head:
                trial = pinned + self.session.tokenizer.encode(body[len(self.stable):])
            else:
                header, marker, _ = self.session.tokenizer.decode(raw).partition('<asr_text>')
                trial = self.session.tokenizer.encode(header + marker + body) if marker else []
            if trial and body and self.parse(self.session.tokenizer.decode(trial)) == body:
                pinned = trial
                self.fixed.count = len(pinned); self.fixed.text = self.stable = body
        self.preview = body
        # Keep the full SDK window_text for an actual Stop with no more audio,
        # but don't feed an inferred sentence ending back as an immutable prefix.
        self.state._window_raw_ids = pinned
        if self.fixed.count:
            # A short first phrase can pause during SDK warmup. Once its words
            # have been delivered, the next decode must honor that prefix too.
            self.state.unfixed_chunk_num = min(self.state.unfixed_chunk_num, self.state._window_chunk_id)


class VoiceActivity:
    """20 ms WebRTC frames, independent of microphone/JSON chunk boundaries.

    An energy threshold mistakes a fan or microphone noise for speech forever.
    Debounce the detector's short startup transients, while Stream retains
    300 ms of pre-roll so the beginning of a real word is still decoded.
    """
    def __init__(self, vad=None):
        if vad is None:
            import webrtcvad
            vad = webrtcvad.Vad(1)
        self.vad = vad
        self.pending = b''
        self.samples = 0
        self.processed = 0
        self.last_voice = 0
        self.recent = deque(maxlen=10)
        self.frames = deque(maxlen=3000)  # one minute; more than two bounded ASR windows

    def feed(self, data):
        before = self.samples
        self.samples += len(data) // 2
        self.pending += data
        while len(self.pending) >= 640:
            frame, self.pending = self.pending[:640], self.pending[640:]
            self.processed += 320
            speaking = self.vad.is_speech(frame, 16000)
            self.frames.append((self.processed, speaking))
            self.recent.append(speaking)
            if speaking and sum(self.recent) >= 8:
                self.last_voice = self.processed
        return self.last_voice > before

    def quiet_boundary(self, start, end):
        """Latest safe VAD gap in unencoded audio, in absolute sample offsets."""
        quiet_start = None
        boundary = None
        for frame_end, speaking in self.frames:
            frame_start = frame_end - 320
            if frame_start < start: continue
            if frame_end > end: break
            if speaking:
                quiet_start = None
            else:
                if quiet_start is None: quiet_start = frame_start
                if frame_end - quiet_start >= 2560: boundary = frame_end
        return boundary

    def trailing_quiet(self):
        start = self.processed
        for end, speaking in reversed(self.frames):
            if speaking or end != start: break
            start -= 320
        return start, self.processed


class Stream:
    def __init__(self, session, np, mx, decoder_factory=StreamingDecoder, activity_factory=VoiceActivity):
        self.session, self.np, self.mx = session, np, mx
        self.decoder_factory = decoder_factory
        self.activity_factory = activity_factory
        self.active = False
        self.recording = ''
        self.spellings = Spellings()
        self.language = None
        self.polisher = None
        self.writing = False
        self.terms = ''
        self.reset()

    def reset(self):
        self.activity = self.activity_factory()
        self.parts = []
        self.length = 0
        self.last_voice = 0
        self.fed = 0
        self.completed = ''
        self.decoder = None
        self.soft_paused = False
        self.preroll = self.np.zeros(0, dtype=self.np.float32)

    def start(self, event):
        self.reset(); self.active = True
        self.recording = event['id']
        self.spellings = Spellings(str(event.get('spellings', ''))[:1000])
        self.language = event.get('language') or None
        self.writing = bool(event.get('writing', False))
        self.can_revise = bool(event.get('can_revise', False))
        self.terms = str(event.get('spellings', ''))[:1000]
        if self.writing and self.polisher is None:
            from sentence_polisher import SentencePolisher
            self.polisher = SentencePolisher(Path(__file__).parent / 'Models/qwen-polish-0.6b-4bit')
        emit(type='started', id=self.recording)

    def feed(self, data):
        if not self.active: return
        audio = self.np.frombuffer(data, dtype='<i2').astype(self.np.float32) / 32768
        if not len(audio): return
        voice = self.activity.feed(data)
        if (not self.parts or self.soft_paused) and not voice:
            self.preroll = self.np.concatenate((self.preroll, audio))[-4800:]
            return
        if (not self.parts or self.soft_paused) and len(self.preroll):
            self.parts.append(self.preroll); self.length += len(self.preroll)
            self.preroll = self.np.zeros(0, dtype=self.np.float32)
        self.soft_paused = False
        self.parts.append(audio); self.length += len(audio)
        if voice:
            self.last_voice = max(0, self.length - (self.activity.samples - self.activity.last_voice))

    def tick(self, force=False):
        if not self.active: return
        if self.soft_paused and not force: return
        while self.parts:
            silent = (self.length - self.last_voice) / 16000
            limit = 24 * 16000
            paused = silent >= ENDPOINT_SILENCE_SECONDS
            end = force or paused or self.length >= limit
            if not end and self.length - self.fed < 3200: break
            audio = self.np.concatenate(self.parts)
            cut = min(len(audio), limit)
            handoff = False
            if self.length >= 16 * 16000 and (not force or self.length > limit) and (not paused or self.length > limit):
                pending = self.decoder.pending_samples if self.decoder is not None else 0
                origin = self.activity.samples - self.length
                absolute = self.activity.quiet_boundary(origin + max(16 * 16000, self.fed - pending), origin + cut)
                boundary = None if absolute is None else absolute - origin
                if boundary is not None:
                    cut = boundary; end = True; handoff = True
            if self.decoder is None:
                self.decoder = self.decoder_factory(self.session, '', self.language)
                self.decoder.revisable = self.writing
            deferred = False
            probe = getattr(self.decoder, 'reconsider_english_header', None) if not self.language else None
            if probe is not None:
                encoded = self.fed - self.decoder.pending_samples
                step = self.decoder.state.chunk_size_samples
                # When audio arrives in a backlog, inspect each new SDK chunk
                # *before* it is decoded with the preceding language prefix.
                if cut > encoded + step:
                    cut = encoded + step; end = handoff = False; deferred = True
                if encoded > 0 and (cut - encoded == step or (end and cut - encoded >= 12800)):
                    origin = self.activity.samples - self.length
                    voiced = sum(v for at, v in self.activity.frames if origin + encoded < at <= origin + cut)
                    if voiced >= 15:
                        with contextlib.redirect_stdout(sys.stderr):
                            probe(audio[encoded:cut])
            if self.fed > cut:
                # This audio is only in the SDK's pending buffer, not yet heard
                # by the model. Return it to the next window without duplication.
                self.decoder.trim_pending(self.fed - cut); self.fed = cut
            start = time.perf_counter()
            soft = (end and paused and not force and not handoff and
                    (not self.writing or self.can_revise) and
                    self.length < limit and hasattr(self.decoder, 'pause'))
            with contextlib.redirect_stdout(sys.stderr):
                changed = self.decoder.feed(audio[self.fed:cut])
                self.fed = cut
                if soft: self.decoder.pause()
                elif end:
                    continuing = handoff or cut < len(audio) or (cut == limit and not force)
                    if continuing and hasattr(self.decoder, 'finish_boundary'): self.decoder.finish_boundary()
                    else: self.decoder.finish()
            if changed or end:
                segment = self.spellings.render(self.decoder.preview, final=True)
                cleanup = None
                if self.writing and end:
                    emit(type='polishing', id=self.recording)
                    with contextlib.redirect_stdout(sys.stderr):
                        segment, cleanup = self.polisher.polish(segment, self.terms)
                    # A thinking pause remains a revisable passage even if the
                    # text model supplied terminal punctuation.
                    if soft:
                        segment = re.sub(r'[.!?。！？]+\s*$', '', segment)
                preview = join_text(self.completed, segment)
                if self.writing:
                    stable = preview if end and not soft else self.completed
                else:
                    stable = join_text(self.completed, self.spellings.render(self.decoder.stable, final=end and not soft))
                used, peak = footprint()
                emit(type='transcript', id=self.recording, stable=stable, preview=preview,
                     committed=stable, final=force and cut == len(audio), cleanup=cleanup,
                     endpoint=('window_pause' if handoff else 'window_limit' if cut == limit else 'stop' if force else 'pause') if end else None,
                     ms=round((time.perf_counter() - start) * 1000), audio_seconds=round(cut / 16000, 2),
                     footprint=used, peak_footprint=peak, metal_peak=self.mx.get_peak_memory())
                self.mx.clear_cache()
            if soft:
                # The next decode re-encodes the retained PCM. Shorten only the
                # interior of a confirmed quiet tail, not speech or the onset of
                # the next word. Keep Stream's and the SDK's offsets aligned.
                origin = self.activity.samples - self.length
                quiet_start, quiet_end = self.activity.trailing_quiet()
                lo = max(self.last_voice, quiet_start - origin) + 3200
                hi = quiet_end - origin - 1280
                if 0 <= lo < hi <= cut and len(self.decoder.state.audio_accum) == cut:
                    kept = self.np.concatenate((audio[:lo], audio[hi:cut]))
                    self.decoder.state.audio_accum = kept
                    self.parts = [kept]; self.fed = self.length = len(kept)
                self.soft_paused = True
                break
            if end:
                self.completed = preview  # Same formatted endpoint as the final commit.
                remainder = audio[cut:].copy()
                self.parts = [remainder] if len(remainder) else []
                self.length = len(remainder); self.last_voice = max(0, self.last_voice - cut)
                if self.parts and self.last_voice == 0:
                    # A VAD frame boundary can leave a few unencoded quiet
                    # samples. Keep them as pre-roll, not a new ASR utterance.
                    self.preroll = remainder[-4800:]
                    self.parts = []; self.length = 0
                self.fed = 0; self.decoder = None
                self.soft_paused = False
                if force and self.parts: continue
            if deferred: continue
            break
        if force:
            emit(type='finished', id=self.recording, text=self.completed)
            self.active = False
            self.parts.clear(); self.decoder = None
            self.preroll = self.np.zeros(0, dtype=self.np.float32)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--model', required=True)
    args = parser.parse_args()
    model = Path(args.model).resolve()
    if not model.is_dir() or not (model / 'config.json').exists():
        raise RuntimeError('本地模型缺失。')
    import numpy as np
    import mlx.core as mx
    from mlx_qwen3_asr import Session
    # Bound Metal allocations, leaving room for Python and the native app.
    mx.set_memory_limit(3_800_000_000)
    mx.set_cache_limit(192_000_000)
    started = time.perf_counter()
    with contextlib.redirect_stdout(sys.stderr):
        session = Session(model=str(model))
        mx.eval(session.model.parameters())
    emit(type='ready', load_ms=round((time.perf_counter() - started) * 1000), footprint=footprint()[0])
    stream = Stream(session, np, mx)
    inbox = queue.Queue(maxsize=256)

    def read():
        try:
            for line in sys.stdin:
                if len(line) > 128_000: raise ValueError('音频数据块过大。')
                inbox.put(json.loads(line))
        except Exception:
            inbox.put({'cmd': 'fatal'})
        finally:
            inbox.put({'cmd': 'quit'})
    threading.Thread(target=read, daemon=True).start()
    while True:
        try: event = inbox.get(timeout=0.08)
        except queue.Empty:
            stream.tick(); continue
        # Drain pending microphone chunks before decoding, but honor command order.
        while True:
            cmd = event.get('cmd')
            if cmd == 'quit': return
            if cmd == 'fatal': raise RuntimeError('本地录音通道中断。')
            if cmd == 'start': stream.start(event)
            elif cmd == 'audio' and event.get('id') == stream.recording:
                stream.feed(base64.b64decode(event['pcm'], validate=True))
            elif cmd == 'stop' and event.get('id') == stream.recording: stream.tick(force=True)
            elif cmd == 'cancel': stream.active = False; stream.reset()
            try: event = inbox.get_nowait()
            except queue.Empty: break
        stream.tick()


if __name__ == '__main__':
    try: main()
    except (BrokenPipeError, KeyboardInterrupt): pass
    except Exception as error:
        # No audio, transcripts, credentials, or stack traces persisted to disk.
        emit(type='error', message=f'本地识别失败（{type(error).__name__}）。请重试或切换轻量模型。')
        raise SystemExit(1)
