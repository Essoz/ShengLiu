#!/usr/bin/env python3
"""Replay a WAV through the production JSONL worker, without using a microphone.

Synthetic speech validates the pipeline, latency and memory. It is not a
representative accuracy benchmark for the user's accent or code switching.
"""
import argparse
import base64
import ctypes
import json
import os
import pathlib
import queue
import subprocess
import threading
import time
import wave

parser = argparse.ArgumentParser()
parser.add_argument('--python', required=True)
parser.add_argument('--model', required=True)
parser.add_argument('--audio', required=True)
parser.add_argument('--report', required=True)
parser.add_argument('--compatibility', action='store_true')
parser.add_argument('--expect-pause-commit', action='store_true', help='Fixture ends with a long pause; all text must commit before Stop')
args = parser.parse_args()
source = pathlib.Path(__file__).resolve().parents[1]
env = dict(os.environ, HF_HUB_OFFLINE='1', TRANSFORMERS_OFFLINE='1', PYTHONDONTWRITEBYTECODE='1', PYTHONNOUSERSITE='1')
env.pop('PYTHONPATH', None); env.pop('PYTHONHOME', None)
# The local backend must complete even when the OS blocks network access.
command = ['/usr/bin/sandbox-exec', '-p', '(version 1)(allow default)(deny network*)',
           args.python, '-u', str(source / 'asr_worker.py'), '--model', args.model]
process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
events = queue.Queue()
log = []
started = time.monotonic()


def reader():
    for line in process.stdout:
        try: event = json.loads(line)
        except ValueError: continue
        event['wall_seconds'] = round(time.monotonic() - started, 3)
        log.append(event); events.put(event)
    events.put({'type': 'eof'})


def wait_for(kind, timeout=90):
    limit = time.monotonic() + timeout
    while time.monotonic() < limit:
        event = events.get(timeout=max(0.01, limit - time.monotonic()))
        if event.get('type') in ('error', 'eof'): raise RuntimeError(event)
        if event.get('type') == kind: return event
    raise TimeoutError(kind)


def send(event):
    process.stdin.write(json.dumps(event) + '\n'); process.stdin.flush()


threading.Thread(target=reader, daemon=True).start()
try:
    ready = wait_for('ready')
    report = {'model': pathlib.Path(args.model).name, 'network_blocked_by_sandbox': True,
              'sample_kind': 'macOS synthesized bilingual speech; functional/performance check only', 'ready': ready}
    with wave.open(args.audio, 'rb') as wav:
        assert wav.getnchannels() == 1 and wav.getsampwidth() == 2 and wav.getframerate() == 16000
        audio = wav.readframes(wav.getnframes())
    report['audio_seconds'] = len(audio) / 32000
    # Exercise real-time updates, then a silence-only second recording.
    for record_id, pcm in [('speech', audio), ('silence', b'\0' * 32000 * 3)]:
        send({'cmd': 'start', 'id': record_id, 'context': 'Claude Codex API GitHub Python', 'language': '', 'compatibility': args.compatibility})
        wait_for('started'); replay_started = time.monotonic()
        for offset in range(0, len(pcm), 3200):
            send({'cmd': 'audio', 'id': record_id, 'pcm': base64.b64encode(pcm[offset:offset+3200]).decode()})
            time.sleep(0.1)
        if record_id == 'speech' and args.expect_pause_commit:
            before_stop = [e for e in log if e.get('type') == 'transcript' and e.get('id') == 'speech'][-1]
            assert before_stop.get('endpoint') in ('pause', 'window_pause', 'window_limit'), 'Background noise prevented tail finalization'
            assert before_stop.get('committed') == before_stop.get('preview'), 'Tail still pending during silence'
            report['pause_commit_before_stop'] = {'committed': before_stop['committed'],
                                                'wall_seconds': before_stop['wall_seconds']}
        stop_time = time.monotonic(); send({'cmd': 'stop', 'id': record_id})
        final = wait_for('finished')
        report[record_id] = {'text': final.get('text', ''), 'finish_latency_seconds': round(time.monotonic() - stop_time, 3),
                             'total_seconds': round(time.monotonic() - replay_started, 3)}
    partials = [e for e in log if e.get('type') == 'transcript' and e.get('id') == 'speech']
    report['stream_updates'] = len(partials)
    report['compatibility'] = args.compatibility
    if args.compatibility:
        committed = [e['committed'] for e in partials]
        assert all(b.startswith(a) for a, b in zip(committed, committed[1:])), 'Committed text revised'
        assert any(e.get('committed') and not e.get('final') for e in partials), 'No phrases before stop'
        assert committed[-1] == report['speech']['text'], 'Final text not fully committed'
        report['first_committed_wall_seconds'] = next(e['wall_seconds'] for e in partials if e.get('committed'))
    report['peak_worker_footprint_bytes'] = max([e.get('peak_footprint', 0) for e in partials], default=0)
    report['peak_metal_allocation_bytes'] = max([e.get('metal_peak', 0) for e in partials], default=0)
    report['events'] = log
    if args.expect_pause_commit:
        assert report['pause_commit_before_stop']['committed'] == report['speech']['text'], 'Stop was still required to release the tail'
    assert partials, 'No streaming events'
    assert any(e.get('stable') and not e.get('final') for e in partials), 'Nothing typed while speech was still ongoing'
    assert report['silence']['text'] == '', 'Hallucination on silence'
    assert report['peak_worker_footprint_bytes'] < 4_800_000_000, 'Memory budget exceeded'
    pathlib.Path(args.report).write_text(json.dumps(report, ensure_ascii=False, indent=2))
    print(json.dumps({k: v for k, v in report.items() if k != 'events'}, ensure_ascii=False, indent=2))
except Exception as error:
    pathlib.Path(args.report).write_text(json.dumps({'failure': str(error), 'events': log}, ensure_ascii=False, indent=2))
    raise
finally:
    process.terminate()
    try: process.wait(timeout=5)
    except subprocess.TimeoutExpired: process.kill(); process.wait()
    errors = process.stderr.read()
    if errors: print(errors[-4000:])
