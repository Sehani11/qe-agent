#!/usr/bin/env bash
# =============================================================================
# qe-agent — Fine-tuned BDD model deploy (re-runnable)
#
# Ships a merged GGUF to the model server and (re)starts Ollama + the shim:
#   1. Uploads <run dir>/*.gguf, Modelfile, chat_template.jinja,
#      training/serve/app.py, a timing-test request and
#      cfn/model-server/run-model.sh to S3
#   2. Runs run-model.sh on the model server via SSM Run Command, which ends
#      with a timing test: does one realistic request fit the 60 s budget?
#
# Prerequisites:
#   - Stack deployed with the model server on:
#       ENABLE_MODEL_SERVER=true bash cfn/setup-infra.sh
#   - The backend image pushed at least once (the shim runs from it):
#       bash cfn/deploy-backend.sh
#   - uv + backend/.venv (to build the timing-test request from the backend's
#     real system prompt and schema)
#   - A run folder containing ONE merged *.gguf, a Modelfile
#     ("FROM ./<name>.gguf") and chat_template.jinja — see docs/commands.md §6.
#
# Afterwards, run `bash cfn/deploy-backend.sh` once so the backend points at
# the model server (it writes FINE_TUNED_MODEL_ENDPOINT to SSM).
#
# Run from the project root:
#   bash cfn/deploy-model.sh [run dir]      (default: training/outputs/run-6)
# =============================================================================
set -e
sed -i 's/\r//' "$0" 2>/dev/null || true
export MSYS_NO_PATHCONV=1
# AWS CLI on Windows prints via cp1252; remote output (e.g. Ollama spinners)
# holds characters it cannot encode, which aborts the CLI mid-deploy.
export PYTHONUTF8=1 PYTHONIOENCODING=utf-8
export MSYS2_ARG_CONV_EXCL='*'
export AWS_PAGER=""

REGION="ap-south-1"
STACK_NAME="qe-agent"
ENV_FILE="$(dirname "$0")/../.env"
RUN_DIR="${1:-training/outputs/run-6}"

# Ollama version verified to load this GGUF (Modelfile is a bare FROM, no
# ADAPTER/TEMPLATE). Pinned so a new upstream release can't change serving
# behaviour under a demo; bump deliberately.
# 0.32.0 hangs in llama-server's warm-up on c7i (AMX CPU) and never finishes
# loading; 0.40.19 loads this GGUF in ~4 s there (verified 2026-12-13).
OLLAMA_IMAGE="ollama/ollama:0.40.19"

# Must stay under the backend's cloud FINE_TUNED_MODEL_TIMEOUT_SECONDS (set by
# deploy-backend.sh), which must stay under CloudFront's 60 s origin timeout.
SHIM_TIMEOUT_SECONDS=50

read_env() {
  [ -f "$ENV_FILE" ] || { echo ""; return; }
  grep -E "^$1=" "$ENV_FILE" | head -1 | cut -d'=' -f2- | tr -d '\r'
}
stack_output() {
  aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text 2>/dev/null || true
}

echo ""
echo "============================================================"
echo "  qe-agent — Fine-tuned model deploy"
echo "============================================================"

# ── 0. Checks ────────────────────────────────────────────────────────────────
echo ""
echo "=== Step 0: Checks ==="
BUCKET=$(stack_output ModelBucketName)
INSTANCE_ID=$(stack_output ModelServerInstanceId)
if [ -z "$BUCKET" ] || [ "$BUCKET" = "None" ] || [ -z "$INSTANCE_ID" ] || [ "$INSTANCE_ID" = "None" ]; then
  echo "ERROR: the stack has no model server. Enable it first:"
  echo "         ENABLE_MODEL_SERVER=true bash cfn/setup-infra.sh"
  exit 1
fi

shopt -s nullglob
GGUFS=("$RUN_DIR"/*.gguf)
shopt -u nullglob
if [ "${#GGUFS[@]}" -ne 1 ]; then
  echo "ERROR: expected exactly one .gguf in $RUN_DIR, found ${#GGUFS[@]}."
  exit 1
fi
for f in Modelfile chat_template.jinja; do
  [ -f "$RUN_DIR/$f" ] || { echo "ERROR: $RUN_DIR/$f not found."; exit 1; }
done
GGUF_NAME=$(basename "${GGUFS[0]}")
if ! tr -d '\r' < "$RUN_DIR/Modelfile" | grep -qx "FROM ./$GGUF_NAME"; then
  echo "ERROR: $RUN_DIR/Modelfile must be the single line: FROM ./$GGUF_NAME"
  exit 1
fi

MODEL_NAME=$(read_env FINE_TUNED_OLLAMA_MODEL)
MODEL_NAME="${MODEL_NAME:-bdd-lora-v2}"

STATE=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --region "$REGION" \
  --query 'Reservations[0].Instances[0].State.Name' --output text)
if [ "$STATE" != "running" ]; then
  echo "ERROR: model server $INSTANCE_ID is '$STATE'. Start it first:"
  echo "         aws ec2 start-instances --instance-ids $INSTANCE_ID --region $REGION"
  exit 1
fi

echo "  Run dir   : $RUN_DIR ($GGUF_NAME)"
echo "  Model     : $MODEL_NAME"
echo "  Bucket    : $BUCKET"
echo "  Instance  : $INSTANCE_ID ($STATE)"

# ── 1. Upload ────────────────────────────────────────────────────────────────
echo ""
echo "=== Step 1: Uploading model files to s3://$BUCKET/model/ ==="
# sync skips an unchanged 1.6 GB GGUF on re-runs; --delete only touches files
# matching the include filters, so the shim and model.env uploaded below stay.
aws s3 sync "$RUN_DIR" "s3://$BUCKET/model/" --region "$REGION" --delete \
  --exclude "*" --include "*.gguf" --include "Modelfile" --include "chat_template.jinja"

# Relative path inside the (gitignored) training/outputs, not /tmp: the Python
# below is a Windows process under Git Bash and cannot open MSYS /tmp paths.
mkdir -p training/outputs
STAGE=$(mktemp -d training/outputs/.deploy-model.XXXXXX)
trap 'rm -rf "$STAGE"' EXIT
# LF line endings: these run/are parsed on Linux, and a Windows checkout may
# have converted them to CRLF.
tr -d '\r' < cfn/model-server/run-model.sh > "$STAGE/run-model.sh"
tr -d '\r' < training/serve/app.py > "$STAGE/app.py"
printf 'FINE_TUNED_OLLAMA_MODEL=%s\nSHIM_TIMEOUT_SECONDS=%s\nOLLAMA_IMAGE=%s\n' \
  "$MODEL_NAME" "$SHIM_TIMEOUT_SECONDS" "$OLLAMA_IMAGE" > "$STAGE/model.env"

# Timing-test request: the payload FineTunedModelProvider actually sends (real
# system prompt + response schema), on a typical three-clause ticket. The
# system prompt is a large share of the work on CPU, so a bare prompt would
# under-measure.
(cd backend && uv run python - "../$STAGE/bench.json" <<'PY'
import json, sys
from app.services.bdd_service import BDD_SYSTEM_PROMPT, BDDGenerateResponse
payload = {
    "acceptance_criteria": (
        "AC1: A registered user can log in with a valid email and password.\n"
        "AC2: An invalid password shows an error message and the user stays on the login page.\n"
        "AC3: After five failed attempts the account is locked for 15 minutes."
    ),
    "system_prompt": BDD_SYSTEM_PROMPT,
    "response_format": BDDGenerateResponse.model_json_schema(),
}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(payload, f)
PY
) || { echo "ERROR: could not build the timing-test request (is backend/.venv set up?)"; exit 1; }

aws s3 cp "$STAGE/app.py"       "s3://$BUCKET/model/shim/app.py" --region "$REGION"
aws s3 cp "$STAGE/model.env"    "s3://$BUCKET/model/model.env"   --region "$REGION"
aws s3 cp "$STAGE/bench.json"   "s3://$BUCKET/model/bench.json"  --region "$REGION"
aws s3 cp "$STAGE/run-model.sh" "s3://$BUCKET/run-model.sh"      --region "$REGION"

# ── 2. Run setup on the model server ─────────────────────────────────────────
echo ""
echo "=== Step 2: Running run-model.sh on $INSTANCE_ID via SSM ==="
CMD_ID=$(aws ssm send-command \
  --region "$REGION" \
  --instance-ids "$INSTANCE_ID" \
  --document-name "AWS-RunShellScript" \
  --comment "qe-agent model deploy" \
  --timeout-seconds 600 \
  --parameters "{\"executionTimeout\":[\"3600\"],\"commands\":[\"aws s3 cp s3://$BUCKET/run-model.sh /opt/qe-agent/run-model.sh --region $REGION && bash /opt/qe-agent/run-model.sh 2>&1\"]}" \
  --query 'Command.CommandId' --output text)
echo "  SSM Command ID: $CMD_ID"
echo "  First run pulls a few GB of images and loads the model, so allow up to"
echo "  ~15 minutes."

STATUS="Pending"
for i in $(seq 1 180); do
  STATUS=$(aws ssm get-command-invocation \
    --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" \
    --query 'Status' --output text 2>/dev/null || echo "Pending")
  case "$STATUS" in
    Success|Failed|Cancelled|TimedOut) break ;;
    *) printf "  %ss — %s\r" "$((i * 10))" "$STATUS"; sleep 10 ;;
  esac
done
echo ""

# SSM keeps only the last 24,000 characters of output — the tail is what matters.
OUTPUT=$(aws ssm get-command-invocation \
  --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" \
  --query 'StandardOutputContent' --output text)
echo "$OUTPUT" | tail -n 25

if [ "$STATUS" != "Success" ]; then
  echo ""
  echo "  SSM command $STATUS. Error output:"
  aws ssm get-command-invocation \
    --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" \
    --query 'StandardErrorContent' --output text | tail -n 25
  exit 1
fi

PRIVATE_IP=$(stack_output ModelServerPrivateIp)
echo ""
echo "========================================================"
echo "  Model deployed: $MODEL_NAME on $INSTANCE_ID"
echo "========================================================"
echo ""
echo "  Shim (private) : http://$PRIVATE_IP:9000/"
echo ""
echo "$OUTPUT" | grep -E '^(BENCH|warm-up)' | sed 's/^/  /' || true
echo ""
echo "  Next — point the backend at it (only needed once, or after the"
echo "  model server is replaced):"
echo "    bash cfn/deploy-backend.sh"
echo ""
echo "  Logs:"
echo "    aws ssm start-session --target $INSTANCE_ID --region $REGION"
echo "    # then: sudo docker logs -f qe-shim   /   sudo docker logs -f qe-ollama"
echo ""
echo "  Stop it between demos (stops compute charges; EBS still billed):"
echo "    aws ec2 stop-instances --instance-ids $INSTANCE_ID --region $REGION"
echo "  Containers restart on their own when it is started again."
echo "========================================================"
