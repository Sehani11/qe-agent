#!/usr/bin/env bash
# =============================================================================
# qe-agent — Pause / resume the EC2 instances to save cost
#
# Two instances: the app box (backend + frontend containers, behind
# CloudFront) and the optional model server (Ollama + BDD shim).
# Stopping an instance halts compute billing; EBS, the Elastic IP, ECR, the
# model bucket and all config stay as they are. Containers restart on boot,
# so no redeploy is needed after `start`.
#
# Run from the project root:
#   bash cfn/power.sh stop   [all|backend|model]   (default: all)
#   bash cfn/power.sh start  [all|backend|model]
#   bash cfn/power.sh status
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

ACTION="${1:-}"
TARGET="${2:-all}"

usage() {
  echo "Usage: bash cfn/power.sh {stop|start|status} [all|backend|model]"
  exit 1
}

stack_output() {
  aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text 2>/dev/null || true
}

clean_id() { [ "$1" = "None" ] && echo "" || echo "$1"; }

state_of() {
  aws ec2 describe-instances --instance-ids "$1" --region "$REGION" \
    --query 'Reservations[0].Instances[0].State.Name' --output text
}

case "$ACTION" in stop|start|status) ;; *) usage ;; esac
case "$TARGET" in all|backend|model) ;; *) usage ;; esac

if ! aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" >/dev/null 2>&1; then
  echo "ERROR: stack '$STACK_NAME' not found in $REGION. Nothing to pause."
  exit 1
fi

BACKEND_ID=$(clean_id "$(stack_output BackendInstanceId)")
MODEL_ID=$(clean_id "$(stack_output ModelServerInstanceId)")

declare -a NAMES IDS
add() { if [ -n "$2" ]; then NAMES+=("$1"); IDS+=("$2"); fi; }
case "$TARGET" in
  all)     add "app (backend+frontend)" "$BACKEND_ID"; add model "$MODEL_ID" ;;
  backend) add "app (backend+frontend)" "$BACKEND_ID" ;;
  model)
    [ -n "$MODEL_ID" ] || { echo "Model server is not enabled in this stack."; exit 0; }
    add model "$MODEL_ID" ;;
esac
[ "$ACTION" = "status" ] && { NAMES=(); IDS=(); add "app (backend+frontend)" "$BACKEND_ID"; add model "$MODEL_ID"; }

if [ "${#IDS[@]}" -eq 0 ]; then
  echo "No instances found in stack outputs."
  exit 1
fi

print_status() {
  for i in "${!IDS[@]}"; do
    printf "  %-24s %-20s %s\n" "${NAMES[$i]}" "${IDS[$i]}" "$(state_of "${IDS[$i]}")"
  done
}

case "$ACTION" in
  status)
    print_status
    ;;
  stop)
    echo "Stopping: ${NAMES[*]}"
    aws ec2 stop-instances --instance-ids "${IDS[@]}" --region "$REGION" >/dev/null
    aws ec2 wait instance-stopped --instance-ids "${IDS[@]}" --region "$REGION"
    print_status
    echo "Site is offline (CloudFront returns 502/504). Compute billing paused. EBS, Elastic IP, ECR and S3 are still billed (a few \$/month)."
    ;;
  start)
    echo "Starting: ${NAMES[*]}"
    aws ec2 start-instances --instance-ids "${IDS[@]}" --region "$REGION" >/dev/null
    aws ec2 wait instance-running --instance-ids "${IDS[@]}" --region "$REGION"
    print_status
    echo "Running. Containers restart on boot; allow 1–2 minutes before the app responds."
    ;;
esac
