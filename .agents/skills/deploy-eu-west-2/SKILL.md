---
name: deploy-eu-west-2
description: >-
  Deploys the Polymarket Bot Telegram Alert Java 25 Lambda base stack, S3 .zip artifact,
  and Lambda function stack to AWS region eu-west-2 (London). Use when asked to deploy,
  release, update, or verify telegram-alert-lambda in eu-west-2.
---

# Deploy Telegram Alert Lambda to eu-west-2

Deploys the pure Java 25 (`java25`) Telegram Alert AWS Lambda and its CloudFormation stacks in `eu-west-2` (London) as a regional Lambda without VPC (direct internet access to `api.telegram.org` and AWS Secrets Manager).

## Prerequisites

Verify before deploying to `eu-west-2`:

1. **Tools & AWS Auth**: AWS CLI v2 (`aws sts get-caller-identity`) and Java 25 (`java -version`) are available (build uses the repository Maven Wrapper `./mvnw` / `.\mvnw.cmd`).
2. **Telegram Secret**: Secret `polymarket-sniper/telegram-credentials` exists in `eu-west-2`.
   - Check existence only (NEVER fetch or print `SecretString` / raw credentials):
     ```bash
     aws secretsmanager describe-secret \
       --secret-id polymarket-sniper/telegram-credentials \
       --region eu-west-2 \
       --query ARN --output text
     ```
3. **Bot Base Stack Exports** (required before deploying the Lambda stack in step 3):
   `infra/telegram-alert-lambda.yaml` imports `polymarket-bot-base-LogGroupName` and `polymarket-bot-base-LogGroupArn`. Verify they exist in `eu-west-2`:
   ```bash
   aws cloudformation list-exports --region eu-west-2 \
     --query "Exports[?Name=='polymarket-bot-base-LogGroupName' || Name=='polymarket-bot-base-LogGroupArn'].[Name,Value]" \
     --output table
   ```

## First-Time Deployment in `eu-west-2`

Run the steps in this order so S3 bucket, `.zip` artifact, and CloudFormation exports exist when needed:

### 1. Deploy Base Stack (`polymarket-bot-alert-base`)

Provisions the versioned S3 artifacts bucket and IAM execution role:

```bash
aws cloudformation validate-template --region eu-west-2 --template-body file://infra/telegram-alert-base.yaml
aws cloudformation deploy \
  --region eu-west-2 \
  --stack-name polymarket-bot-alert-base \
  --template-file infra/telegram-alert-base.yaml \
  --capabilities CAPABILITY_IAM
```

### 2. Test, Package, and Upload Lambda `.zip`

Run unit tests first, then run the deployment script (defaults to `eu-west-2`):

```bash
./mvnw test
```

- **Snapshot / no-tag deploy** (skips `mvn release:prepare` git commit/tag):
  ```bash
  ./infra/deploy-telegram-alert.sh --skip-release
  ```
- **SemVer release deploy** (runs `mvn release:prepare` locally — do NOT `git push` unless explicitly requested):
  ```bash
  ./infra/deploy-telegram-alert.sh -v <x.y.z>
  ```
  (On Windows PowerShell: `.\infra\deploy-telegram-alert.ps1 -SkipRelease` or `.\infra\deploy-telegram-alert.ps1 -Version "<x.y.z>"`.)

On initial deploy, the script uploads `telegram-alert/telegram-alert-<version>.zip` and `telegram-alert/telegram-alert-latest.zip` to the `eu-west-2` S3 artifacts bucket and prints a `NOTE` that the Lambda function does not exist yet.

### 3. Deploy Lambda Stack (`polymarket-bot-alert-lambda`)

Requires both `polymarket-bot-alert-base` and `polymarket-bot-base` in `eu-west-2` plus the uploaded `.zip` at `telegram-alert/telegram-alert-latest.zip`:

```bash
aws cloudformation validate-template --region eu-west-2 --template-body file://infra/telegram-alert-lambda.yaml
aws cloudformation deploy \
  --region eu-west-2 \
  --stack-name polymarket-bot-alert-lambda \
  --template-file infra/telegram-alert-lambda.yaml
```

Override parameters with `--parameter-overrides` if stack names or secret ID differ (`AlertBaseStackName`, `BotBaseStackName`, `Architecture`, `TelegramSecretId`, `CodeS3Key`, `LogRetentionDays`).

## Subsequent Code Releases / Updates (`eu-west-2`)

When both CloudFormation stacks already exist in `eu-west-2`, run tests and invoke the deploy script directly (it builds, uploads to S3, and updates `polymarket-bot-alert-lambda-function` in-place):

```bash
mvn test
./infra/deploy-telegram-alert.sh          # or -v <x.y.z> / --skip-release
```

To target `eu-west-1` instead of `eu-west-2`, pass `-r eu-west-1` (Bash) or `-Region "eu-west-1"` (PowerShell) and `--region eu-west-1` to AWS CLI commands.

## Verification

Confirm deployment health in `eu-west-2`:

```bash
aws cloudformation describe-stacks --region eu-west-2 \
  --stack-name polymarket-bot-alert-lambda \
  --query "Stacks[0].{Status:StackStatus,Outputs:Outputs}"

aws lambda get-function-configuration --region eu-west-2 \
  --function-name polymarket-bot-alert-lambda-function \
  --query "{State:State,LastUpdateStatus:LastUpdateStatus,Runtime:Runtime,Architectures:Architectures,PackageType:PackageType}"
```

Check CloudWatch subscription filter attachment and recent function logs if needed:

```bash
aws logs describe-subscription-filters --region eu-west-2 \
  --log-group-name "$(aws cloudformation list-exports --region eu-west-2 --query "Exports[?Name=='polymarket-bot-base-LogGroupName'].Value" --output text)"

aws logs tail /aws/lambda/polymarket-bot-alert-lambda-function --region eu-west-2 --since 15m
```

## Guardrails

- Never retrieve or print raw Secrets Manager secret values (`get-secret-value`).
- Never execute `git push` unless the user explicitly asks to push release commits/tags.
- Keep the Lambda outside a VPC unless a private subnet with NAT Gateway is explicitly provisioned; attaching a VPC without NAT breaks outbound HTTPS calls to `api.telegram.org`.
