#!/usr/bin/env python3
"""Add deterministic background noise and a trailing pause to synthetic speech."""
import argparse
import wave
import numpy as np

parser = argparse.ArgumentParser()
parser.add_argument('source')
parser.add_argument('output')
parser.add_argument('--repeat', type=int, default=1)
parser.add_argument('--noise-rms', type=float, default=0.006)
args = parser.parse_args()
with wave.open(args.source, 'rb') as wav:
    assert wav.getframerate() == 16000 and wav.getnchannels() == 1 and wav.getsampwidth() == 2
    speech = np.frombuffer(wav.readframes(wav.getnframes()), dtype='<i2').astype(np.float32) / 32768
clip = np.concatenate((np.zeros(4800), np.tile(speech, args.repeat), np.zeros(48000)))
clip += np.random.default_rng(20261010).normal(0, args.noise_rms, len(clip))
with wave.open(args.output, 'wb') as wav:
    wav.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
    wav.writeframes(np.clip(clip * 32768, -32768, 32767).astype('<i2').tobytes())
