# qe-agent-v2

QE Verification Agent — FastAPI backend + Next.js frontend.

## Prerequisites

- Python 3.12+ and [uv](https://docs.astral.sh/uv/)
- Node.js 20+ and [pnpm](https://pnpm.io/installation) (the frontend has a `pnpm-lock.yaml`; don't use npm)
- A reachable Postgres (the repo is configured against hosted Supabase; see `backend/.env`)

## Setup

Environment files are already present:
- `backend/.env` — backend config (DB URL, LLM keys, etc.). Template: `.env.example`.
- `frontend/.env.local` — frontend config (API URL, Supabase keys). Template: `frontend/.env.example`.

If missing, copy from the example files and fill in values.

## Run locally (two terminals)

### Terminal 1 — Backend (port 8000)

```powershell
cd backend
pip install uv
uv sync --extra dev                 # one-time: install deps
uv run alembic upgrade head         # apply DB migrations
uv run uvicorn app.main:app --reload --port 8000
```

- API: http://localhost:8000
- Health: http://localhost:8000/health
- Docs: http://localhost:8000/docs

**If you will use the Fine tune page's "Train now" button**, add one more
one-time install:

```powershell
cd backend
uv pip install kaggle
```

`uv pip install`, not `uv add`: the Train button shells out to
[`training/kaggle_run.py`](training/kaggle_run.py) using the backend venv's
interpreter, so `kaggle` has to be importable there — but it is deliberately
kept out of `pyproject.toml`, because the backend Dockerfile ends with
`COPY . .` and anything in the dependency set would ship in the production
image ([training/requirements.txt](training/requirements.txt) spells this out).
Installing it into the venv without declaring it keeps both true.

Without it, a run fails at the push step with `No module named 'kaggle'` — which
the UI currently reports as "Kaggle rejected the run… needs the account to be
phone-verified", so check the run's log before believing that message.

### Terminal 2 — Frontend (port 3000)

```powershell
cd frontend
pnpm install                        # one-time
pnpm dev
```

- App: http://localhost:3000

The frontend talks to the backend via `NEXT_PUBLIC_API_URL` (default `http://localhost:8000`); CORS is preconfigured for `http://localhost:3000`.

### Terminal 3 — Fine-tuned model shim (port 9000, optional)

Only needed to generate BDD with the **fine-tuned** model; the app runs on the
general LLM without it. The shim is a separate process that implements the HTTP
contract the backend's `FineTunedModelProvider` speaks and forwards to Ollama, so
the backend needs no change to use a local fine-tune.

#### Setting up Ollama (once per machine)

Ollama is the runtime that actually holds the weights. **None of this is needed
to run the app** — it is only for the fine-tuned model. Nothing here is in git
either (`training/outputs/`, `llama.cpp/` and `convert-venv/` are all ignored),
so a new machine starts from scratch.

> **Ollama 0.40+ no longer accepts LoRA adapters** — an `ADAPTER` line fails
> with `Error: LoRA adapters are no longer supported`. So the adapter is
> **merged** into its full-precision base and served as one self-contained
> GGUF (`*-q8_0.gguf`, ~1.6 GB for the 1.5B). No base model has to be pulled
> into Ollama. Older instructions that say `ollama pull` + `ADAPTER` are stale.

**1. Install Ollama** from [ollama.com](https://ollama.com/download).

**2. Get an adapter onto the machine.** Any one of:

- **Train one** — Fine tune → Train now (runs on Kaggle's GPU) downloads it to
  `training/outputs/run-<id>/`.
- **Download a notebook's output from Kaggle** — use `kernels output`, not
  `kernels pull` (that fetches the code). Credentials are `KAGGLE_USERNAME` /
  `KAGGLE_KEY` from `.env`:

  ```powershell
  cd backend; uv pip install kaggle six; cd ..
  uv run --project backend kaggle kernels output <user>/bdd-fine-tune -p training/outputs/kaggle-download
  ```

  The adapter is the folder holding `adapter_config.json` (usually
  `outputs/bdd-lora/`); move it to `training/outputs/run-<name>/`.
- **Copy a `training/outputs/run-*` folder** from another machine.

**3. Register it with Ollama.** Three ways:

- **From the app (easiest).** Start the shim below, then press **Serve this
  run** on a completed run. It merges and converts the adapter, registers it
  under the shim's model name, and repoints the shim — no commands. It needs
  the conversion toolchain on this machine — see
  [the next section](#the-conversion-toolchain-needed-for-serve-this-run).
  Without it the button is hidden and the panel says why.
- **By hand** (for an adapter with no run row, e.g. one downloaded from Kaggle):

  ```powershell
  # Merge into the fp16 base + convert to q8_0 GGUF (~2 min; ~3 GB base download once)
  convert-venv/Scripts/python.exe training/serve/build_gguf.py `
    training/outputs/run-6 --base-model-id Qwen/Qwen2.5-1.5B-Instruct `
    --outfile training/outputs/run-6/bdd-lora-v2-q8_0.gguf

  # One-line Modelfile beside the GGUF, then register
  Set-Content -Encoding ascii training/outputs/run-6/Modelfile "FROM ./bdd-lora-v2-q8_0.gguf"
  cd training/outputs/run-6; ollama create bdd-lora-v2 -f Modelfile; cd ../../..
  ```

  `--base-model-id` must be the **fp16** model behind the adapter's
  `base_model_name_or_path` (in `adapter_config.json`), per the `BASE_MODELS`
  table in [`model_serving_service.py`](backend/app/services/model_serving_service.py):
  `unsloth/Qwen2.5-1.5B-Instruct-bnb-4bit` → `Qwen/Qwen2.5-1.5B-Instruct`. A
  wrong base produces erratic output rather than an error. Merging into the
  fp16 base (not the bnb-4bit one) also avoids silent quality loss.
- **On a second machine, skip conversion entirely.** Copy the finished
  `*-q8_0.gguf`, `Modelfile` and `chat_template.jinja` into a
  `training/outputs/run-*` folder and run `ollama create` as above. That machine
  needs neither `llama.cpp` nor `convert-venv`.

> ⚠️ The Modelfile must **not** carry a `TEMPLATE` line. `chat_template.jinja`
> is Jinja and Ollama Modelfiles take Go templates; pasting one in breaks the
> prompt format. Ollama takes the ChatML template embedded in the GGUF, and the
> shim's `/health` verifies it against training's byte for byte.

The database is shared between machines, so a run row can say "Serving
bdd-lora-1.5b" while this machine's Ollama has never heard of it. The app checks
the runtime rather than trusting the row, so the toggle will say *"… is no
longer loaded in the model runtime"*. That is the expected message, not a fault
— register the adapter here and it clears.

#### The conversion toolchain (needed for "Serve this run")

If the Training panel says *"Trained models cannot be served from this
machine"*, this is what is missing. Two directories, both at the **repository
root** and both gitignored, so every machine sets them up once:

```powershell
cd d:\Projects\Python\qe-agent-v2         # the repo root, NOT beside it

git clone --depth 1 https://github.com/ggml-org/llama.cpp

uv venv convert-venv --python 3.12
uv pip install --python convert-venv/Scripts/python.exe `
  --index-strategy unsafe-best-match `
  --extra-index-url https://download.pytorch.org/whl/cpu `
  "torch==2.11.0" "transformers==4.57.6" "numpy~=1.26.4" `
  "sentencepiece>=0.1.98,<0.3.0" "gguf>=0.1.0" "protobuf>=4.21.0,<5.0.0" `
  peft accelerate

# torch needs a current Visual C++ runtime (admin; restart the terminal after)
winget install --id Microsoft.VCRedist.2015+.x64 -e

# verify — should print 2.11.0
convert-venv/Scripts/python.exe -c "import torch; print(torch.__version__)"
```

Reload the Fine tune page and **Serve this run** appears on completed runs.

Six things that are easy to get wrong:

- **Both go at the repo root**, inside the working tree — the backend looks for
  `<repo>/llama.cpp/convert_hf_to_gguf.py` and `<repo>/convert-venv`. Cloned
  as a sibling, they are not found.
- **`peft` is required** — [`build_gguf.py`](training/serve/build_gguf.py)
  merges with it before converting. A venv built from an older copy of the
  command above lacks it; the panel then says so. Fix it in place with
  `uv pip install --python convert-venv/Scripts/python.exe peft accelerate`.
- **`--index-strategy unsafe-best-match` is required.** Without it uv refuses
  `transformers==4.57.6`, because llama.cpp's requirements list a PyTorch index
  first and uv will not cross indexes by default. The install then resolves to
  nothing and the converter fails with `ModuleNotFoundError: transformers`.
- **Never install these into `backend/.venv`.** The converter pins
  `numpy~=1.26.4`, which conflicts with the backend's stack. That is the whole
  reason it is a separate venv.
- **An old Visual C++ runtime breaks torch.** If converting fails with
  `OSError: [WinError 1114] … Error loading "…\torch\lib\c10.dll"`, the
  machine's MSVC runtime is too old for torch 2.11 (for example 14.28, from the
  VS 2019 era). Install the current x64 redistributable with the `winget` line
  above, or from https://aka.ms/vs/17/release/vc_redist.x64.exe. The venv
  itself is fine, so there is nothing to reinstall.
- **It is large** — roughly 208 MB for llama.cpp and 664 MB for the venv, mostly
  CPU torch. Skip it on any machine that only needs to run the app.

Without this the app is fully usable: training, downloading the adapter and
everything outside the Fine tune page work unchanged. Only in-app publishing to
Ollama is unavailable, and the panel says so rather than hiding the reason.

#### Running the shim

Ollama must already be running with the model registered (above). Run from the
**repo root**, not `backend/`:

```powershell
uv run --project backend python -m uvicorn app:app --app-dir training/serve --port 9000
```

- `--project backend` borrows the backend's venv — the shim has no venv of its own.
- `--app-dir training/serve` is what makes `app:app` resolve to [`training/serve/app.py`](training/serve/app.py).

Its settings are read from `backend/.env` (a real environment variable still
wins), so they live in the same file as the backend they serve — no `export`
lines per start:

| Variable | Default | Purpose |
|---|---|---|
| `FINE_TUNED_OLLAMA_MODEL` | `bdd-lora` | The name used in `ollama create` |
| `OLLAMA_BASE_URL` | `http://localhost:11434` | Ollama host |
| `FINE_TUNED_ADAPTER_DIR` | `training/outputs/outputs/bdd-lora` | Where `chat_template.jinja` lives — point this at your run directory |
| `SHIM_TIMEOUT_SECONDS` | `10` | Total budget. Must stay under the backend's 12 s in production; local CPU runs need far more |

Then check it is serving the model as trained — a chat-template mismatch degrades
output silently rather than failing:

```powershell
curl.exe -s localhost:9000/health
```

`chat_template.status` must be `match`. `mismatch` means rebuild the Ollama
model; `unknown` means one side could not be read (Ollama down, or
`FINE_TUNED_ADAPTER_DIR` pointing at the wrong run) and is **not** a pass.

Finally point the backend at it, in `backend/.env`:

```ini
BDD_MODEL_PROVIDER=fine_tuned
FINE_TUNED_MODEL_ENDPOINT=http://localhost:9000/
```

The **Use fine-tuned model** toggle in the app is gated on both the shim
answering and Ollama really having that model loaded; when it is disabled, its
subtitle says which of the two is missing. Full walkthrough — training the
adapter, getting it into Ollama, verifying end to end — is in
[docs/finetune.md](docs/finetune.md); a copy-paste run sheet is in
[docs/commands.md](docs/commands.md).

## Run with Docker (all services)

```powershell
docker compose up
```

Starts frontend, backend, and a local Postgres (`db` service). See `docker-compose.yml`.

## Tests

```powershell
# Backend
cd backend
uv run pytest

# Frontend
cd frontend
pnpm exec vitest
```

## Project layout

- `backend/` — FastAPI app (`app/main.py`), Alembic migrations, pytest suite
- `frontend/` — Next.js 16 app (App Router), Tailwind, vitest
- `training/` — dataset builder, fine-tune scripts, and the serving shim (`training/serve/`)
- `docker-compose.yml` — local all-in-Docker setup
- `cfn/`, `HOW_TO_DEPLOY.md` — deployment artifacts