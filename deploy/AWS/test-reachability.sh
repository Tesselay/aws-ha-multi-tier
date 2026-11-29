#!/bin/bash
set -euo pipefail

if (( $# != 1 )); then
    echo "Usage: $0 <target-group-arn>"
    exit 2
fi

declare -r SERVICE_STACK="$1"
declare TARGET_GROUP
TARGET_GROUP=$(aws cloudformation describe-stacks \
        --stack-name "$SERVICE_STACK" \
        --query "Stacks[0].Outputs[?OutputKey=='ELBTargetGroup'].OutputValue" \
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

# Turns "tcp 443 443" into "tcp/443" and "-1 -1 -1" into "all traffic".
function describeRule {
    declare -r _PROTOCOL="$1"
    declare -r _FROM_PORT="$2"
    declare -r _TO_PORT="$3"

    if [[ $_PROTOCOL == "-1" ]]; then
        echo "all traffic"
    elif [[ $_FROM_PORT == "$_TO_PORT" ]]; then
        echo "${_PROTOCOL}/${_FROM_PORT}"
    else
        echo "${_PROTOCOL}/${_FROM_PORT}-${_TO_PORT}"
    fi
}

function getCallerIdentity {
    aws sts get-caller-identity \
        --query 'Arn' \
        --output text
}

# Prints "<target type> <vpc id> <port>".
function getTargetGroupInfo {
    declare -r _TARGET_GROUP="$1"

    aws elbv2 describe-target-groups \
        --target-group-arns "$_TARGET_GROUP" \
        --query 'TargetGroups[0].[TargetType,VpcId,Port]' \
        --output text
}

function getLoadBalancerArns {
    declare -r _TARGET_GROUP="$1"

    aws elbv2 describe-target-groups \
        --target-group-arns "$_TARGET_GROUP" \
        --query 'TargetGroups[0].LoadBalancerArns[]' \
        --output text
}

function getLoadBalancerSecurityGroups {
    declare -r _LOAD_BALANCER_ARN="$1"

    aws elbv2 describe-load-balancers \
        --load-balancer-arns "$_LOAD_BALANCER_ARN" \
        --query 'LoadBalancers[0].SecurityGroups[]' \
        --output text
}

# With target type ip, each target ID is the IP of a task's network interface.
function getTargetIps {
    declare -r _TARGET_GROUP="$1"

    aws elbv2 describe-target-health \
        --target-group-arn "$_TARGET_GROUP" \
        --query 'TargetHealthDescriptions[].Target.Id' \
        --output text
}

function printTargetHealth {
    declare -r _TARGET_GROUP="$1"

    aws elbv2 describe-target-health \
        --target-group-arn "$_TARGET_GROUP" \
        --query 'TargetHealthDescriptions[].{Target:Target.Id,Port:Target.Port,State:TargetHealth.State}' \
        --output table \
        --no-cli-pager
}

# Prints "<eni id> <instance id>" for the network interface that owns an IP.
function getNetworkInterfaceByIp {
    declare -r _VPC_ID="$1"
    declare -r _IP="$2"

    aws ec2 describe-network-interfaces \
        --filters "Name=vpc-id,Values=${_VPC_ID}" "Name=addresses.private-ip-address,Values=${_IP}" \
        --query 'NetworkInterfaces[0].[NetworkInterfaceId,Attachment.InstanceId]' \
        --output text
}

function getNetworkInterfaceSecurityGroups {
    declare -r _ENI_ID="$1"

    aws ec2 describe-network-interfaces \
        --network-interface-ids "$_ENI_ID" \
        --query 'NetworkInterfaces[0].Groups[].GroupId' \
        --output text
}

# Prints "<private ip> <public ip or None> <availability zone>".
function getInstanceInfo {
    declare -r _INSTANCE_ID="$1"

    aws ec2 describe-instances \
        --instance-ids "$_INSTANCE_ID" \
        --query 'Reservations[0].Instances[0].[PrivateIpAddress,PublicIpAddress,Placement.AvailabilityZone]' \
        --output text
}

# The host's own security groups are on its primary network interface (device index 0).
# Interfaces with a higher device index on the same host belong to awsvpc tasks.
function getHostSecurityGroups {
    declare -r _INSTANCE_ID="$1"

    aws ec2 describe-network-interfaces \
        --filters "Name=attachment.instance-id,Values=${_INSTANCE_ID}" "Name=attachment.device-index,Values=0" \
        --query 'NetworkInterfaces[0].Groups[].GroupId' \
        --output text
}

function printNetworkInterfaces {
    declare -r _INSTANCE_ID="$1"

    aws ec2 describe-network-interfaces \
        --filters "Name=attachment.instance-id,Values=${_INSTANCE_ID}" \
        --query 'NetworkInterfaces[].{Device:Attachment.DeviceIndex,IP:PrivateIpAddress,SecurityGroups:join(`", "`, Groups[].GroupName)}' \
        --output table \
        --no-cli-pager
}

# Prints one rule per line: "<protocol> <from port> <to port> <peer>".
function getIngressRules {
    declare -r _SECURITY_GROUP_ID="$1"

    aws ec2 describe-security-group-rules \
        --filters "Name=group-id,Values=${_SECURITY_GROUP_ID}" \
        --query 'SecurityGroupRules[?IsEgress==`false`].[IpProtocol,FromPort,ToPort,CidrIpv4||CidrIpv6||ReferencedGroupInfo.GroupId||PrefixListId]' \
        --output text
}

# Prints one rule per line: "<protocol> <from port> <to port> <peer>".
function getEgressRules {
    declare -r _SECURITY_GROUP_ID="$1"

    aws ec2 describe-security-group-rules \
        --filters "Name=group-id,Values=${_SECURITY_GROUP_ID}" \
        --query 'SecurityGroupRules[?IsEgress==`true`].[IpProtocol,FromPort,ToPort,CidrIpv4||CidrIpv6||ReferencedGroupInfo.GroupId||PrefixListId]' \
        --output text
}

function printSecurityGroup {
    declare -r _SECURITY_GROUP_ID="$1"
    declare -r _ROLE="$2"

    declare _NAME
    _NAME=$(aws ec2 describe-security-groups \
        --group-ids "$_SECURITY_GROUP_ID" \
        --query 'SecurityGroups[0].GroupName' \
        --output text)

    echo
    echo "== ${_ROLE} security group ${_SECURITY_GROUP_ID} (${_NAME})"
    aws ec2 describe-security-group-rules \
        --filters "Name=group-id,Values=${_SECURITY_GROUP_ID}" \
        --query 'SecurityGroupRules[].{Egress:IsEgress,Protocol:IpProtocol,From:FromPort,To:ToPort,Peer:CidrIpv4||CidrIpv6||ReferencedGroupInfo.GroupId||PrefixListId,Description:Description}' \
        --output table \
        --no-cli-pager
}

# Expected on the hosts: no ingress rules, egress tcp/443 only.
function checkHostSecurityGroup {
    declare -r _SECURITY_GROUP_ID="$1"

    declare _INGRESS_RULES
    declare _EGRESS_RULES
    declare _PROTOCOL
    declare _FROM_PORT
    declare _TO_PORT
    declare _PEER

    _INGRESS_RULES=$(getIngressRules "$_SECURITY_GROUP_ID")
    if [ -z "$_INGRESS_RULES" ]; then
        reportPass "${_SECURITY_GROUP_ID}: no ingress rules"
    else
        # A here-string, not a pipe: the loop runs in this shell, so FAILURES keeps its count.
        while read -r _PROTOCOL _FROM_PORT _TO_PORT _PEER; do
            reportFail "${_SECURITY_GROUP_ID}: ingress $(describeRule "$_PROTOCOL" "$_FROM_PORT" "$_TO_PORT") from ${_PEER} (expected no ingress)"
        done <<< "$_INGRESS_RULES"
    fi

    _EGRESS_RULES=$(getEgressRules "$_SECURITY_GROUP_ID")
    if [ -z "$_EGRESS_RULES" ]; then
        reportFail "${_SECURITY_GROUP_ID}: no egress rules (expected tcp/443)"
    else
        while read -r _PROTOCOL _FROM_PORT _TO_PORT _PEER; do
            if [[ $_PROTOCOL == "tcp" && $_FROM_PORT == "443" && $_TO_PORT == "443" ]]; then
                reportPass "${_SECURITY_GROUP_ID}: egress tcp/443 to ${_PEER}"
            else
                reportFail "${_SECURITY_GROUP_ID}: egress $(describeRule "$_PROTOCOL" "$_FROM_PORT" "$_TO_PORT") to ${_PEER} (expected tcp/443 only)"
            fi
        done <<< "$_EGRESS_RULES"
    fi
}

# Expected on the tasks: ingress tcp/<app port> only, and only from the load balancer's security group.
function checkTaskSecurityGroup {
    declare -r _SECURITY_GROUP_ID="$1"
    declare -r _APP_PORT="$2"
    shift 2
    declare -ra _LOAD_BALANCER_SECURITY_GROUP_IDS=( "$@" )

    declare _INGRESS_RULES
    declare _PROTOCOL
    declare _FROM_PORT
    declare _TO_PORT
    declare _PEER

    _INGRESS_RULES=$(getIngressRules "$_SECURITY_GROUP_ID")
    if [ -z "$_INGRESS_RULES" ]; then
        reportFail "${_SECURITY_GROUP_ID}: no ingress rules (expected tcp/${_APP_PORT} from the load balancer)"
    else
        while read -r _PROTOCOL _FROM_PORT _TO_PORT _PEER; do
            if [[ $_PROTOCOL == "tcp" && $_FROM_PORT == "$_APP_PORT" && $_TO_PORT == "$_APP_PORT" ]] \
                && arrayContains "$_PEER" "${_LOAD_BALANCER_SECURITY_GROUP_IDS[@]}"; then
                reportPass "${_SECURITY_GROUP_ID}: ingress tcp/${_APP_PORT} from the load balancer's group ${_PEER}"
            else
                reportFail "${_SECURITY_GROUP_ID}: ingress $(describeRule "$_PROTOCOL" "$_FROM_PORT" "$_TO_PORT") from ${_PEER} (expected tcp/${_APP_PORT} from the load balancer only)"
            fi
        done <<< "$_INGRESS_RULES"
    fi
}

#   timeout (exit 28): the packets were silently dropped, which is what a security group does
#   refused (exit 7):  something answered, the host itself or a router on the way
# %{num_connects} is 1 once a TCP connection was made, even if curl failed after that
# (a port that accepts and then never answers also ends with exit 28).
# --noproxy '*' makes curl connect to the IP itself even if http_proxy is set.
function testConnection {
    declare -r _IP="$1"
    declare -r _PORT="$2"
    declare -r _KIND="$3"
    declare -r _CONNECT_TIMEOUT="${4:-5}"
    declare -r _MAX_TIME="${5:-10}"

    declare _CONNECTS
    declare _EXIT_CODE

    if _CONNECTS=$(curl -s -o /dev/null --noproxy '*' \
        --connect-timeout "$_CONNECT_TIMEOUT" --max-time "$_MAX_TIME" \
        -w '%{num_connects}' "http://${_IP}:${_PORT}/"); then
        _EXIT_CODE=0
    else
        _EXIT_CODE=$?
    fi

    if (( _CONNECTS > 0 )); then
        reportFail "${_KIND} ${_IP}:${_PORT}: accepted a TCP connection"
    elif (( _EXIT_CODE == 28 )); then
        if [[ $_KIND == "host-public" ]]; then
            reportPass "${_KIND} ${_IP}:${_PORT}: timed out (dropped)"
        else
            reportWarn "${_KIND} ${_IP}:${_PORT}: timed out (private IP: from outside the VPC that is routing, not the security group)"
        fi
    elif (( _EXIT_CODE == 7 )); then
        reportWarn "${_KIND} ${_IP}:${_PORT}: refused or unreachable, something answered (the host or a router on the way)"
    else
        reportWarn "${_KIND} ${_IP}:${_PORT}: curl exit code ${_EXIT_CODE}"
    fi
}

declare IDENTITY
IDENTITY=$(getCallerIdentity)
echo "== Running as ${IDENTITY}"

# --- Target group and load balancer
declare TARGET_GROUP_INFO
declare TARGET_TYPE
declare VPC_ID
declare APP_PORT
TARGET_GROUP_INFO=$(getTargetGroupInfo "$TARGET_GROUP")
read -r TARGET_TYPE VPC_ID APP_PORT <<< "$TARGET_GROUP_INFO"

if [[ $TARGET_TYPE != "ip" ]]; then
    echo "Target group ${TARGET_GROUP} has target type \"${TARGET_TYPE}\", this script expects \"ip\"."
    exit 2
fi

declare -ra PORTS=( 22 80 443 "$APP_PORT" )

declare LOAD_BALANCER_ARNS
LOAD_BALANCER_ARNS=$(getLoadBalancerArns "$TARGET_GROUP")
if [ -z "$LOAD_BALANCER_ARNS" ]; then
    echo "Target group ${TARGET_GROUP} is not attached to a load balancer."
    exit 2
fi

declare -a LOAD_BALANCER_SECURITY_GROUP_IDS=()
declare LOAD_BALANCER_ARN
declare LOAD_BALANCER_SECURITY_GROUPS
declare SECURITY_GROUP_ID
for LOAD_BALANCER_ARN in $LOAD_BALANCER_ARNS; do
    LOAD_BALANCER_SECURITY_GROUPS=$(getLoadBalancerSecurityGroups "$LOAD_BALANCER_ARN")
    for SECURITY_GROUP_ID in $LOAD_BALANCER_SECURITY_GROUPS; do
        LOAD_BALANCER_SECURITY_GROUP_IDS+=( "$SECURITY_GROUP_ID" )
    done
done

echo
echo "== Target group: type ${TARGET_TYPE}, port ${APP_PORT}, ${VPC_ID}"
echo "   Load balancer security group(s): ${LOAD_BALANCER_SECURITY_GROUP_IDS[*]}"
printTargetHealth "$TARGET_GROUP"

declare TARGET_IDS
TARGET_IDS=$(getTargetIps "$TARGET_GROUP")
if [ -z "$TARGET_IDS" ]; then
    echo "No registered targets in ${TARGET_GROUP}"
    exit 2
fi
declare -ra TASK_IPS=( $TARGET_IDS )

# --- Tasks: task IP -> network interface -> host it is attached to
declare -a HOST_IDS=()
declare -a TASK_SECURITY_GROUP_IDS=()
declare TASK_IP
declare TASK_INTERFACE
declare TASK_ENI_ID
declare TASK_HOST_ID
declare TASK_SECURITY_GROUPS

echo
echo "== Tasks"
for TASK_IP in "${TASK_IPS[@]}"; do
    TASK_INTERFACE=$(getNetworkInterfaceByIp "$VPC_ID" "$TASK_IP")
    read -r TASK_ENI_ID TASK_HOST_ID <<< "$TASK_INTERFACE"

    if [[ $TASK_ENI_ID == "None" ]]; then
        reportWarn "task ${TASK_IP}: no network interface with this IP in ${VPC_ID}"
    else
        if [[ $TASK_HOST_ID == "None" ]]; then
            reportWarn "task ${TASK_IP}: ${TASK_ENI_ID} is not attached to an instance (branch interface from ENI trunking?)"
        else
            echo "   task ${TASK_IP}  ${TASK_ENI_ID}  on host ${TASK_HOST_ID}"
            if ! arrayContains "$TASK_HOST_ID" "${HOST_IDS[@]}"; then
                HOST_IDS+=( "$TASK_HOST_ID" )
            fi
        fi

        TASK_SECURITY_GROUPS=$(getNetworkInterfaceSecurityGroups "$TASK_ENI_ID")
        for SECURITY_GROUP_ID in $TASK_SECURITY_GROUPS; do
            if ! arrayContains "$SECURITY_GROUP_ID" "${TASK_SECURITY_GROUP_IDS[@]}"; then
                TASK_SECURITY_GROUP_IDS+=( "$SECURITY_GROUP_ID" )
            fi
        done
    fi
done

if (( ${#HOST_IDS[@]} == 0 )); then
    echo "Found no hosts for the targets in ${TARGET_GROUP}"
    exit 2
fi

# --- Hosts: addresses, network interfaces, host security groups
declare -a HOST_PRIVATE_IPS=()
declare -a HOST_PUBLIC_IPS=()
declare -a HOST_SECURITY_GROUP_IDS=()
declare HOST_ID
declare HOST_INFO
declare HOST_PRIVATE_IP
declare HOST_PUBLIC_IP
declare HOST_AZ
declare HOST_SECURITY_GROUPS

for HOST_ID in "${HOST_IDS[@]}"; do
    HOST_INFO=$(getInstanceInfo "$HOST_ID")
    read -r HOST_PRIVATE_IP HOST_PUBLIC_IP HOST_AZ <<< "$HOST_INFO"

    echo
    echo "== Host ${HOST_ID} in ${HOST_AZ}: private IP ${HOST_PRIVATE_IP}, public IP ${HOST_PUBLIC_IP}"
    printNetworkInterfaces "$HOST_ID"

    HOST_PRIVATE_IPS+=( "$HOST_PRIVATE_IP" )
    if [[ $HOST_PUBLIC_IP != "None" ]]; then
        HOST_PUBLIC_IPS+=( "$HOST_PUBLIC_IP" )
    fi

    HOST_SECURITY_GROUPS=$(getHostSecurityGroups "$HOST_ID")
    for SECURITY_GROUP_ID in $HOST_SECURITY_GROUPS; do
        if ! arrayContains "$SECURITY_GROUP_ID" "${HOST_SECURITY_GROUP_IDS[@]}"; then
            HOST_SECURITY_GROUP_IDS+=( "$SECURITY_GROUP_ID" )
        fi
    done
done

# --- Security group checks
for SECURITY_GROUP_ID in "${HOST_SECURITY_GROUP_IDS[@]}"; do
    printSecurityGroup "$SECURITY_GROUP_ID" "Host"
    checkHostSecurityGroup "$SECURITY_GROUP_ID"
    if arrayContains "$SECURITY_GROUP_ID" "${TASK_SECURITY_GROUP_IDS[@]}"; then
        reportFail "${SECURITY_GROUP_ID}: is on the hosts and on the tasks (the hosts would get the tasks' access)"
    else
        reportPass "${SECURITY_GROUP_ID}: is not on any task"
    fi
done

for SECURITY_GROUP_ID in "${TASK_SECURITY_GROUP_IDS[@]}"; do
    printSecurityGroup "$SECURITY_GROUP_ID" "Task"
    checkTaskSecurityGroup "$SECURITY_GROUP_ID" "$APP_PORT" "${LOAD_BALANCER_SECURITY_GROUP_IDS[@]}"
done

# --- Connection attempts
declare PORT
declare IP

echo
echo "== Connection attempts from $(hostname)"
for IP in "${TASK_IPS[@]}"; do
    for PORT in "${PORTS[@]}"; do
        testConnection "$IP" "$PORT" "task"
    done
done
for IP in "${HOST_PRIVATE_IPS[@]}"; do
    for PORT in "${PORTS[@]}"; do
        testConnection "$IP" "$PORT" "host"
    done
done
for IP in "${HOST_PUBLIC_IPS[@]}"; do
    for PORT in "${PORTS[@]}"; do
        testConnection "$IP" "$PORT" "host-public"
    done
done

echo
if (( FAILURES == 0 )); then
    echo "RESULT: no failures"
    exit 0
else
    echo "RESULT: ${FAILURES} failure(s), see the FAIL lines above"
    exit 1
fi