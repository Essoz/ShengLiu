import importlib.util
import pathlib
import unittest
import wave
from types import SimpleNamespace
from unittest.mock import patch
import numpy as np

path = pathlib.Path(__file__).resolve().parents[1] / 'asr_worker.py'
spec = importlib.util.spec_from_file_location('worker', path)
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


class PrefixTests(unittest.TestCase):
    def prefix(self, tail=2):
        return worker.FixedPrefix(tail_tokens=tail)

    def observe(self, prefix, text):
        return prefix.observe(list(text), text, ''.join, lambda raw: raw)

    def test_english_word_is_not_cut(self):
        prefix = self.prefix()
        self.assertEqual(self.observe(prefix, 'Hello streaming'), 'Hello ')

    def test_mixed_text_preserves_spaces_and_unicode(self):
        prefix = self.prefix()
        text = '中文 API  🙂 可以'
        self.assertEqual(self.observe(prefix, text), '中文 API  🙂 ')
        self.assertEqual(self.observe(prefix, text + '继续说话'), text + '继续')

    def test_prefix_never_shrinks_or_revises(self):
        prefix = self.prefix()
        self.observe(prefix, '中文语音输入测试')
        before = prefix.text
        self.assertEqual(self.observe(prefix, '完全不同的结果'), before)
        self.assertEqual(self.observe(prefix, '中文'), before)

    def test_short_next_decode_cannot_roll_back_already_typed_tokens(self):
        prefix = self.prefix(4)
        self.observe(prefix, '中文语音输入可以持续进行')
        self.assertGreater(prefix.count, 0)
        raw = list(prefix.text + '新')
        self.assertEqual(prefix.rollback(raw), 1)
        self.assertEqual(prefix.rollback(list(prefix.text)), 0)

    def test_split_utf8_token_is_not_committed(self):
        prefix = self.prefix(1)
        decoded = {4: '你好\ufffd', 3: '你好', 2: '你', 1: ''}
        got = prefix.observe([0, 1, 2, 3, 4], '你好🙂测试', lambda ids: decoded[len(ids)], lambda raw: raw)
        self.assertEqual(got, '你好')
        self.assertEqual(prefix.count, 3)

    def test_unstable_period_can_disappear_before_being_typed(self):
        prefix = self.prefix(12)
        self.observe(prefix, 'This is the first message.')
        before = prefix.text
        self.assertNotIn('.', before)
        final = 'This is the first message that I will send.'
        self.assertTrue(final.startswith(before))
        self.assertEqual(prefix.verify_final(final), final)

    def test_inconsistent_final_fails_visibly(self):
        prefix = self.prefix()
        self.observe(prefix, '已有稳定内容继续')
        with self.assertRaises(RuntimeError): prefix.verify_final('改写了前面的文字')

    def test_sentence_join(self):
        self.assertEqual(worker.join_text('API works.', 'Next test.'), 'API works. Next test.')
        self.assertEqual(worker.join_text('中文。', '下一句。'), '中文。下一句。')


class RecordingDecoder:
    def __init__(self, *args):
        self.parts = []
        self.preview = ''
        self.stable = ''
        self.finished = False
    def feed(self, audio):
        if len(audio): self.parts.append(audio.copy())
        self.preview = '完整句子'
        self.stable = '完整'
        return bool(len(audio))
    def finish(self):
        self.finished = True
        self.stable = self.preview
        return self.preview
    @property
    def audio(self):
        return np.concatenate(self.parts) if self.parts else np.zeros(0, dtype=np.float32)
    @property
    def pending_samples(self): return 0
    def trim_pending(self, count):
        if count: raise RuntimeError('No unencoded samples in this test decoder')


class StreamTests(unittest.TestCase):
    def setUp(self):
        self.events = []; self.decoders = []
        self.capture = patch.object(worker, 'emit', lambda **event: self.events.append(event))
        self.capture.start(); self.addCleanup(self.capture.stop)
        mx = SimpleNamespace(get_peak_memory=lambda: 0, clear_cache=lambda: None)
        def factory(*args):
            decoder = RecordingDecoder(); self.decoders.append(decoder); return decoder
        class EnergyVAD:
            def is_speech(self, frame, rate):
                return np.abs(np.frombuffer(frame, dtype='<i2')).max() > 65
        self.stream = worker.Stream(None, np, mx, decoder_factory=factory,
                                   activity_factory=lambda: worker.VoiceActivity(EnergyVAD()))
        self.stream.start({'id': 'test', 'compatibility': True})
    def feed(self, seconds, level=0.1):
        self.stream.feed(np.full(int(seconds * 16000), int(level * 32767), dtype='<i2').tobytes())

    def test_short_pauses_keep_one_audio_context_while_text_streams(self):
        self.feed(3); self.feed(0.24, 0); self.feed(0.5); self.stream.tick()
        self.assertEqual(len(self.decoders), 1)
        self.assertFalse(self.decoders[0].finished)
        self.assertEqual(len(self.decoders[0].audio), 59840)
        self.assertEqual(self.events[-1]['committed'], '完整')
        self.assertEqual(self.events[-1]['preview'], '完整句子')

    def test_half_second_thought_pause_does_not_create_an_endpoint(self):
        self.feed(3); self.feed(0.5, 0); self.stream.tick()
        self.assertIsNone(self.events[-1]['endpoint'])
        self.assertFalse(self.decoders[0].finished)
        self.feed(0.8); self.stream.tick(force=True)
        self.assertEqual(len(self.decoders), 1)
        self.assertEqual(self.events[-1]['text'], '完整句子')

    def test_long_pause_finalizes_without_stopping_recording(self):
        self.feed(3); self.feed(1.2, 0); self.stream.tick()
        self.assertEqual(self.events[-1]['endpoint'], 'pause')
        self.assertTrue(self.decoders[0].finished)
        self.assertEqual(self.stream.length, 0)
        self.assertTrue(self.stream.active)

    def test_all_audio_samples_survive_short_pauses(self):
        source = np.concatenate([np.full(48000, 3000, dtype='<i2'), np.zeros(4000, dtype='<i2'),
                                 np.full(24000, 2000, dtype='<i2'), np.zeros(8000, dtype='<i2'),
                                 np.full(16000, 2500, dtype='<i2')])
        for off in range(0, len(source), 1600):
            self.stream.feed(source[off:off+1600].tobytes()); self.stream.tick()
        self.stream.tick(force=True)
        self.assertEqual(len(self.decoders), 1)
        np.testing.assert_array_equal(self.decoders[0].audio, source.astype(np.float32) / 32768)

    def test_long_window_preserves_the_remainder(self):
        self.feed(24.2); self.stream.tick()
        self.assertEqual(len(self.decoders[0].audio), 384000)
        self.assertEqual(self.stream.length, 3200)
        self.stream.tick(force=True)
        self.assertEqual(len(self.decoders[1].audio), 3200)
        self.assertEqual(self.events[-1]['text'], '完整句子完整句子')

    def test_stop_drains_all_queued_audio_with_bounded_windows(self):
        self.feed(49); self.stream.tick(force=True)
        self.assertEqual([len(d.audio) for d in self.decoders], [384000, 384000, 16000])
        self.assertTrue(all(d.finished for d in self.decoders))
        self.assertFalse(self.stream.active)
        self.assertEqual(self.events[-1]['type'], 'finished')

    def test_silence_does_not_create_a_decoder(self):
        self.feed(3, 0); self.stream.tick(force=True)
        self.assertEqual(self.decoders, [])
        self.assertEqual(self.events[-1]['text'], '')

    def test_long_window_uses_a_pause_without_losing_following_audio(self):
        self.feed(17); self.feed(0.3, 0); self.feed(1)
        self.stream.tick()
        self.assertEqual(self.events[-1]['endpoint'], 'window_pause')
        self.assertLess(len(self.decoders[0].audio), 18 * 16000)
        self.stream.tick(force=True)
        self.assertEqual(sum(len(d.audio) for d in self.decoders), 292800)

    def test_handoff_quiet_remainder_does_not_start_a_phantom_utterance(self):
        self.feed(17.013); self.feed(0.413, 0); self.stream.tick()
        self.assertEqual(self.events[-1]['endpoint'], 'window_pause')
        self.feed(2, 0); self.stream.tick()
        self.assertEqual(len(self.decoders), 1)
        self.assertEqual(self.stream.completed, '完整句子')
        self.assertEqual(self.stream.length, 0)

    def test_long_pause_consumes_a_partial_vad_frame_before_stop(self):
        self.feed(17.013); self.feed(1.413, 0); self.stream.tick()
        self.assertEqual(self.events[-1]['endpoint'], 'pause')
        self.assertEqual(self.events[-1]['committed'], '完整句子')
        self.assertEqual(self.stream.length, 0)
        self.assertTrue(self.stream.active)

    def test_handoff_never_reaches_before_the_encoded_prefix(self):
        audio = np.ones(384000, dtype=np.float32) * 0.1
        audio[280000:284000] = 0
        self.stream.activity.feed((audio * 32767).astype('<i2').tobytes())
        self.assertIsNone(self.stream.activity.quiet_boundary(300000, 384000))

    def test_handoff_ignores_a_phoneme_sized_gap(self):
        audio = np.ones(384000, dtype=np.float32) * 0.1
        audio[320000:320320] = 0
        self.stream.activity.feed((audio * 32767).astype('<i2').tobytes())
        self.assertIsNone(self.stream.activity.quiet_boundary(300000, 384000))

    def test_cancel_does_not_leak_previous_text_into_next_recording(self):
        self.feed(3); self.stream.tick()
        self.stream.active = False; self.stream.reset()
        self.stream.start({'id': 'next'})
        self.feed(3, 0); self.stream.tick(force=True)
        self.assertEqual(self.events[-1]['text'], '')


class VoiceActivityTests(unittest.TestCase):
    def fixture(self, noise=0):
        with wave.open(str(path.parent / 'Tests/Fixtures/hesitation.wav'), 'rb') as wav:
            speech = np.frombuffer(wav.readframes(wav.getnframes()), dtype='<i2').astype(np.float32) / 32768
        clip = np.concatenate((np.zeros(4800), speech, np.zeros(48000)))
        clip += np.random.default_rng(20261010).normal(0, noise, len(clip))
        return np.clip(clip * 32768, -32768, 32767).astype('<i2').tobytes(), (len(speech) + 4800) / 16000

    def test_detector_ignores_steady_noise_above_old_threshold(self):
        for rms in (0, 0.003, 0.006, 0.012):
            noise = np.random.default_rng(23).normal(0, rms, 48000)
            pcm = np.clip(noise * 32768, -32768, 32767).astype('<i2').tobytes()
            detector = worker.VoiceActivity()
            detector.feed(pcm)
            self.assertEqual(detector.last_voice, 0, f'Noise falsely held speech open: {rms}')

    def test_frame_boundaries_do_not_depend_on_microphone_packet_size(self):
        pcm, _ = self.fixture(0.006)
        whole = worker.VoiceActivity(); whole.feed(pcm)
        chunks = worker.VoiceActivity()
        for offset in range(0, len(pcm), 1378): chunks.feed(pcm[offset:offset+1378])
        self.assertEqual(chunks.samples, whole.samples)
        self.assertEqual(chunks.last_voice, whole.last_voice)
        self.assertEqual(chunks.pending, whole.pending)

    def test_noisy_pause_commits_tail_without_a_stop_command(self):
        pcm, speech_end = self.fixture(0.006)
        events = []
        mx = SimpleNamespace(get_peak_memory=lambda: 0, clear_cache=lambda: None)
        stream = worker.Stream(None, np, mx, decoder_factory=RecordingDecoder)
        with patch.object(worker, 'emit', lambda **event: events.append(event)):
            stream.start({'id': 'noisy'})
            for offset in range(0, len(pcm), 3200):
                stream.feed(pcm[offset:offset+3200]); stream.tick()
        transcripts = [e for e in events if e['type'] == 'transcript']
        self.assertTrue(any(e['committed'] != e['preview'] for e in transcripts))
        self.assertEqual(transcripts[-1]['committed'], transcripts[-1]['preview'])
        self.assertEqual(transcripts[-1]['endpoint'], 'pause')
        self.assertLessEqual(stream.activity.last_voice / 16000, speech_end + 0.3)
        self.assertTrue(stream.active, 'A pause ended the recording instead of confirming the tail')
        self.assertFalse(any(e['type'] == 'finished' for e in events))

    def test_preroll_preserves_word_onset_while_vad_confirms_speech(self):
        pcm, _ = self.fixture()
        decoder = RecordingDecoder()
        stream = worker.Stream(None, np, SimpleNamespace(get_peak_memory=lambda: 0, clear_cache=lambda: None),
                               decoder_factory=lambda *_: decoder)
        with patch.object(worker, 'emit'):
            stream.start({'id': 'onset'})
            # Only the initial speech before the first long pause.
            for off in range(0, 5 * 32000, 640):
                stream.feed(pcm[off:off+640]); stream.tick()
        source = np.frombuffer(pcm, dtype='<i2').astype(np.float32) / 32768
        first_nonzero = np.flatnonzero(np.abs(source) > 0.002)[0]
        captured = decoder.audio
        self.assertTrue(len(captured))
        # The first non-silent sample must still occur in decoder input.
        onset = source[first_nonzero:first_nonzero+320]
        self.assertTrue(any(np.array_equal(captured[i:i+320], onset)
                            for i in range(max(0, first_nonzero-4800), min(first_nonzero+1, len(captured)-319))))


if __name__ == '__main__': unittest.main()
