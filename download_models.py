"""Explicit one-time download; the running app never invokes this script."""
import pathlib
import sys
from huggingface_hub import snapshot_download

MODELS = {
    'qwen-0.6b-8bit': ('moona3k/mlx-qwen3-asr-0.6b-8bit', '83ce2a8ef9a382d2ba2209aab383bc51fff366f5'),
    'qwen-1.7b-8bit': ('moona3k/mlx-qwen3-asr-1.7b-8bit', '22c8abe6a6772122dda5905967d7496d1d3e8dd2'),
}
for name, (repo, revision) in MODELS.items():
    snapshot_download(repo, revision=revision, local_dir=pathlib.Path(sys.argv[1]) / name,
                      allow_patterns=['*.json', '*.safetensors', '*.txt', 'README.md', 'LICENSE'])
    print('Ready:', name)
