#!/bin/bash
# =============================================================================
# qe-agent — Fine-tuned model server setup. Runs ON the model server instance.
#
# Not run by hand: cfn/deploy-model.sh uploads this to S3 and triggers it via
# SSM Run Command, and the instance's UserData runs it on first boot. It is
# fetched fresh every time, so editing it here and re-running deploy-model.sh
# is how the model server is changed — UserData itself never re-runs.
#
# Idempotent. Each run:
#   1. Makes sure Docker is present (and GPU passthrough, IF the box has one)
#   2. Pulls the model files from S3 into /opt/qe-agent/model
#   3. (Re)starts Ollama and registers the model
#   4. (Re)starts the BDD shim, using the backend image (it has every
#      dependency the shim needs) with training/serve/app.py mounted in
#   5. Checks /health and warms the model into memory
#   6. Times one realistic request and says whether it fits the time budget
# =============================================================================
set -euo pipefail

REGION="ap-south-1"
BASE=/opt/qe-agent
MODEL_DIR="$BASE/model"
BUCKET="$(cat "$BASE/model-bucket")"
NET=qe-model

echo "=== 1. Docker ==="
if ! command -v docker >/dev/null 2>&1; then
  dnf install -y docker
fi
systemctl enable --now docker

# CPU is the default. A GPU is used only if one is actually present, so moving
# to a GPU instance later needs no script change.
GPU_ARGS=()
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
  nvidia-smi --query-gpu=name,memory.total --format=csv,noheader
  if ! docker info 2>/dev/null | grep -qi 'runtimes:.*nvidia'; then
    if ! command -v nvidia-ctk >/dev/null 2>&1; then
      curl -fsSL https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo \
        -o /etc/yum.repos.d/nvidia-container-toolkit.repo
      dnf install -y nvidia-container-toolkit
    fi
    nvidia-ctk runtime configure --runtime=docker
    systemctl restart docker
  fi
  GPU_ARGS=(--gpus all)
  echo "GPU found - Ollama will use it."
else
  echo "No GPU - running on CPU ($(nproc) vCPUs)."
fi

echo "=== 2. Model files from s3://$BUCKET/model/ ==="
mkdir -p "$MODEL_DIR"
aws s3 sync "s3://$BUCKET/model/" "$MODEL_DIR/" --delete --region "$REGION"
# shellcheck disable=SC1091
set -a; . "$MODEL_DIR/model.env"; set +a
: "${FINE_TUNED_OLLAMA_MODEL:?missing from model.env}"
: "${SHIM_TIMEOUT_SECONDS:?missing from model.env}"
: "${OLLAMA_IMAGE:?missing from model.env}"
for f in Modelfile chat_template.jinja shim/app.py; do
  [ -f "$MODEL_DIR/$f" ] || { echo "ERROR: $f missing from s3://$BUCKET/model/"; exit 1; }
done
ls -la "$MODEL_DIR"

docker network create "$NET" >/dev/null 2>&1 || true

echo "=== 3. Ollama ($OLLAMA_IMAGE) ==="
docker pull "$OLLAMA_IMAGE"
docker rm -f qe-ollama >/dev/null 2>&1 || true
# No -p: Ollama is reachable only from the shim, over $NET.
# OLLAMA_KEEP_ALIVE=-1 keeps the model resident, so requests never pay the
# load time out of the 60 s CloudFront budget.
docker run -d --name qe-ollama --restart=always "${GPU_ARGS[@]}" \
  --network "$NET" \
  -e OLLAMA_KEEP_ALIVE=-1 \
  -v qe-ollama-data:/root/.ollama \
  -v "$MODEL_DIR":/model:ro \
  "$OLLAMA_IMAGE"

for i in $(seq 1 60); do
  docker exec qe-ollama ollama list >/dev/null 2>&1 && break
  [ "$i" -eq 60 ] && { echo "ERROR: Ollama did not start"; docker logs --tail 50 qe-ollama; exit 1; }
  sleep 2
done

# -w /model: the Modelfile's FROM ./<file>.gguf resolves against it.
docker exec -w /model qe-ollama ollama create "$FINE_TUNED_OLLAMA_MODEL" -f /model/Modelfile
docker exec qe-ollama ollama list

echo "=== 4. BDD shim ==="
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="$ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com"
IMAGE="$REGISTRY/qe-agent/backend:latest"
aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY"
docker pull "$IMAGE"
docker rm -f qe-shim >/dev/null 2>&1 || true
# The shim finds the backend's schema at <repo>/backend/app/schemas/bdd.py,
# relative to its own path (<repo>/training/serve/app.py). Recreate that layout:
# app.py mounted at /repo/training/serve, /repo/backend -> the image's /app.
docker run -d --name qe-shim --restart=always \
  --network "$NET" \
  -p 9000:9000 \
  -v "$MODEL_DIR/shim":/repo/training/serve:ro \
  -v "$MODEL_DIR":/model:ro \
  -e OLLAMA_BASE_URL=http://qe-ollama:11434 \
  -e FINE_TUNED_OLLAMA_MODEL="$FINE_TUNED_OLLAMA_MODEL" \
  -e FINE_TUNED_ADAPTER_DIR=/model \
  -e SHIM_TIMEOUT_SECONDS="$SHIM_TIMEOUT_SECONDS" \
  -e PYTHONUNBUFFERED=1 \
  --entrypoint sh \
  "$IMAGE" \
  -c 'ln -sfn /app /repo/backend && exec python -m uvicorn app:app --app-dir /repo/training/serve --host 0.0.0.0 --port 9000'

echo "=== 5. Health + warm-up ==="
HEALTH=""
for i in $(seq 1 60); do
  HEALTH=$(curl -s --max-time 5 http://localhost:9000/health || true)
  [ -n "$HEALTH" ] && break
  [ "$i" -eq 60 ] && { echo "ERROR: shim did not start"; docker logs --tail 50 qe-shim; exit 1; }
  sleep 2
done
echo "$HEALTH"
echo "$HEALTH" | grep -q '"status":"match"' \
  || echo "WARNING: chat_template is not \"match\" - check chat_template.jinja was uploaded."

# Loads the model into memory now, so neither the timing test below nor the
# first real user request pays for it. Straight to Ollama: the shim's own
# timeout is too short for a cold load on CPU.
START=$(date +%s)
docker exec qe-ollama ollama run "$FINE_TUNED_OLLAMA_MODEL" "AC1: warm up" >/dev/null 2>&1 || true
echo "warm-up (model load): $(( $(date +%s) - START ))s"
docker exec qe-ollama ollama ps

echo "=== 6. Timing test ==="
# bench.json is built by deploy-model.sh from the backend's real system prompt
# and response schema, so this is the same request the app sends, through the
# shim with its production timeout.
if [ -f "$MODEL_DIR/bench.json" ]; then
  START=$(date +%s)
  CODE=$(curl -s -o /tmp/bench-out.json -w '%{http_code}' --max-time 300 \
    -H 'Content-Type: application/json' --data-binary @"$MODEL_DIR/bench.json" \
    http://localhost:9000/ || echo 000)
  SECS=$(( $(date +%s) - START ))
  SCEN=$(grep -o '"scenario"' /tmp/bench-out.json 2>/dev/null | wc -l || true)
  echo "BENCH: HTTP $CODE in ${SECS}s, $SCEN scenarios (shim limit ${SHIM_TIMEOUT_SECONDS}s, CloudFront 60s)"
  if [ "$CODE" = "200" ] && [ "$SECS" -le 40 ]; then
    echo "BENCH VERDICT: FITS - comfortable margin under the time limit."
  elif [ "$CODE" = "200" ]; then
    echo "BENCH VERDICT: TIGHT - fits now, but longer tickets will likely time out."
    echo "               Consider ModelInstanceType=c7i.4xlarge."
  else
    head -c 300 /tmp/bench-out.json 2>/dev/null; echo
    echo "BENCH VERDICT: TOO SLOW - did not finish within ${SHIM_TIMEOUT_SECONDS}s."
    echo "               Try ModelInstanceType=c7i.4xlarge, or switch generation to async."
  fi
else
  echo "No bench.json uploaded - skipped."
fi

docker image prune -f >/dev/null 2>&1 || true
echo "Model server ready: shim on :9000, model $FINE_TUNED_OLLAMA_MODEL"
