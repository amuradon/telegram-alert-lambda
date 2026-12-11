# Repository Agent Guidelines

Telegram alert AWS Lambda funkce — pure Java 25 AWS Lambda managed runtime (`java25`) function deployed as a `.zip` package via Amazon S3, subscribing to Polymarket Bot CloudWatch Logs (default `eu-west-2` London; also supports `eu-west-1` Dublin) and dispatching formatted alerts via Telegram Bot API.

## Build & Test

- Run unit tests: `./mvnw test` (Windows: `.\mvnw.cmd test`)
- Package Lambda `.zip` deployment artifact (`target/telegram-alert-<version>.zip`): `./mvnw clean package` (Windows: `.\mvnw.cmd clean package`)

## AWS Infrastructure & Deployment (default `eu-west-2`, optional `eu-west-1`)

- Base stack (S3 artifacts bucket + IAM role): `infra/telegram-alert-base.yaml` (default stack: `polymarket-bot-alert-base`)
- Function stack (Java 25 Lambda + CloudWatch Logs subscription filter on `polymarket-bot-base`): `infra/telegram-alert-lambda.yaml` (default stack: `polymarket-bot-alert-lambda`)
- Release, package `.zip`, upload to S3, and update Lambda in-place:
  - PowerShell: `.\infra\deploy-telegram-alert.ps1 [-Version "x.y.z"] [-Region "eu-west-2|eu-west-1"]`
  - Bash: `./infra/deploy-telegram-alert.sh [-v x.y.z] [-r eu-west-2|eu-west-1]`
- Secrets: Telegram credentials live in AWS Secrets Manager (`polymarket-sniper/telegram-credentials`). Never fetch or expose raw secrets in agent context.
- Git: Commit verified changes locally; never execute `git push` unless explicitly requested.
