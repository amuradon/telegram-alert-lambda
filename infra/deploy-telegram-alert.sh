#!/usr/bin/env bash
# ==============================================================================
# Builds, releases, packages, and uploads the Java 25 Telegram Alert Lambda .zip package to Amazon S3.
# Usage:
#   ./deploy-telegram-alert.sh [-v <version>] [-r <region>] [-s <stack-name>] [-b <bucket>] [-p <prefix>] [--skip-release] [--skip-build]
# Example:
#   ./deploy-telegram-alert.sh -v 1.0.7
#   ./deploy-telegram-alert.sh -r eu-west-1 -v 1.0.7
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ALERT_MODULE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
if [ ! -f "${ALERT_MODULE_DIR}/pom.xml" ]; then
    ALERT_MODULE_DIR="${SCRIPT_DIR}"
fi
REGION="eu-west-2"
BASE_STACK_NAME="polymarket-bot-alert-base"
FUNCTION_NAME="polymarket-bot-alert-lambda-function"
BUCKET_NAME=""
S3_PREFIX="telegram-alert"
VERSION=""
SKIP_RELEASE=false
SKIP_BUILD=false

usage() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  -v, --version <semver>      Optional SemVer version for Maven release (format: x.y.z)
  -r, --region <region>       AWS Region (default: eu-west-2; e.g. eu-west-1)
  -s, --stack <stack-name>    Telegram Alert Base Stack Name (default: polymarket-bot-alert-base)
  -b, --bucket-name <bucket>  Amazon S3 artifacts bucket name override
  -p, --s3-prefix <prefix>    S3 key prefix for uploaded .zip packages (default: telegram-alert)
  -f, --function-name <name>  Lambda function name to update in-place (default: polymarket-bot-alert-lambda-function)
      --skip-release          Skip Maven release execution
      --skip-build            Skip Maven packaging
  -h, --help                  Show this help message
EOF
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -v|--version)
            VERSION="$2"
            shift 2
            ;;
        -r|--region)
            REGION="$2"
            shift 2
            ;;
        -s|--stack)
            BASE_STACK_NAME="$2"
            shift 2
            ;;
        -b|--bucket-name)
            BUCKET_NAME="$2"
            shift 2
            ;;
        -p|--s3-prefix)
            S3_PREFIX="$2"
            shift 2
            ;;
        -f|--function-name)
            FUNCTION_NAME="$2"
            shift 2
            ;;
        --skip-release)
            SKIP_RELEASE=true
            shift
            ;;
        --skip-build)
            SKIP_BUILD=true
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage
            ;;
    esac
done

echo "=========================================================="
echo " Polymarket Bot: Release & Upload Java 25 Lambda (.zip/S3)"
echo " Region: ${REGION} | Base Stack: ${BASE_STACK_NAME}"
echo "=========================================================="

if [ -x "${ALERT_MODULE_DIR}/mvnw" ]; then
    MVN_CMD="${ALERT_MODULE_DIR}/mvnw"
else
    MVN_CMD="mvn"
fi

# 1. Determine SemVer & Execute Maven Release
RELEASE_VERSION=""
if [ "$SKIP_RELEASE" = false ]; then
    echo "[1/4] Executing Maven release..."
    pushd "$ALERT_MODULE_DIR" > /dev/null
    if [ -n "$VERSION" ]; then
        if ! [[ "$VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
            echo "Error: Version must be in format x.y.z (SemVer), e.g. 1.0.7" >&2
            exit 1
        fi
        MAJOR="${BASH_REMATCH[1]}"
        MINOR="${BASH_REMATCH[2]}"
        PATCH="${BASH_REMATCH[3]}"
        NEXT_PATCH=$((PATCH + 1))
        DEV_VERSION="${MAJOR}.${MINOR}.${NEXT_PATCH}-SNAPSHOT"
        RELEASE_VERSION="$VERSION"

        echo "      Release version:     ${RELEASE_VERSION}"
        echo "      Development version: ${DEV_VERSION}"

        "$MVN_CMD" -B release:clean release:prepare \
            "-DreleaseVersion=${RELEASE_VERSION}" \
            "-DdevelopmentVersion=${DEV_VERSION}" \
            "-Dtag=telegram-alert-${RELEASE_VERSION}"
    else
        RAW_VER=$(grep -m1 '<version>' pom.xml | sed -E 's/.*<version>(.*)<\/version>.*/\1/')
        RELEASE_VERSION="${RAW_VER%-SNAPSHOT}"
        echo "      Auto-incrementing from current POM version: ${RAW_VER} (Release: ${RELEASE_VERSION})"

        "$MVN_CMD" -B release:clean release:prepare
    fi
    popd > /dev/null
else
    echo "[1/4] Skipping Maven release as requested..."
    if [ -n "$VERSION" ]; then
        RELEASE_VERSION="$VERSION"
    else
        RAW_VER=$(grep -m1 '<version>' "${ALERT_MODULE_DIR}/pom.xml" | sed -E 's/.*<version>(.*)<\/version>.*/\1/')
        RELEASE_VERSION="$RAW_VER"
    fi
    echo "      Target artifact version: ${RELEASE_VERSION}"
fi

# 2. Package Java 25 Lambda .zip via Maven
if [ "$SKIP_BUILD" = false ]; then
    echo "[2/4] Packaging Java 25 Lambda .zip artifact via Maven..."
    pushd "$ALERT_MODULE_DIR" > /dev/null
    "$MVN_CMD" clean package -DskipTests
    popd > /dev/null
else
    echo "[2/4] Skipping Maven package as requested..."
fi

ZIP_PATH="${ALERT_MODULE_DIR}/target/telegram-alert-${RELEASE_VERSION}.zip"
if [ ! -f "$ZIP_PATH" ]; then
    ZIP_PATH=$(find "${ALERT_MODULE_DIR}/target" -maxdepth 1 -name 'telegram-alert-*.zip' | head -n 1 || true)
    if [ -z "$ZIP_PATH" ] || [ ! -f "$ZIP_PATH" ]; then
        echo "Error: Target Lambda .zip artifact not found in ${ALERT_MODULE_DIR}/target. Run without --skip-build." >&2
        exit 1
    fi
fi
echo "      Using Lambda .zip package: ${ZIP_PATH}"

# 3. Resolve Amazon S3 Artifacts Bucket Name
if [ -z "$BUCKET_NAME" ]; then
    echo "[3/4] Resolving Amazon S3 artifacts bucket from stack '${BASE_STACK_NAME}'..."
    BUCKET_NAME=$(aws cloudformation describe-stacks \
        --stack-name "${BASE_STACK_NAME}" \
        --region "${REGION}" \
        --query "Stacks[0].Outputs[?OutputKey=='TelegramAlertArtifactsBucketName'].OutputValue" \
        --output text 2>/dev/null || true)

    if [ -z "$BUCKET_NAME" ] || [ "$BUCKET_NAME" = "None" ]; then
        echo "Error: Could not resolve S3 artifacts bucket from stack '${BASE_STACK_NAME}' in region '${REGION}'. Deploy 'infra/telegram-alert-base.yaml' first or pass --bucket-name." >&2
        exit 1
    fi
fi
echo "      S3 Artifacts Bucket: ${BUCKET_NAME}"

# 4. Upload Lambda .zip to Amazon S3 (versioned + latest)
echo "[4/4] Uploading Lambda .zip package to Amazon S3..."
NORMALIZED_PREFIX="${S3_PREFIX#/}"
NORMALIZED_PREFIX="${NORMALIZED_PREFIX%/}"
if [ -n "$NORMALIZED_PREFIX" ]; then
    VERSIONED_KEY="${NORMALIZED_PREFIX}/telegram-alert-${RELEASE_VERSION}.zip"
    LATEST_KEY="${NORMALIZED_PREFIX}/telegram-alert-latest.zip"
else
    VERSIONED_KEY="telegram-alert-${RELEASE_VERSION}.zip"
    LATEST_KEY="telegram-alert-latest.zip"
fi

OBJECT_VERSION=$(aws s3api put-object \
    --bucket "${BUCKET_NAME}" \
    --key "${VERSIONED_KEY}" \
    --body "${ZIP_PATH}" \
    --region "${REGION}" \
    --query "VersionId" \
    --output text)

aws s3 cp "s3://${BUCKET_NAME}/${VERSIONED_KEY}" "s3://${BUCKET_NAME}/${LATEST_KEY}" \
    --region "${REGION}" \
    --no-progress > /dev/null

echo "SUCCESS: Uploaded s3://${BUCKET_NAME}/${VERSIONED_KEY} and updated s3://${BUCKET_NAME}/${LATEST_KEY}."

# 5. Update existing Lambda function if present
if EXISTING_PACKAGE_TYPE=$(aws lambda get-function-configuration \
    --function-name "${FUNCTION_NAME}" \
    --region "${REGION}" \
    --query "PackageType" \
    --output text 2>/dev/null); then
    if [ "$EXISTING_PACKAGE_TYPE" = "Image" ]; then
        echo "Error: Deployed Lambda function '${FUNCTION_NAME}' still uses PackageType=Image (container image)." >&2
        echo "AWS Lambda does not support converting Image functions to Zip in-place; recreate the Lambda stack using 'infra/telegram-alert-lambda.yaml' first." >&2
        exit 1
    fi

    echo "Updating deployed Lambda function '${FUNCTION_NAME}' from s3://${BUCKET_NAME}/${VERSIONED_KEY}..."
    UPDATE_ARGS=(
        --function-name "${FUNCTION_NAME}"
        --s3-bucket "${BUCKET_NAME}"
        --s3-key "${VERSIONED_KEY}"
        --region "${REGION}"
        --no-cli-pager
    )
    if [ -n "$OBJECT_VERSION" ] && [ "$OBJECT_VERSION" != "None" ]; then
        UPDATE_ARGS+=(--s3-object-version "${OBJECT_VERSION}")
    fi

    aws lambda update-function-code "${UPDATE_ARGS[@]}" > /dev/null

    aws lambda wait function-updated \
        --function-name "${FUNCTION_NAME}" \
        --region "${REGION}"

    echo "SUCCESS: Lambda function '${FUNCTION_NAME}' updated to s3://${BUCKET_NAME}/${VERSIONED_KEY}"
else
    echo "NOTE: Function '${FUNCTION_NAME}' not yet created. Deploy CFN stack 'infra/telegram-alert-lambda.yaml' (default CodeS3Key='${LATEST_KEY}', or CodeS3Key='${VERSIONED_KEY}')."
fi
