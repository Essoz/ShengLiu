#!/bin/bash
# Rebuild the self-contained runtime. Downloads are needed only for this step.
set -euo pipefail
SOURCE_DIR="$(cd "$(dirname "$0")" && pwd)"
TASK_DIR="$SOURCE_DIR"
APP_DIR="$TASK_DIR/dist/ShengLiu.app"
export UV_CACHE_DIR="$TASK_DIR/.build/uv-cache"
export UV_PYTHON_INSTALL_DIR="$TASK_DIR/.build/standalone-python"
export HF_HOME="$TASK_DIR/.build/huggingface"
export HF_HUB_DISABLE_TELEMETRY=1
export HF_XET_HIGH_PERFORMANCE=1
command -v uv >/dev/null || { printf 'Install uv first: https://docs.astral.sh/uv/\n'; exit 1; }
[[ "$(uname -m)" = arm64 ]] || { printf 'This build requires Apple Silicon.\n'; exit 1; }
uv python install 3.12.12
SOURCE_PYTHON="$(uv python find --managed-python 3.12.12)"
uv venv --python "$SOURCE_PYTHON" "$TASK_DIR/.build/asr-env"
uv pip install --python "$TASK_DIR/.build/asr-env/bin/python" -r "$SOURCE_DIR/requirements.lock"
"$SOURCE_PYTHON" - "$SOURCE_PYTHON" "$TASK_DIR" "$APP_DIR" <<'PY'
import pathlib, shutil, sys
runtime = pathlib.Path(sys.argv[1]).resolve().parent.parent
task = pathlib.Path(sys.argv[2])
resources = pathlib.Path(sys.argv[3]) / 'Contents/Resources'
shutil.copytree(runtime, resources / 'Python', symlinks=True, dirs_exist_ok=True)
shutil.copytree(task / '.build/asr-env/lib/python3.12/site-packages',
                resources / 'Python/lib/python3.12/site-packages', symlinks=True, dirs_exist_ok=True)
PY
"$TASK_DIR/.build/asr-env/bin/python" "$SOURCE_DIR/download_models.py" "$APP_DIR/Contents/Resources/Models"
uv pip install --python "$TASK_DIR/.build/asr-env/bin/python" --target "$APP_DIR/Contents/Resources/PolishPackages" -r "$SOURCE_DIR/polish-requirements.lock"
"$TASK_DIR/.build/asr-env/bin/python" "$SOURCE_DIR/download_polish_model.py" "$APP_DIR/Contents/Resources/Models"
bash "$SOURCE_DIR/build.sh"
