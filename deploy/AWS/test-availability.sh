#!/bin/bash
set -euo pipefail

declare -r URI="$1"
declare -r CLUSTER="$2"
declare -r TOKEN="$3"
declare TASKS="$4"
read -r -a TASKS <<<"$TASKS"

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


function verifyURI {
    declare -r _URI="$1"

    HTTP_CODE=$(curl -o /dev/null -s -w '%{http_code}\n' "$_URI")
    if [[ $HTTP_CODE == "200" ]]; then
        return 0
    else
        return 1
    fi
}

# Verifies connectivity to an URI by establishing a connection for a set amount of time.
#   _WAIT_TIMER:            Max wait time in seconds
#   _AVAILABILITY_TIMER:    Min time in seconds before connection is considered         #                               succesful
function testConnection {
    declare -r _URI="$1"
    declare -r _WAIT_TIMER="${2:-300}"
    declare -r _AVAILABILITY_TIMER="${3:-10}"

    declare _WAIT_COUNTER=0
    declare _AVAILABILITY_COUNTER=0

    while (( _WAIT_COUNTER < _WAIT_TIMER )); do
        if verifyURI "$_URI"; then
            if (( _AVAILABILITY_COUNTER < _AVAILABILITY_TIMER )); then
                (( _AVAILABILITY_COUNTER+=1 ))
            else
                reportPass "Availability restored succesfully"
                break
            fi
        fi
        sleep 1
        (( _WAIT_COUNTER+=1 ))
    done

    if (( _AVAILABILITY_COUNTER < _AVAILABILITY_TIMER )); then
        reportFail "Availability could not be restored after ${_WAIT_TIMER} seconds."
    fi
}

echo "== Testing application on ${URI}."

if ! verifyURI "$URI"; then
    echo "URI \"$URI\" cannot be reached."
	exit 1
fi

echo "== Testing application via fault injection on tasks ${TASKS[*]}."

echo
curl -s -X POST -H "X-Fault-Token: $TOKEN" "$URI/admin/fault?scope=health"
testConnection "$URI"

echo
curl -s -X POST -H "X-Fault-Token: $TOKEN" "$URI/admin/fault?scope=app&for=5m"
testConnection "$URI" 

echo
curl -s -X POST -H "X-Fault-Token: $TOKEN" "$URI/admin/fault?scope=all"
testConnection "$URI" 

read -r -a TASKS <<<"$(aws ecs list-tasks --cluster pha-cluster --query 'taskArns[]' --output text --no-cli-pager)"

echo "== Testing application availability by tearing down ECS tasks."

echo "Testing availability after stopping all tasks in one AZ (${TASKS[0]})..."
aws ecs stop-task --cluster "$CLUSTER" --task "${TASKS[0]}" --no-cli-pager 1> /dev/null
testConnection "$URI"

read -r -a TASKS <<<"$(aws ecs list-tasks --cluster pha-cluster --query 'taskArns[]' --output text --no-cli-pager)"

echo "Testing durability after stopping all tasks (${TASKS[*]})..."
for TASK in "${TASKS[@]}"; do
    aws ecs stop-task --cluster $CLUSTER --task $TASK --no-cli-pager 1> /dev/null
done
testConnection "$URI"

echo
if (( FAILURES == 0 )); then
    echo "RESULT: no failures"
    exit 0
else
    echo "RESULT: ${FAILURES} failure(s), see the FAIL lines above"
    exit 1
fi
