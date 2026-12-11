#!/usr/bin/env bash
set -euo pipefail

log_group_start() {
  echo "::group::$1"
}

log_group_end() {
  echo "::endgroup::"
}

log_info() {
  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] [INFO] $*"
}

log_error() {
  echo "::error::$*"
  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] [ERROR] $*" >&2
}

log_group_start "1. Validate Input Parameters & Export Names"
REGION="${1:-ap-south-1}"
ENV_NAME="${2:?Usage: $0 <region> <env> <service> [instance-id]}"
SERVICE_NAME="${3:?Usage: $0 <region> <env> <service> [instance-id]}"
INSTANCE_ID="${4:-}"

INSTANCE_EXPORT="${ENV_NAME}-${SERVICE_NAME}-instance-id"
FRONTEND_EXPORT="${ENV_NAME}-alb-frontend-tg"
BACKEND_EXPORT="${ENV_NAME}-alb-backend-tg"

log_info "AWS Region         : ${REGION}"
log_info "Environment        : ${ENV_NAME}"
log_info "Service            : ${SERVICE_NAME}"
log_info "Instance Export    : ${INSTANCE_EXPORT}"
log_info "Frontend TG Export : ${FRONTEND_EXPORT}"
log_info "Backend TG Export  : ${BACKEND_EXPORT}"
log_group_end

get_export_value() {
  local export_name="$1"
  local value

  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] [INFO] Querying CloudFormation export: ${export_name}" >&2
  value=$(aws cloudformation list-exports \
    --region "$REGION" \
    --query "Exports[?Name=='${export_name}'].Value" \
    --output text)

  if [ -z "$value" ] || [ "$value" = "None" ]; then
    log_error "CloudFormation export not found or empty: ${export_name}"
    exit 1
  fi

  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] [INFO] Resolved ${export_name} -> ${value}" >&2
  printf '%s\n' "$value"
}

log_group_start "2. Resolve EC2 Instance ID and Target Group ARNs from Exports"
if [ -z "$INSTANCE_ID" ]; then
  INSTANCE_ID=$(get_export_value "$INSTANCE_EXPORT")
else
  log_info "Using passed EC2 Instance ID: ${INSTANCE_ID}"
fi

FRONTEND_TG_ARN=$(get_export_value "$FRONTEND_EXPORT")
BACKEND_TG_ARN=$(get_export_value "$BACKEND_EXPORT")
log_group_end

log_group_start "3. Wait for EC2 Instance Running State"
log_info "Checking instance details and waiting for ${INSTANCE_ID} to reach 'running'..."
aws ec2 describe-instances \
  --region "$REGION" \
  --instance-ids "$INSTANCE_ID" \
  --query "Reservations[].Instances[].{InstanceId:InstanceId,State:State.Name,PrivateIp:PrivateIpAddress,VpcId:VpcId}" \
  --output table

aws ec2 wait instance-running \
  --region "$REGION" \
  --instance-ids "$INSTANCE_ID"

log_info "EC2 instance ${INSTANCE_ID} is now running."
log_group_end

register_and_verify() {
  local tg_arn="$1"
  local tg_label="$2"

  log_group_start "4. Register & Verify Target Group: ${tg_label}"
  log_info "Registering ${INSTANCE_ID} into ${tg_label} (${tg_arn})..."

  aws elbv2 register-targets \
    --region "$REGION" \
    --target-group-arn "$tg_arn" \
    --targets "Id=${INSTANCE_ID}"

  log_info "Fetching current target health for ${tg_label}..."
  aws elbv2 describe-target-health \
    --region "$REGION" \
    --target-group-arn "$tg_arn" \
    --targets "Id=${INSTANCE_ID}" \
    --query "TargetHealthDescriptions[].{Id:Target.Id,Port:Target.Port,State:TargetHealth.State,Reason:TargetHealth.Reason}" \
    --output table

  log_group_end
}

register_and_verify "$FRONTEND_TG_ARN" "$FRONTEND_EXPORT"
register_and_verify "$BACKEND_TG_ARN" "$BACKEND_EXPORT"

log_info "Completed target group registration for ${INSTANCE_ID}."