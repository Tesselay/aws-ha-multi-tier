#!/bin/bash
set -euo pipefail

declare -r URI="$1"
declare -r CLUSTER_STACK="$2"
declare -r SERVICE_STACK="$3"

declare CLUSTER_NAME
CLUSTER_NAME=$(aws cloudformation describe-stacks \
        --stack-name "$CLUSTER_STACK" \
        --query "Stacks[0].Outputs[?OutputKey=='ClusterName'].OutputValue" \
        --output text)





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

function arrayContains {
    declare -r _VALUE="$1"
    shift

    declare _ELEMENT
    for _ELEMENT in "$@"; do
        if [[ $_ELEMENT == "$_VALUE" ]]; then
            return 0
        fi
    done
    return 1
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

# ----- Test Connectivity --------------------------------------------------------------
echo
echo "== Testing application root."
testConnection "$URI"

echo
echo "== Testing application health path."
testConnection "$URI/healthz"

# ----- Test Cluster -------------------------------------------------------------------
declare -a TASKS
declare TASK_STATUS

read -r -a TASKS <<<"$(aws ecs list-tasks \
    --cluster "$CLUSTER_NAME" \
    --query "taskArns[]" \
    --output text --no-cli-pager)"

echo
echo "== Testing health of cluster \"$CLUSTER_NAME\"."
aws ecs describe-tasks \
    --cluster "$CLUSTER_NAME" --tasks "${TASKS[@]}" \
    --query "tasks[].[availabilityZone,lastStatus]" \
    --output table --no-cli-pager
for TASK in "${TASKS[@]}"; do
    TASK_STATUS=$(aws ecs describe-tasks --cluster "$CLUSTER_NAME" --tasks "$TASK" --query "tasks[].[lastStatus]" --output text --no-cli-pager)
    if [[ $TASK_STATUS == "RUNNING" ]]; then
        reportPass "$TASK is running"
    else
        reportFail "$TASK is not running"
    fi
done

# ----- Test Target Group --------------------------------------------------------------
declare TARGET_GROUP
declare -a TARGETS
declare TARGET_STATUS

TARGET_GROUP=$(aws cloudformation describe-stacks \
    --stack-name "$SERVICE_STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='ELBTargetGroup'].OutputValue" \
    --output text)

mapfile -t TARGETS < <(aws elbv2 describe-target-health \
    --target-group-arn "$TARGET_GROUP" \
    --query "TargetHealthDescriptions[].[Target.Id]" \
    --output text --no-cli-pager)

echo
echo "== Testing health of target group \"$TARGET_GROUP\"."
aws elbv2 describe-target-health --target-group-arn "$TARGET_GROUP" \
    --query "TargetHealthDescriptions[].[Target.Id,TargetHealth.State]" \
    --output table --no-cli-pager

for TARGET in "${TARGETS[@]}"; do
    TARGET_STATUS=$(aws elbv2 describe-target-health --target-group-arn "$TARGET_GROUP" --targets "Id=$TARGET" --query "TargetHealthDescriptions[].[TargetHealth.State]" --output text --no-cli-pager)
    if [[ $TARGET_STATUS == "healthy" ]]; then
        reportPass "$TARGET is healthy"
    else
        reportFail "$TARGET is unhealthy"
    fi
done

# ----- Results ------------------------------------------------------------------------
echo
if (( FAILURES == 0 )); then
    echo "RESULT: no failures"
    exit 0
else
    echo "RESULT: ${FAILURES} failure(s), see the FAIL lines above"
    exit 1
fi