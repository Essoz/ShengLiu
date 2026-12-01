# Third-party components

ShengLiu's application code is distributed under the MIT license. Bundled dependencies retain their own licenses in their Python distribution metadata. Python's license is included at `Contents/Resources/Python/lib/python3.12/LICENSE.txt` in the application.

## Model weights

The following community conversions are derived from Qwen models licensed under Apache-2.0. Their model cards are bundled beside the weights. The license text is included in `licenses/Qwen-Apache-2.0.txt` and copied into the application during packaging.

| Purpose | Conversion repository | Pinned revision |
|---|---|---|
| Accurate speech recognition | [moona3k/mlx-qwen3-asr-1.7b-8bit](https://huggingface.co/moona3k/mlx-qwen3-asr-1.7b-8bit) | `22c8abe6a6772122dda5905967d7496d1d3e8dd2` |
| Lightweight speech recognition | [moona3k/mlx-qwen3-asr-0.6b-8bit](https://huggingface.co/moona3k/mlx-qwen3-asr-0.6b-8bit) | `83ce2a8ef9a382d2ba2209aab383bc51fff366f5` |
| Sentence cleanup | [mlx-community/Qwen3-0.6B-4bit](https://huggingface.co/mlx-community/Qwen3-0.6B-4bit) | `73e3e38d981303bc594367cd910ea6eb48349da8` |

Original models are [Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR) and [Qwen3-0.6B](https://huggingface.co/Qwen/Qwen3-0.6B). The weights in the release retain these pinned conversions.

## Runtime

Speech recognition uses [mlx-qwen3-asr](https://github.com/moona3k/mlx-qwen3-asr), version 0.4.3, under Apache-2.0. Text generation uses [MLX LM](https://github.com/ml-explore/mlx-lm), version 0.32.2, under the MIT license. Both use [MLX](https://github.com/ml-explore/mlx). Voice activity detection uses [webrtcvad-wheels](https://github.com/daanzu/py-webrtcvad-wheels), with its package license and upstream WebRTC notices included.

The complete dependency versions appear in `requirements.lock` and `polish-requirements.lock`. Their license texts remain in `Python/lib/python3.12/site-packages/*.dist-info` and `PolishPackages/*.dist-info` in the bundled application.

Audio fixtures in `Tests/Fixtures` are synthetic development samples. Public releases exclude personal recordings and development result logs.
