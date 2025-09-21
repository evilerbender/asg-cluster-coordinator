#!/bin/bash
# Common utilities for ASG cluster coordination
# Shared functions for Redis operations and cluster state management

set -euo pipefail

# Configuration
ASG_NAME="${ASG_NAME:-asg-example}"
REDIS_HOST="${REDIS_HOST:-${ASG_NAME}.asgcluster.mydomain.com}"
REDIS_PORT="${REDIS_PORT:-6379}"
INSTANCE_ID=$(curl -s http://169.254.169.254/latest/meta-data/instance-id)
PRIVATE_IP=$(curl -s http://169.254.169.254/latest/meta-data/local-ipv4)
AVAILABILITY_ZONE=$(curl -s http://169.254.169.254/latest/meta-data/placement/availability-zone)

# Logging
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [${INSTANCE_ID}] $*" >&2
    logger -t "asg-cluster" "$*"
}

error() {
    log "ERROR: $*"
    exit 1
}

# Redis operations
redis_cmd() {
    redis-cli -h "${REDIS_HOST}" -p "${REDIS_PORT}" "$@" 2>/dev/null || {
        log "Redis command failed: $*"
        return 1
    }
}

# Check Redis connectivity
check_redis() {
    redis_cmd ping >/dev/null || {
        log "Redis connectivity check failed"
        return 1
    }
}

# Cluster member operations
register_member() {
    local timestamp=$(date +%s)
    log "Registering as cluster member"
    
    redis_cmd MULTI >/dev/null
    redis_cmd ZADD "asg:${ASG_NAME}:members" "${timestamp}" "${INSTANCE_ID}" >/dev/null
    redis_cmd HSET "asg:${ASG_NAME}:member:${INSTANCE_ID}" \
        state member \
        joined_at "${timestamp}" \
        last_heartbeat "${timestamp}" \
        private_ip "${PRIVATE_IP}" \
        availability_zone "${AVAILABILITY_ZONE}" >/dev/null
    redis_cmd SADD "asg:${ASG_NAME}:roles:slave" "${INSTANCE_ID}" >/dev/null
    redis_cmd EXEC >/dev/null
}

# Send member heartbeat
send_heartbeat() {
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:members" "${timestamp}" "${INSTANCE_ID}" >/dev/null
    redis_cmd HSET "asg:${ASG_NAME}:member:${INSTANCE_ID}" last_heartbeat "${timestamp}" >/dev/null
}

# Try to acquire leader lock
acquire_leader_lock() {
    local timestamp=$(date +%s)
    local result=$(redis_cmd SET "asg:${ASG_NAME}:leader:lock" "${INSTANCE_ID}" EX 30 NX)
    
    if [[ "$result" == "OK" ]]; then
        log "Acquired leader lock"
        redis_cmd MULTI >/dev/null
        redis_cmd SREM "asg:${ASG_NAME}:roles:slave" "${INSTANCE_ID}" >/dev/null
        redis_cmd SADD "asg:${ASG_NAME}:roles:leader" "${INSTANCE_ID}" >/dev/null
        redis_cmd HSET "asg:${ASG_NAME}:leader:info" \
            instance_id "${INSTANCE_ID}" \
            acquired_at "${timestamp}" \
            last_heartbeat "${timestamp}" >/dev/null
        redis_cmd ZADD "asg:${ASG_NAME}:events" "${timestamp}" "leader_elected:${INSTANCE_ID}" >/dev/null
        redis_cmd EXEC >/dev/null
        return 0
    else
        return 1
    fi
}

# Extend leader lock
extend_leader_lock() {
    local timestamp=$(date +%s)
    redis_cmd EXPIRE "asg:${ASG_NAME}:leader:lock" 30 >/dev/null
    redis_cmd HSET "asg:${ASG_NAME}:leader:info" last_heartbeat "${timestamp}" >/dev/null
}

# Release leader lock
release_leader_lock() {
    local timestamp=$(date +%s)
    log "Releasing leader lock"
    
    redis_cmd MULTI >/dev/null
    redis_cmd DEL "asg:${ASG_NAME}:leader:lock" >/dev/null
    redis_cmd DEL "asg:${ASG_NAME}:leader:info" >/dev/null
    redis_cmd SREM "asg:${ASG_NAME}:roles:leader" "${INSTANCE_ID}" >/dev/null
    redis_cmd SADD "asg:${ASG_NAME}:roles:slave" "${INSTANCE_ID}" >/dev/null
    redis_cmd ZADD "asg:${ASG_NAME}:events" "${timestamp}" "leader_released:${INSTANCE_ID}" >/dev/null
    redis_cmd EXEC >/dev/null
}

# Check if instance is leader
is_leader() {
    local current_leader=$(redis_cmd GET "asg:${ASG_NAME}:leader:lock" 2>/dev/null || echo "")
    [[ "$current_leader" == "$INSTANCE_ID" ]]
}

# Get current leader instance ID
get_leader() {
    redis_cmd GET "asg:${ASG_NAME}:leader:lock" 2>/dev/null || echo ""
}

# Update member role
update_member_role() {
    local role="$1"
    redis_cmd HSET "asg:${ASG_NAME}:member:${INSTANCE_ID}" role "$role" >/dev/null
}

# Update service state
update_service_state() {
    local state="$1"
    redis_cmd HSET "asg:${ASG_NAME}:member:${INSTANCE_ID}" service_state "$state" >/dev/null
}

# Add to role set
add_to_role() {
    local role="$1"
    redis_cmd SADD "asg:${ASG_NAME}:roles:${role}" "${INSTANCE_ID}" >/dev/null
}

# Remove from role set
remove_from_role() {
    local role="$1"
    redis_cmd SREM "asg:${ASG_NAME}:roles:${role}" "${INSTANCE_ID}" >/dev/null
}

# Service gating functions
should_service_be_active() {
    local service_type="${1:-multi-instance}"  # multi-instance or single-instance
    
    if [[ "$service_type" == "single-instance" ]]; then
        # Only leader should be active for single-instance services
        is_leader
    else
        # Both leader and slaves can be active for multi-instance services
        local my_role=$(redis_cmd HGET "asg:${ASG_NAME}:member:${INSTANCE_ID}" role 2>/dev/null || echo "")
        [[ "$my_role" == "leader" || "$my_role" == "slave" ]]
    fi
}

# Start the gated service
start_gated_service() {
    local service_name="$1"
    log "Starting gated service: $service_name"
    systemctl start "$service_name" || {
        log "Failed to start service: $service_name"
        return 1
    }
}

# Stop the gated service
stop_gated_service() {
    local service_name="$1"
    log "Stopping gated service: $service_name"
    systemctl stop "$service_name" || {
        log "Failed to stop service: $service_name"
        return 1
    }
}

# Transition to another role
transition_to_role() {
    local new_role="$1"
    log "Transitioning to role: $new_role"
    
    # Stop current role service
    systemctl stop "asg-instance@$(systemctl show -p ActiveState asg-instance@*.service | grep -o '@.*\.service' | cut -d@ -f2 | cut -d. -f1)" 2>/dev/null || true
    
    # Start new role service
    systemctl start "asg-instance@${new_role}.service"
}

# Cleanup on exit
cleanup_member() {
    local timestamp=$(date +%s)
    log "Cleaning up cluster membership"
    
    # Release leader lock if held
    if is_leader; then
        release_leader_lock
    fi
    
    # Remove from all role sets
    redis_cmd MULTI >/dev/null
    redis_cmd ZREM "asg:${ASG_NAME}:members" "${INSTANCE_ID}" >/dev/null
    redis_cmd DEL "asg:${ASG_NAME}:member:${INSTANCE_ID}" >/dev/null
    redis_cmd SREM "asg:${ASG_NAME}:roles:leader" "${INSTANCE_ID}" >/dev/null
    redis_cmd SREM "asg:${ASG_NAME}:roles:slave" "${INSTANCE_ID}" >/dev/null
    redis_cmd SREM "asg:${ASG_NAME}:roles:active" "${INSTANCE_ID}" >/dev/null
    redis_cmd SREM "asg:${ASG_NAME}:roles:standby" "${INSTANCE_ID}" >/dev/null
    redis_cmd ZADD "asg:${ASG_NAME}:events" "${timestamp}" "member_left:${INSTANCE_ID}" >/dev/null
    redis_cmd EXEC >/dev/null
}

# Signal handlers
setup_signal_handlers() {
    trap cleanup_member EXIT
    trap 'log "Received SIGTERM, shutting down gracefully"; exit 0' TERM
    trap 'log "Received SIGINT, shutting down gracefully"; exit 0' INT
}

# Wait for dependencies
wait_for_dependencies() {
    log "Waiting for Redis connectivity..."
    local retries=30
    while ! check_redis && [[ $retries -gt 0 ]]; do
        log "Redis not available, retrying... ($retries attempts remaining)"
        sleep 2
        ((retries--))
    done
    
    if [[ $retries -eq 0 ]]; then
        error "Failed to connect to Redis after 30 attempts"
    fi
    
    log "Redis connectivity established"
}