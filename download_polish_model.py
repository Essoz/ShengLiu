"""Explicit packaging download. Runtime inference is entirely offline."""
import sys
from pathlib import Path
from huggingface_hub import snapshot_download

snapshot_download(
    'mlx-community/Qwen3-0.6B-4bit',
    revision='73e3e38d981303bc594367cd910ea6eb48349da8',
    local_dir=Path(sys.argv[1]) / 'qwen-polish-0.6b-4bit',
    allow_patterns=['*.json', '*.safetensors', '*.txt', 'README.md', 'LICENSE'])
