#!/bin/bash
# ASG Cluster Member Script
# Cluster membership management, heartbeats, and leader election attempts

set -euo pipefail

# Source common utilities
source /opt/asg-cluster-coordinator/asg-common.sh

# Member-specific configuration
HEARTBEAT_INTERVAL=10  # seconds
LEADER_ELECTION_INTERVAL=30  # seconds
MEMBER_TIMEOUT=60  # seconds before member is considered dead
SERVICE_TYPE="${SERVICE_TYPE:-multi-instance}"  # or single-instance
GATED_SERVICE="${GATED_SERVICE:-}"  # Service to gate based on cluster role

log "Starting ASG cluster member service for instance ${INSTANCE_ID}"

# Setup signal handlers
setup_signal_handlers

# Member state
CURRENT_STATE="member"
LAST_LEADER_ATTEMPT=0

# Notify systemd that we're starting
systemd-notify --status="Initializing cluster membership"

member_main_loop() {
    log "Entering member main loop"
    
    # Wait for dependencies
    wait_for_dependencies
    
    # Register as cluster member
    register_as_member
    
    # Notify systemd we're ready
    systemd-notify --ready --status="Active cluster member"
    
    # Main service loop
    while true; do
        member_cycle
        sleep $HEARTBEAT_INTERVAL
    done
}

register_as_member() {
    log "Registering as cluster member"
    
    # Register member with full details
    register_member
    update_member_role "member"
    
    # Add to member role set
    add_to_role "member"
    
    # Log membership event
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:events" "${timestamp}" "member_joined:${INSTANCE_ID}" >/dev/null
    
    log "Successfully registered as cluster member"
}

member_cycle() {
    # Send heartbeat
    send_member_heartbeat
    
    # Check cluster health
    check_cluster_health
    
    # Attempt leader election if appropriate
    attempt_leader_election
    
    # Manage gated service
    manage_gated_service
    
    # Update service status
    update_service_status
}

send_member_heartbeat() {
    send_heartbeat
    
    # Update member health status
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:health:${INSTANCE_ID}" \
        status healthy \
        last_check "${timestamp}" >/dev/null
}

check_cluster_health() {
    # Remove expired members
    local cutoff_time=$(($(date +%s) - MEMBER_TIMEOUT))
    local expired_members=$(redis_cmd ZRANGEBYSCORE "asg:${ASG_NAME}:members" 0 "$cutoff_time")
    
    if [[ -n "$expired_members" ]]; then
        log "Found expired members, initiating cleanup"
        cleanup_expired_members "$cutoff_time"
    fi
    
    # Check if leader is still alive
    check_leader_health
}

cleanup_expired_members() {
    local cutoff_time="$1"
    
    # Use Lua script for atomic cleanup
    local lua_script='
        local cutoff = tonumber(ARGV[1])
        local asg_name = ARGV[2]
        local timestamp = ARGV[3]
        
        local expired = redis.call("ZRANGEBYSCORE", "asg:" .. asg_name .. ":members", 0, cutoff)
        for i=1,#expired do
            redis.call("DEL", "asg:" .. asg_name .. ":member:" .. expired[i])
            redis.call("DEL", "asg:" .. asg_name .. ":health:" .. expired[i])
            redis.call("SREM", "asg:" .. asg_name .. ":roles:leader", expired[i])
            redis.call("SREM", "asg:" .. asg_name .. ":roles:slave", expired[i])
            redis.call("SREM", "asg:" .. asg_name .. ":roles:active", expired[i])
            redis.call("SREM", "asg:" .. asg_name .. ":roles:standby", expired[i])
            redis.call("ZADD", "asg:" .. asg_name .. ":events", timestamp, "member_expired:" .. expired[i])
        end
        redis.call("ZREMRANGEBYSCORE", "asg:" .. asg_name .. ":members", 0, cutoff)
        return #expired
    '
    
    local cleanup_count=$(redis_cmd EVAL "$lua_script" 1 "asg:${ASG_NAME}:members" "$cutoff_time" "$ASG_NAME" "$(date +%s)")
    
    if [[ "$cleanup_count" -gt 0 ]]; then
        log "Cleaned up $cleanup_count expired cluster members"
    fi
}

check_leader_health() {
    local current_leader=$(get_leader)
    
    if [[ -n "$current_leader" ]]; then
        # Check if leader is still sending heartbeats
        local leader_last_seen=$(redis_cmd ZSCORE "asg:${ASG_NAME}:members" "$current_leader" 2>/dev/null || echo "0")
        local current_time=$(date +%s)
        
        if [[ $((current_time - leader_last_seen)) -gt $MEMBER_TIMEOUT ]]; then
            log "Leader $current_leader appears to be dead, will attempt leadership"
            LAST_LEADER_ATTEMPT=0  # Reset cooldown
        fi
    fi
}

attempt_leader_election() {
    local current_time=$(date +%s)
    
    # Check if we should attempt leader election
    if should_attempt_leader_election "$current_time"; then
        log "Attempting leader election"
        LAST_LEADER_ATTEMPT="$current_time"
        
        if acquire_leader_lock; then
            log "Successfully became cluster leader"
            transition_to_leader
        else
            log "Failed to acquire leadership, remaining as member"
            ensure_slave_role
        fi
    fi
}

should_attempt_leader_election() {
    local current_time="$1"
    
    # Don't attempt too frequently
    if [[ $((current_time - LAST_LEADER_ATTEMPT)) -lt $LEADER_ELECTION_INTERVAL ]]; then
        return 1
    fi
    
    # Check if there's already a leader
    local current_leader=$(get_leader)
    if [[ -n "$current_leader" && "$current_leader" != "$INSTANCE_ID" ]]; then
        # Leader exists and it's not us
        return 1
    fi
    
    # No leader or we are the leader (but might need to refresh lock)
    return 0
}

ensure_slave_role() {
    # Make sure we're in the slave role set
    remove_from_role "leader"
    add_to_role "slave"
    update_member_role "slave"
}

transition_to_leader() {
    log "Transitioning to leader role"
    
    # Update our role
    update_member_role "leader"
    
    # Start leader service
    systemctl start asg-instance@leader.service &
    
    # Wait a moment for leader service to start
    sleep 2
    
    # Stop this member service
    log "Leader service started, stopping member service"
    exit 0
}

manage_gated_service() {
    if [[ -z "$GATED_SERVICE" ]]; then
        return  # No service to gate
    fi
    
    local should_be_active=$(should_service_be_active "$SERVICE_TYPE" && echo "true" || echo "false")
    local is_currently_active=$(systemctl is-active "$GATED_SERVICE" >/dev/null 2>&1 && echo "true" || echo "false")
    
    if [[ "$should_be_active" == "true" && "$is_currently_active" == "false" ]]; then
        log "Starting gated service: $GATED_SERVICE"
        start_gated_service "$GATED_SERVICE"
        add_to_role "active"
        remove_from_role "standby"
        update_service_state "active"
    elif [[ "$should_be_active" == "false" && "$is_currently_active" == "true" ]]; then
        log "Stopping gated service: $GATED_SERVICE"
        stop_gated_service "$GATED_SERVICE"
        remove_from_role "active"
        add_to_role "standby"
        update_service_state "standby"
    fi
}

update_service_status() {
    # Update cluster state summary
    local member_count=$(redis_cmd ZCARD "asg:${ASG_NAME}:members")
    local leader_id=$(get_leader)
    local active_count=$(redis_cmd SCARD "asg:${ASG_NAME}:roles:active" 2>/dev/null || echo "0")
    local standby_count=$(redis_cmd SCARD "asg:${ASG_NAME}:roles:standby" 2>/dev/null || echo "0")
    
    redis_cmd HSET "asg:${ASG_NAME}:cluster:state" \
        total_members "$member_count" \
        leader_id "$leader_id" \
        active_members "$active_count" \
        standby_members "$standby_count" \
        last_updated "$(date +%s)" >/dev/null
    
    # Update systemd status
    systemd-notify --status="Member: ${member_count} total, leader: ${leader_id}"
}

# Member-specific cleanup
cleanup_member_service() {
    log "Cleaning up member service"
    
    # Stop gated service if we're managing one
    if [[ -n "$GATED_SERVICE" ]]; then
        systemctl stop "$GATED_SERVICE" 2>/dev/null || true
    fi
    
    # Call common cleanup
    cleanup_member
}

# Override cleanup
trap cleanup_member_service EXIT

# Main execution
main() {
    log "Starting member service main function"
    member_main_loop
}

# Execute main function
main "$@"