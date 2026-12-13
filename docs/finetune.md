# Fine-Tune: How It Works

> **In one line:** you upload example Gherkin, the app trains a small model on it
> on a free Kaggle GPU, loads the result into Ollama on your machine, and BDD
> generation can then use that model instead of the general LLM (OpenAI or Anthropic).

**What gets trained:** a small open model (`Qwen2.5-1.5B-Instruct`, 4-bit) learns one
task: **acceptance criteria in, BDD scenarios (JSON) out**. It is the same task
the general LLM already does in the app, but here the model learns from your team's
own examples.

**Where:** UI page `/fine-tune` → [frontend/src/app/fine-tune/page.tsx](frontend/src/app/fine-tune/page.tsx).
The page's sections run top to bottom in the same order as the process: **Data → Train → Evaluate → Start over**.

---

## The flow at a glance

![Fine-tune overview](docs/diagrams/finetune/overview.png)

---

## ① Upload training data

The user drops files into the **Training data** panel. Each file is validated on its own,
so one bad file doesn't fail the batch.

| Format | What it is | What happens |
|---|---|---|
| `.csv` | Spreadsheet authoring: one row per scenario | Converted to `.jsonl` pairs **on upload** |
| `.jsonl` | Ready-made `(AC → scenarios)` chat pairs | Stored as-is |
| `.feature` | Plain Gherkin, with **no** acceptance criteria | Parsed + quality-checked. The AC is invented later (see ②) |

Quality filters reject: missing Given/When/Then, TODO/FIXME text, steps shorter than 8 or longer than 400 characters,
more than 20 scenarios, and files over 20k characters. **The dataset builder applies the same rules**, so anything
the upload accepts will also be used in training.

**Code that runs:**

| Step | File |
|---|---|
| Upload UI | [TrainingDataPanel.tsx](frontend/src/components/training/TrainingDataPanel.tsx) → hook `useUploadTrainingDatasets` in [useTrainingData.ts](frontend/src/lib/hooks/useTrainingData.ts#L45) |
| `POST /api/v1/training/datasets` | [training.py:68](backend/app/api/v1/training.py#L68) `upload_datasets` (size limit of 10 MB) |
| Validate + convert | [training_data_service.py:1282](backend/app/services/training_data_service.py#L1282) `validate_upload` |
| Store + DB row | [training_data_service.py:1336](backend/app/services/training_data_service.py#L1336) `store_dataset` → Supabase Storage + `training_datasets` table |

**Saved to DB:** one `training_datasets` row per accepted file (filename, type, number of pairs or scenarios, storage path).
The file itself goes to **Supabase Storage**; a `.csv` is stored there already converted to `.jsonl`.

---

## ② Train

The user clicks **Train now**. The API creates a `training_runs` row, starts a
**background task**, and returns `202` straight away. The browser then polls the row every 5 s.

The background task runs 4 stages. Each stage calls a script in `training/` **as a subprocess**.
The backend never imports those scripts, because `training/` holds heavy ML dependencies that are kept out of the backend Docker image.

![Training run status](docs/diagrams/finetune/run-status.png)

### 2a. Build the dataset (`building`)

Runs `build_dataset.py --from-uploads --uploads-user <id>`. It turns every uploaded file into a
**training pair** in chat format:

```
system:    BDD_SYSTEM_PROMPT        (the same prompt the app uses at runtime)
user:      acceptance criteria text
assistant: {"scenarios":[{feature, scenario, given, when, then, source_ac_clause}, ...]}
```

- **`.jsonl` / `.csv`** are already complete pairs, so no LLM call is needed.
- **`.feature`** has no AC, so the builder works **backwards**. It asks the general LLM
  *"what acceptance criteria would have produced these scenarios?"* ("back-generation").
  The Gherkin the model learns to write is real; only the AC input is synthetic.
- The **train/holdout split is by file**, not by row. Scenarios from one file are near-duplicates, and splitting by row would leak them across the boundary.
  ⚠️ This is why **at least 2 uploaded files** are needed: one file always goes to the holdout set.
- Output: `training/data/train.jsonl` + `training/data/holdout.jsonl`

### 2b. Push to Kaggle (`training`)

Runs `kaggle_run.py --push`. It uploads the dataset and the training notebook to the user's Kaggle
account and requests a T4 GPU through the API.

### 2c. Train on the GPU (runs on Kaggle, not in the app)

`finetune_bdd.py` (packaged as `finetune_bdd.ipynb`) runs on Kaggle:

1. Loads `Qwen2.5-1.5B-Instruct` in **4-bit** (bitsandbytes NF4)
2. Attaches a **LoRA adapter**: small trainable matrices (r=16) on the attention/MLP layers. The base model stays frozen.
3. Trains for 3 epochs with `transformers.Trainer`
4. **Saves the adapter first**, then scores the holdout: coverage of the AC clauses, duplicate rate, and whether the output parses as valid app JSON

All hyperparameters are in [train_config.yaml](training/config/train_config.yaml).

### 2d. Poll and fetch (`fetching` → `completed`)

The backend runs `kaggle_run.py --status` every 60 s (2 h timeout). When the kernel finishes, it runs `--fetch`,
finds the folder containing `adapter_config.json`, and copies it to `training/outputs/run-<id>/`.
A **Download model** button then serves that folder as a zip.

If the kernel fails, `--fetch` still runs. It matches the log against known failures (no internet, gated model, and so on) and saves a readable reason to the run row.

**Code that runs:**

| Step | File |
|---|---|
| Train UI + polling | [TrainingRunsPanel.tsx](frontend/src/components/training/TrainingRunsPanel.tsx), `useTrainingRuns` / `useStartTrainingRun` in [useTrainingData.ts](frontend/src/lib/hooks/useTrainingData.ts#L194) |
| Pre-check (button enabled?) | [training.py:228](backend/app/api/v1/training.py#L228) `GET /training/readiness` |
| `POST /api/v1/training/runs` | [training.py:286](backend/app/api/v1/training.py#L286) → [training_run_service.py:660](backend/app/services/training_run_service.py#L660) `start_run` |
| **Orchestrator** (all 4 stages) | [training_run_service.py:569](backend/app/services/training_run_service.py#L569) `_execute` |
| 2a Build | [training_run_service.py:386](backend/app/services/training_run_service.py#L386) `_build_dataset` → [training/build_dataset.py](training/build_dataset.py) (`backgenerate` L584, `split_by_origin` L696) |
| 2b Push | [training_run_service.py:430](backend/app/services/training_run_service.py#L430) `_push_to_kaggle` → [training/kaggle_run.py](training/kaggle_run.py) |
| 2c Train (on Kaggle) | [training/finetune_bdd.py](training/finetune_bdd.py) + [train_config.yaml](training/config/train_config.yaml) |
| 2d Poll / Fetch | [training_run_service.py:495](backend/app/services/training_run_service.py#L495) `_await_kernel`, [:536](backend/app/services/training_run_service.py#L536) `_collect_adapter` |
| DB model | [training_run.py](backend/app/models/training_run.py) (status constants) |

**Saved to DB:** one `training_runs` row per run, updated at every stage: status, detail message, train and holdout pair counts,
Kaggle kernel, adapter folder and the full log. The UI polls this row. The adapter files themselves stay on disk, not in the database.

---

## ③ Publish: make the model servable

A LoRA adapter can't be run on its own. It has to be converted and loaded into a model runtime.
**Publish** does this in the background (it is also polled):

1. Checks that the base model (`qwen2.5:1.5b-instruct`) is already pulled in Ollama
2. Converts the adapter to **GGUF** with `llama.cpp/convert_lora_to_gguf.py`, using an isolated `convert-venv`
3. Runs `ollama create <model>`, which combines the base model and the adapter
4. Points the **serving shim** at the new adapter

### What is the serving shim?

A small separate FastAPI app on port 9000 ([training/serve/app.py](training/serve/app.py)). It sits between the backend and Ollama
and does two jobs: it **translates** the backend's request into an Ollama request, and it **guards** what comes back.

```
Backend  ──{acceptance_criteria}──►  Shim :9000  ──chat request──►  Ollama
         ◄──{"scenarios":[...]}────              ◄──raw text──────
```

On each request it:

1. **Translates** the request into an Ollama chat call (`messages`, `temperature 0.2`, JSON schema as `format`)
2. **Caps the output**: at most 2 scenarios per numbered AC (3 minimum, 12 maximum; 5 if the AC isn't numbered). This stops the small model from repeating itself endlessly.
3. **Validates** the answer against the app's BDD schema. Anything invalid or empty returns a `502` with the reason.

It also checks, at startup, that Ollama prompts the model with the **same chat template** used in training. If the template is wrong, the output gets worse with no error. The result (`match` / `mismatch` / `unknown`) is on `GET /health`.

The shim gives up after 10 s, before the backend's 12 s limit, so a failure always comes back with a reason.

**Code that runs:**

| Step | File |
|---|---|
| `POST /training/runs/{id}/serve` | [training.py:365](backend/app/api/v1/training.py#L365) |
| Publish worker | [model_serving_service.py](backend/app/services/model_serving_service.py): `start_publish` L486 → `_publish` L414 → `_convert` L303 → `_register` L333 → `_point_shim_at` L378 |
| Shim | [training/serve/app.py](training/serve/app.py): `/health` L520, `/adapter` L551, `/` (generate) L590 |

**Saved to DB:** the same `training_runs` row gets the publish progress: `serve_status` (`publishing` → `served` or `failed`), a detail message and the served model name.

> Needs one-time operator setup: a local llama.cpp checkout, `convert-venv`, Ollama, and the shim process running.
> `GET /training/serving-readiness` tells the UI what is missing. For the manual steps, see [docs/finetune.md](docs/finetune.md).

---

## ④ Use it: BDD generation with the fine-tuned model

![Runtime path of a fine-tuned generation](docs/diagrams/finetune/runtime.png)

- The toggle is **only enabled if the model is actually served**. `GET /bdd/fine-tuned-status` asks the shim for its model name,
  then asks Ollama whether that model is loaded.
- **No fallback.** If the shim is down, slow (over 12 s), or returns bad JSON, generation **fails with an error**
  rather than switching to the general LLM. This way, output labelled "fine-tuned" really comes from the fine-tuned model.
  It is controlled by `FINE_TUNED_ALLOW_FALLBACK=false` in `.env`.

**Code that runs:**

| Step | File |
|---|---|
| Toggle | [FineTunedToggle.tsx](frontend/src/components/model/FineTunedToggle.tsx), [useFineTunedStatus.ts](frontend/src/lib/hooks/useFineTunedStatus.ts) |
| Status check | [bdd.py:359](backend/app/api/v1/bdd.py#L359) → [fine_tuned_serving.py](backend/app/services/fine_tuned_serving.py) `status()` |
| Provider selection | [bdd_service.py:98](backend/app/services/bdd_service.py#L98) → [factory.py](backend/app/services/bdd_model/factory.py) |
| Call (raises on failure) | [fine_tuned_provider.py](backend/app/services/bdd_model/fine_tuned_provider.py) `generate_bdd` → `_fallback` raises because fallback is off |

---

## ⑤ Evaluate: was it worth it?

These are two panels on the same page. They run the **same AC through both models** and compare the results:

- **Quick comparison**: one ticket or pasted AC, both outputs side by side, nothing saved → `POST /evaluation/compare`
- **Evaluation runs**: a batch over several tickets, saved as a report → `POST /evaluation/runs`

Evaluation always calls the fine-tuned model with **`allow_fallback=False`**, whatever `.env` says, so a failed
call shows up as a failure instead of general-LLM output in the "fine-tuned" column.

**Code:** [evaluation.py](backend/app/api/v1/evaluation.py) (`compare_models` L129, `run_batch_comparison` L219), UI in `components/evaluation/`.

**Saved to DB:** only evaluation runs save anything: one `evaluation_results` row per ticket per model, holding the AC, the generated scenarios,
which model actually answered, latency, and whether it succeeded. Quick comparison saves nothing.

---

## ⑥ Start over

This deletes **everything**: dataset rows and storage objects, runs, adapters in `training/outputs/`, evaluation rows,
the Kaggle dataset and kernels, and the model in Ollama. It is refused (409) while a run is in progress.

**DB:** deletes this user's rows from `training_datasets`, `training_runs` and `evaluation_results`.

**Code:** [WipeTrainingDataPanel.tsx](frontend/src/components/training/WipeTrainingDataPanel.tsx) → [training.py:424](backend/app/api/v1/training.py#L424) → `wipe_all_training_data` in [training_run_service.py](backend/app/services/training_run_service.py#L869).

---

## Some key points

1. **Only one training run at a time, across all users.** `training/data`, the Kaggle dataset, and the kernel are shared resources.
2. **A server restart kills an active run.** On startup, [main.py](backend/app/main.py) calls `abandon_orphaned_runs()`, which marks those runs as failed so they can't block new runs.
3. **Training uses Kaggle's GPU, not ours.** It needs `KAGGLE_USERNAME` and `KAGGLE_KEY` in `.env`, plus a phone-verified Kaggle account.
4. **`training/` is not in the Docker image.** Fine-tuning only works when the backend runs from a full checkout of the repo.
5. **No fallback to the general LLM.** With `FINE_TUNED_ALLOW_FALLBACK=false`, a fine-tuned failure is an error the user sees. The backend log line `bdd_model.generation … effective=… reason=…` says why.

## File cheat-sheet

| Layer | Most important file |
|---|---|
| Page | [frontend/src/app/fine-tune/page.tsx](frontend/src/app/fine-tune/page.tsx) |
| API | [backend/app/api/v1/training.py](backend/app/api/v1/training.py) |
| Upload validation | [backend/app/services/training_data_service.py](backend/app/services/training_data_service.py) |
| **Training orchestrator** | [backend/app/services/training_run_service.py](backend/app/services/training_run_service.py) |
| Publish to Ollama | [backend/app/services/model_serving_service.py](backend/app/services/model_serving_service.py) |
| Dataset builder | [training/build_dataset.py](training/build_dataset.py) |
| Kaggle driver | [training/kaggle_run.py](training/kaggle_run.py) |
| Actual training | [training/finetune_bdd.py](training/finetune_bdd.py) |
| Serving shim | [training/serve/app.py](training/serve/app.py) |
| Runtime use | [backend/app/services/bdd_model/fine_tuned_provider.py](backend/app/services/bdd_model/fine_tuned_provider.py) |

Deeper docs: [docs/finetune.md](docs/finetune.md) (operator setup), [training/README.md](training/README.md) (pipeline details), [training/KAGGLE.md](training/KAGGLE.md) (Kaggle gotchas).