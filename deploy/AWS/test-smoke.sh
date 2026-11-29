#!/bin/bash
set -euo pipefail

declare -r URI="$1"
declare -r CLUSTER="$2"
declare -r SERVICE_STACK="$3"

declare FAILURES=0

function reportPass {
    declare -r _MESSAGE="$1"

    echo "  PASS  ${_MESSAGE}"
}

function reportWarn {
    declare -r _MESSAGE="$1"

    echo "  WARN  ${_MESSAGE}"
}

function reportFail {
    declare -r _MESSAGE="$1"

    echo "  FAIL  ${_MESSAGE}"
    (( FAILURES+=1 ))
}

function testConnection {
    declare -r _URI="$1"
    declare -r _CONNECT_TIMEOUT="${2:-180}"
    declare -r _MAX_TIME="${3:-300}"

    declare _CONNECTS

    _CONNECTS=$(curl -s -o /dev/null --noproxy '*' \
        --connect-timeout "$_CONNECT_TIMEOUT" --max-time "$_MAX_TIME" \
        -w '%{num_connects}' "$_URI")

    if (( _CONNECTS > 0 )); then
        reportPass "Connection to $_URI successful."
    else
        reportFail "Connection to $_URI could not be established after $_MAX_TIME seconds"
    fi
}

echo
echo "== Testing application root."
testConnection "$URI"

echo
echo "== Testing application health path."
testConnection "$URI/healthz"

echo
echo "== Testing health of cluster \"$CLUSTER\"."
declare -a TASKS
read -r -a TASKS <<<"$(aws ecs list-tasks \
    --cluster "$CLUSTER" \
    --query "taskArns[]" \
    --output text --no-cli-pager)"
aws ecs describe-tasks \
    --cluster "$CLUSTER" --tasks "${TASKS[@]}" \
    --query "tasks[].[availabilityZone,lastStatus]" \
    --output table

declare TARGET_GROUP
TARGET_GROUP=$(aws cloudformation describe-stacks \
    --stack-name "$SERVICE_STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='ELBTargetGroup'].OutputValue" \
    --output text)

echo
echo "== Testing health of target group \"$TARGET_GROUP\"."
aws elbv2 describe-target-health --target-group-arn "$TARGET_GROUP" \
    --query "TargetHealthDescriptions[].[Target.Id,TargetHealth.State]" \
    --output table