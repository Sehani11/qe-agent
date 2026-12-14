# qe-agent — Deploy Guide (EC2)

End-to-end guide for deploying qe-agent to AWS from a Windows + Git Bash environment.

## What gets created

| Resource | Service |
|---|---|
| 1× t3.small EC2 + 20 GB gp3 | EC2 + EBS |
| 1× Elastic IP (always allocated) | VPC |
| 2× ECR repositories (backend + frontend images) | ECR |
| 1× SSM Parameter Store (SecureStrings) | SSM |
| VPC + 1 public subnet + IGW + SG | VPC |

> Database (Supabase Postgres), Pinecone, Jira, GitHub, Confluence, and the LLM provider are external services — not part of this stack. Their credentials live in `.env` and are mirrored into SSM by the setup script.

---

## Prerequisites

- **AWS CLI v2** ([download for Windows](https://awscli.amazonaws.com/AWSCLIV2.msi))
- **Docker Desktop** (must be running before any deploy script)
- **Git Bash** (comes with Git for Windows)
- An AWS account with permissions to create IAM users (root or admin user for first-time bootstrap)

> The project includes a `.gitattributes` that should keep LF line endings on shell scripts. If you see `Parameter name must be a fully qualified name` or similar weirdness, run `sed -i 's/\r//' cfn/*.sh`.

---

## Step 1 — Install AWS CLI

Run `AWSCLIV2.msi`, then in Git Bash:

```bash
export PATH="$PATH:/c/Program Files/Amazon/AWSCLIV2"
echo 'export PATH="$PATH:/c/Program Files/Amazon/AWSCLIV2"' >> ~/.bashrc
aws --version       # aws-cli/2.x.x ...
```

## Step 2 — Get an IAM access key

If this is the first time deploying to this AWS account, create an IAM user with `AdministratorAccess` (Console → IAM → Users → Create user). Copy the access key ID and secret.

Open the project's root `.env` and add the AWS keys (the rest of the file should already have your service tokens — see `.env.example`):

```
AWS_CLI_ACCESS_KEY_ID=AKIA...
AWS_CLI_SECRET_ACCESS_KEY=...
AWS_CLI_REGION=ap-south-1
AWS_CLI_OUTPUT=json
```

Then run:

```bash
bash cfn/configure-aws.sh
```

This populates `~/.aws/credentials` + `~/.aws/config` and prints `aws sts get-caller-identity` to confirm.

## Step 3 — Start Docker Desktop

Wait until it shows **Engine running**.

```bash
docker info     # should print server info, not an error
```

## Step 5 — Deploy

The deploy is split into separate scripts so you only re-run what changed:

```bash
# 1. One-time AWS setup + EC2/VPC/ECR
bash cfn/setup-infra.sh

# 2. Build & push backend image, deploy frontend to Amplify
bash cfn/deploy.sh
```

Or use the all-in-one wrapper for first-time deploys:

```bash
bash cfn/bootstrap.sh    # = setup-infra.sh + deploy.sh
```

### When to use which script

| Script | Run it when… |
|---|---|
| `cfn/setup-infra.sh` | First deploy, or after editing `qe-agent.yaml`, or to rotate the `.env` → SSM secrets |
| `cfn/deploy-backend.sh` | After any change in `backend/` |
| `cfn/deploy-frontend.sh` | After any change in `frontend/` |
| `cfn/deploy.sh` | Both at once |
| `cfn/deploy-model.sh` | Shipping a fine-tuned model run to the model server (see *Fine-tuned BDD model*) |
| `cfn/bootstrap.sh` | First-time deploy (just calls setup-infra + deploy) |

### `cfn/setup-infra.sh` — what it does (idempotent)

| Phase | What happens |
|---|---|
| A | Creates IAM user `qe-agent-deploy` (skipped if exists), attaches AdminAccess |
| A2 | Creates new access key, writes to `aws-credentials.txt` + `.env` |
| B | Mirrors backend env vars from `.env` → `/qe-agent/env/*` (SSM SecureString) |
| C | If a previous CFN stack is `ROLLBACK_COMPLETE` or `DELETE_FAILED`, deletes it first |
| D | Deploys the CloudFormation stack: VPC, subnet, EC2 + Elastic IP, ECR repo, IAM role |

### `cfn/deploy-backend.sh` — what it does

| Step | What it does |
|---|---|
| 1 | Reads stack outputs (instance ID, public IP, ECR registry) |
| 2 | Builds the backend Docker image (`--platform linux/amd64`) and pushes to ECR |
| 3 | Triggers `/opt/qe-agent/run.sh` on the EC2 via SSM Run Command — pulls new image, refreshes env from SSM, restarts container |
| 4 | Smoke-tests `http://<elastic-ip>/health` (or `/docs`) |

### `cfn/deploy-frontend.sh` — what it does

| Step | What it does |
|---|---|
| 1 | Reads `BackendApiUrl` + `BackendPublicIp` from CFN outputs, Supabase vars from `.env` |
| 2 | Builds the Next.js Docker image (`--platform linux/amd64`) with `NEXT_PUBLIC_*` vars baked in via `--build-arg` |
| 3 | Pushes the image to ECR (`qe-agent/frontend:latest`) |
| 4 | Triggers `/opt/qe-agent/run-frontend.sh` on the EC2 via SSM Run Command — pulls new image, restarts container on port 80 |
| 5 | Smoke-tests `http://<elastic-ip>` |

---

## How env vars flow

| Type | Example | Source | Lands in |
|---|---|---|---|
| AWS CLI creds | `AWS_CLI_ACCESS_KEY_ID` | root `.env` | `~/.aws/credentials` (your laptop only) |
| Frontend (`NEXT_PUBLIC_*`) | `NEXT_PUBLIC_API_URL` | CFN output + `.env` → `--build-arg` at `docker build` | baked into the Next.js bundle inside the Docker image |
| Backend env | `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `SUPABASE_*`, etc. | root `.env` → SSM `/qe-agent/env/*` (SecureString) | loaded by `/opt/qe-agent/run-backend.sh` at container start |

The deployed backend container **never sees your local `.env`** directly — it reads from SSM at start. Local and cloud are kept fully separate.

To **rotate a secret**: edit `.env`, re-run `bash cfn/setup-infra.sh` (re-syncs SSM), then `bash cfn/deploy-backend.sh` (restarts the container with the new env).

---

## Useful commands after deployment

```bash
# Open a shell on the EC2 instance (no SSH key needed — uses SSM Session Manager)
INSTANCE_ID=$(aws cloudformation describe-stacks --stack-name qe-agent \
  --region ap-south-1 \
  --query "Stacks[0].Outputs[?OutputKey=='BackendInstanceId'].OutputValue" \
  --output text)
aws ssm start-session --target "$INSTANCE_ID" --region ap-south-1

# Once on the instance
sudo docker ps                              # is the backend container running?
sudo docker logs -f qe-agent-backend        # tail logs
sudo /opt/qe-agent/run.sh                   # force a redeploy (pulls latest image)

# Get the public API URL
aws cloudformation describe-stacks --stack-name qe-agent --region ap-south-1 \
  --query "Stacks[0].Outputs[?OutputKey=='BackendApiUrl'].OutputValue" --output text

# Stop the instance (keeps EIP + EBS allocated, no compute charges)
INSTANCE_ID=$(aws cloudformation describe-stacks --stack-name qe-agent \
  --region ap-south-1 \
  --query "Stacks[0].Outputs[?OutputKey=='BackendInstanceId'].OutputValue" \
  --output text)
aws ec2 stop-instances  --instance-ids "$INSTANCE_ID" --region ap-south-1
aws ec2 start-instances --instance-ids "$INSTANCE_ID" --region ap-south-1
```

> The Elastic IP keeps the same public IP across stop/start — your Amplify frontend's `NEXT_PUBLIC_API_URL` stays valid.

---

## Fine-tuned BDD model (optional model server)

The fine-tuned model runs on its **own CPU instance** (`c7i.2xlarge` by default, running
Ollama + the BDD shim), not on the backend box. It is off by default; nothing below
changes the stack until you enable it. It uses the standard On-Demand quota, so no
quota request is needed.

```
browser ─► CloudFront (60 s limit) ─► backend EC2 :8000 ─► model EC2 :9000 (private IP)
                                                            shim ─► Ollama (Docker network only)
```

**The time limit:** every `/api/*` call goes through CloudFront, whose origin read timeout
is 60 s. In the cloud the backend timeout is 55 s and the shim's is 50 s (set by the
scripts, not by `.env`). `deploy-model.sh` ends with a **timing test**: one realistic
three-AC request, the same payload the app sends. It prints one of:

| Verdict | Meaning | Do |
|---|---|---|
| `FITS` | ≤ 40 s | Nothing |
| `TIGHT` | 41–50 s | Longer tickets will time out: `MODEL_INSTANCE_TYPE=c7i.4xlarge bash cfn/setup-infra.sh`, then re-run `deploy-model.sh` |
| `TOO SLOW` | > 50 s | Same as above; if `c7i.4xlarge` is also too slow, generation must become async (job + polling) |

**Deploy it:**

```bash
# 1. Create the model server, model bucket and security group
ENABLE_MODEL_SERVER=true bash cfn/setup-infra.sh

# 2. Backend image must exist in ECR (the shim runs from it)
bash cfn/deploy-backend.sh

# 3. Upload the merged GGUF + Modelfile + chat_template.jinja, start Ollama + shim,
#    and run the timing test (read the BENCH VERDICT line)
bash cfn/deploy-model.sh training/outputs/run-6

# 4. Point the backend at the model server's private IP
bash cfn/deploy-backend.sh
```

**Prepare the run folder first.** Nothing is converted on the server, so the folder you
pass to `deploy-model.sh` must already contain exactly these three files (see
`docs/commands.md` §6 for producing the GGUF):

| File | Notes |
|---|---|
| `<name>.gguf` | The **merged** model (e.g. `bdd-lora-v2-q8_0.gguf`, ~1.6 GB). Exactly **one** `.gguf` may be in the folder |
| `Modelfile` | The single line `FROM ./<name>.gguf`, matching the GGUF's file name |
| `chat_template.jinja` | Comes with the Kaggle run output (`python training/kaggle_run.py --fetch`) |

A conversion run usually leaves a second, small GGUF next to the merged one (e.g.
`bdd-lora-v2-f16.gguf`, ~35 MB, the LoRA adapter on its own). The script refuses a
folder with two GGUFs, and the adapter is not a model Ollama can serve, so stage a
clean folder holding only the three files:

```bash
SRC=<folder the run was converted in>/training/outputs/run-6
mkdir -p training/outputs/run-6
for f in bdd-lora-v2-q8_0.gguf Modelfile chat_template.jinja; do
  ln "$SRC/$f" training/outputs/run-6/ 2>/dev/null || cp "$SRC/$f" training/outputs/run-6/
done
ls training/outputs/run-6    # exactly: one .gguf, Modelfile, chat_template.jinja
```

`ln` makes a hardlink (no extra disk space) when both folders are on the same drive;
otherwise it falls back to a copy. `training/outputs/` is git-ignored, so this is never
committed. The upload uses `aws s3 sync --delete`, so the bucket ends up holding only
this run.

To ship a new run, stage its folder the same way and repeat steps 3 and 4.

**Stop it between demos.** It is billed per hour while it runs (more than the backend's
`t3.small`); the backend keeps working without it.

```bash
MODEL_ID=$(aws cloudformation describe-stacks --stack-name qe-agent --region ap-south-1 \
  --query "Stacks[0].Outputs[?OutputKey=='ModelServerInstanceId'].OutputValue" --output text)
aws ec2 stop-instances  --instance-ids "$MODEL_ID" --region ap-south-1
aws ec2 start-instances --instance-ids "$MODEL_ID" --region ap-south-1   # containers restart on boot
```

While it is stopped, a session with *Use fine-tuned model* on fails after the 55 s
timeout (or falls back to the general LLM if `FINE_TUNED_ALLOW_FALLBACK=true`).

**Logs:** `aws ssm start-session --target "$MODEL_ID" --region ap-south-1`, then
`sudo docker logs -f qe-shim` / `sudo docker logs -f qe-ollama`.

**Remove it:** empty the bucket (`aws s3 rm s3://qe-agent-prod-models-<account-id> --recursive`),
then `ENABLE_MODEL_SERVER=false bash cfn/setup-infra.sh`.

---

## Cost-saving strategy

| Mode | Data preserved? |
|---|---|
| **Fully running** | yes |
| **EC2 stopped** (EIP + EBS still allocated) | yes |
| **`cfn/teardown.sh`** | SSM secrets are wiped, but `.env` still has them — re-run setup-infra.sh restores |

**Pause / resume** with `cfn/power.sh` (stops compute billing; data, IPs and config are kept, containers restart on boot):

```bash
bash cfn/power.sh status                 # state of backend + model server
bash cfn/power.sh stop                   # stop both (waits until stopped)
bash cfn/power.sh start                  # start both (waits until running)
bash cfn/power.sh stop model             # stop only the model server (the expensive one)
bash cfn/power.sh start backend          # targets: all (default) | backend | model
```

While stopped you still pay for EBS (50 GB), the Elastic IP, ECR images and the model bucket — a few dollars a month.

For demos: deploy once with `bootstrap.sh`, `power.sh stop` between sessions, `power.sh start` before each demo.

For long breaks: full teardown is cheapest. Re-running `bootstrap.sh` will pull from your `.env` again.

---

## Frontend alternatives

### Option A — Vercel

If AWS-only isn't a hard requirement, Vercel handles Next.js SSR with zero config. Outside the scope of this guide.

---

## Adding a new backend env var

1. Add it to `.env` and `.env.example`.
2. Add the key name to `BACKEND_ENV_KEYS` in `cfn/setup-infra.sh`.
3. Re-run `bash cfn/setup-infra.sh` (syncs SSM).
4. Re-run `bash cfn/deploy-backend.sh` (restarts container with new env).

---

## Troubleshooting

| Problem | Fix |
|---|---|
| `aws: command not found` | Add `/c/Program Files/Amazon/AWSCLIV2` to PATH (Step 1) |
| `Invalid value for key: newline/carriage return` | `sed -i 's/\r//' cfn/*.sh` — VS Code added CRLFs |
| `Parameter name must be a fully qualified name` (SSM) | MSYS path conversion — scripts now `export MSYS_NO_PATHCONV=1`, but if it still happens run `sed -i 's/\r//' cfn/*.sh` |
| `InvalidClientTokenId` from any AWS call | The IAM access key in `.env` is dead. Either re-create one via Console → IAM → Users → qe-agent-deploy → Security credentials, paste into `.env`, then `bash cfn/configure-aws.sh`; or use root creds and re-run `bash cfn/setup-infra.sh` (it will rotate the key) |
| `frontend/out/ was not created` after `npm run build` | Add `output: "export"` to `next.config.ts` — see Step 3 |
| Server Components error during `npm run build` | You have code that needs SSR. Either convert to client components (`"use client"`) or use [Option B](#option-b--amplify-with-git-connection-full-nextjs-compute) |
| Smoke test fails — API returns 502 / no response | SSH onto the instance (`aws ssm start-session ...`), check `sudo docker ps` and `sudo docker logs qe-agent-backend`. Most often: missing env var → app crash on startup. Check `cat /opt/qe-agent/.env` |
| `An error occurred (ParameterNotFound)` during run.sh | A required SSM key wasn't synced. Edit `.env`, re-run `bash cfn/setup-infra.sh`, then `bash cfn/deploy-backend.sh` |
| Image runs but with `exec format error` in the container | Image was built for arm64. `deploy-backend.sh` already passes `--platform linux/amd64` — re-run it from a fresh shell |
| Browser shows old JS after redeploy | Hard refresh: Ctrl+Shift+R (Amplify caches aggressively) |
| `deploy-model.sh`: `expected exactly one .gguf in training/outputs/run-6, found 0` | The run folder doesn't exist in this checkout, or holds no GGUF. Stage it — see *Prepare the run folder* under *Fine-tuned BDD model* |
| `deploy-model.sh`: `... found 2` | The LoRA-only `*-f16.gguf` sits next to the merged one. Keep only the GGUF named in `Modelfile` |
| `deploy-model.sh`: `Modelfile must be the single line: FROM ./<name>.gguf` | Rewrite `Modelfile` to `FROM ./<exact gguf file name>` |
| `deploy-model.sh`: `model server ... is 'stopped'` | `aws ec2 start-instances --instance-ids "$MODEL_ID" --region ap-south-1`, wait ~1 min, re-run |
| Local shim: `[Errno 10048] ... bind on address ('127.0.0.1', 9000)` | An older shim still holds port 9000. In PowerShell: `Get-NetTCPConnection -LocalPort 9000 -State Listen` → `Stop-Process -Id <OwningProcess>` |
| Mixed-content error in browser console | Amplify is HTTPS, EC2 is HTTP. Fix: put a CloudFront distribution in front of the EC2 (custom: not in this template), or add a custom domain + ACM cert. For demos the browser will warn but allow API calls if both are http (use the http://< amplifyapp.com>... URL — or just the EIP directly) |

---

## Teardown — `NUKE` (delete everything)

```bash
bash cfn/teardown.sh
```

Type `NUKE` (case sensitive) to confirm.

| # | What gets deleted |
|---|---|
| 1 | Amplify app `qe-agent-frontend` |
| 2 | ECR repo `qe-agent/backend` (force, with all images) |
| 3 | All `/qe-agent/*` SSM parameters |
| 4 | CloudFormation stack (EC2, EIP, VPC, ECR, IAM role) |
| 5 | CloudWatch log groups under `/aws/qe-agent` |
| 6 | IAM user `qe-agent-deploy` (incl. all access keys + policies) |
| 7 | Local `aws-credentials.txt` |

> Your `.env` file is untouched. The `AWS_CLI_*` keys in `.env` will be invalid after the nuke.

### Verify the nuke

```bash
bash cfn/verify-teardown.sh
```

Walks every resource type and prints `[OK]` or `[LEFT]`. Exits 0 if clean.

### Redeploy after a nuke

You no longer have an IAM key. Two options:

1. **AWS Console**: log in as root, IAM → Users → Create user `qe-agent-deploy` with `AdministratorAccess`, generate an access key. Paste into `.env`. Then:
   ```bash
   bash cfn/configure-aws.sh
   bash cfn/bootstrap.sh
   ```

2. **Use root creds temporarily**: put your root account's access key into `.env` `AWS_CLI_*`, run `bash cfn/configure-aws.sh`, then `bash cfn/bootstrap.sh` will create the `qe-agent-deploy` user fresh and switch to it. Remove the root key from `.env` afterwards.

---

## Script reference

| Script | Purpose |
|---|---|
| `cfn/configure-aws.sh` | Read `AWS_CLI_*` from `.env` → set up `~/.aws/credentials` |
| `cfn/setup-infra.sh` | One-time AWS infra setup: IAM user, SSM env sync, CFN stack |
| `cfn/deploy-backend.sh` | Build + push backend image to ECR, redeploy via SSM Run Command |
| `cfn/deploy-frontend.sh` | Build Next.js static export, zip, push to AWS Amplify Hosting |
| `cfn/deploy.sh` | Wrapper that runs deploy-backend + deploy-frontend |
| `cfn/deploy-model.sh [run dir]` | Upload a merged GGUF run to the model bucket, (re)start Ollama + shim on the model server, run the timing test (default run dir: `training/outputs/run-6`) |
| `cfn/bootstrap.sh` | All-in-one wrapper: setup-infra + deploy |
| `cfn/power.sh {stop\|start\|status} [all\|backend\|model]` | Pause / resume the EC2 instances to save cost |
| `cfn/teardown.sh` | NUKE — delete everything (requires typing `NUKE`) |
| `cfn/verify-teardown.sh` | Lists any qe-agent resources still on AWS — exit 0 if clean |
| `cfn/qe-agent.yaml` | The CloudFormation template (VPC, EC2 + EIP, ECR, IAM) |
