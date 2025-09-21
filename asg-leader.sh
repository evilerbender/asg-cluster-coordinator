#!/bin/bash
# ASG Cluster Leader Script
# Leader coordination, maintain Redis lock, and leader-specific duties

set -euo pipefail

# Source common utilities
source /opt/asg-cluster-coordinator/asg-common.sh

# Leader-specific configuration
LEADER_HEARTBEAT_INTERVAL=5   # seconds (more frequent than members)
LEADER_LOCK_REFRESH_INTERVAL=15  # seconds
CLUSTER_MAINTENANCE_INTERVAL=60  # seconds
SERVICE_TYPE="${SERVICE_TYPE:-multi-instance}"  # or single-instance
GATED_SERVICE="${GATED_SERVICE:-}"  # Service to gate based on cluster role

log "Starting ASG cluster leader service for instance ${INSTANCE_ID}"

# Setup signal handlers
setup_signal_handlers

# Leader state
LAST_CLUSTER_MAINTENANCE=0
LEADERSHIP_START_TIME=$(date +%s)

# Notify systemd that we're starting
systemd-notify --status="Initializing cluster leadership"

leader_main_loop() {
    log "Entering leader main loop"
    
    # Wait for dependencies
    wait_for_dependencies
    
    # Verify leadership
    verify_leadership
    
    # Initialize leader state
    initialize_leader_state
    
    # Notify systemd we're ready
    systemd-notify --ready --status="Active cluster leader"
    
    # Main leader loop
    while true; do
        leader_cycle
        sleep $LEADER_HEARTBEAT_INTERVAL
    done
}

verify_leadership() {
    log "Verifying leadership status"
    
    if ! is_leader; then
        error "Cannot start leader service: not currently the leader"
    fi
    
    log "Leadership verified for instance ${INSTANCE_ID}"
}

initialize_leader_state() {
    log "Initializing leader state"
    
    # Ensure we're in correct role sets
    add_to_role "leader"
    remove_from_role "slave"
    update_member_role "leader"
    
    # Set leader metadata
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:leader:info" \
        instance_id "${INSTANCE_ID}" \
        started_at "${timestamp}" \
        private_ip "${PRIVATE_IP}" \
        availability_zone "${AVAILABILITY_ZONE}" >/dev/null
    
    # Log leadership start
    redis_cmd ZADD "asg:${ASG_NAME}:events" "${timestamp}" "leader_started:${INSTANCE_ID}" >/dev/null
    
    # Start gated service if appropriate
    manage_leader_gated_service
    
    log "Leader state initialized"
}

leader_cycle() {
    # Refresh leader lock
    refresh_leader_lock
    
    # Send leader heartbeat
    send_leader_heartbeat
    
    # Perform cluster maintenance
    perform_cluster_maintenance
    
    # Manage gated service
    manage_leader_gated_service
    
    # Update leader status
    update_leader_status
    
    # Check for leadership challenges
    handle_leadership_challenges
}

refresh_leader_lock() {
    local current_time=$(date +%s)
    
    if [[ $((current_time % LEADER_LOCK_REFRESH_INTERVAL)) -eq 0 ]]; then
        if ! extend_leader_lock; then
            error "Failed to refresh leader lock - leadership lost"
        fi
        log "Leader lock refreshed"
    fi
}

send_leader_heartbeat() {
    # Send regular member heartbeat
    send_heartbeat
    
    # Update leader-specific heartbeat
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:leader:info" last_heartbeat "${timestamp}" >/dev/null
}

perform_cluster_maintenance() {
    local current_time=$(date +%s)
    
    if [[ $((current_time - LAST_CLUSTER_MAINTENANCE)) -ge $CLUSTER_MAINTENANCE_INTERVAL ]]; then
        log "Performing cluster maintenance"
        LAST_CLUSTER_MAINTENANCE="$current_time"
        
        # Clean up expired members
        cleanup_cluster_members
        
        # Update cluster statistics
        update_cluster_statistics
        
        # Perform health checks
        perform_cluster_health_checks
        
        # Clean up old events
        cleanup_old_events
        
        log "Cluster maintenance completed"
    fi
}

cleanup_cluster_members() {
    local cutoff_time=$(($(date +%s) - 60))  # 60 second timeout
    
    # Use the same Lua script as in member script but with leader authority
    local lua_script='
        local cutoff = tonumber(ARGV[1])
        local asg_name = ARGV[2]
        local timestamp = ARGV[3]
        local leader_id = ARGV[4]
        
        local expired = redis.call("ZRANGEBYSCORE", "asg:" .. asg_name .. ":members", 0, cutoff)
        local cleanup_count = 0
        
        for i=1,#expired do
            -- Don'\''t clean up the leader (us)
            if expired[i] ~= leader_id then
                redis.call("DEL", "asg:" .. asg_name .. ":member:" .. expired[i])
                redis.call("DEL", "asg:" .. asg_name .. ":health:" .. expired[i])
                redis.call("SREM", "asg:" .. asg_name .. ":roles:leader", expired[i])
                redis.call("SREM", "asg:" .. asg_name .. ":roles:slave", expired[i])
                redis.call("SREM", "asg:" .. asg_name .. ":roles:active", expired[i])
                redis.call("SREM", "asg:" .. asg_name .. ":roles:standby", expired[i])
                redis.call("ZADD", "asg:" .. asg_name .. ":events", timestamp, "leader_cleaned_expired:" .. expired[i])
                cleanup_count = cleanup_count + 1
            end
        end
        
        redis.call("ZREMRANGEBYSCORE", "asg:" .. asg_name .. ":members", 0, cutoff)
        return cleanup_count
    '
    
    local cleanup_count=$(redis_cmd EVAL "$lua_script" 1 "asg:${ASG_NAME}:members" "$cutoff_time" "$ASG_NAME" "$(date +%s)" "$INSTANCE_ID")
    
    if [[ "$cleanup_count" -gt 0 ]]; then
        log "Leader cleaned up $cleanup_count expired cluster members"
    fi
}

update_cluster_statistics() {
    local timestamp=$(date +%s)
    local member_count=$(redis_cmd ZCARD "asg:${ASG_NAME}:members")
    local healthy_count=$(redis_cmd HLEN "asg:${ASG_NAME}:health:summary" 2>/dev/null || echo "0")
    local active_count=$(redis_cmd SCARD "asg:${ASG_NAME}:roles:active" 2>/dev/null || echo "0")
    local standby_count=$(redis_cmd SCARD "asg:${ASG_NAME}:roles:standby" 2>/dev/null || echo "0")
    
    # Update cluster state
    redis_cmd HSET "asg:${ASG_NAME}:cluster:state" \
        total_members "$member_count" \
        leader_id "$INSTANCE_ID" \
        healthy_members "$healthy_count" \
        active_members "$active_count" \
        standby_members "$standby_count" \
        last_updated "$timestamp" \
        leader_uptime "$((timestamp - LEADERSHIP_START_TIME))" >/dev/null
    
    # Update metrics
    redis_cmd HSET "metrics:asg:${ASG_NAME}" \
        member_count "$member_count" \
        last_leader_maintenance "$timestamp" >/dev/null
}

perform_cluster_health_checks() {
    # Check each cluster member's health
    local members=$(redis_cmd ZRANGE "asg:${ASG_NAME}:members" 0 -1)
    local healthy_count=0
    local unhealthy_count=0
    
    while IFS= read -r member_id; do
        if [[ -n "$member_id" ]]; then
            local last_seen=$(redis_cmd ZSCORE "asg:${ASG_NAME}:members" "$member_id" 2>/dev/null || echo "0")
            local current_time=$(date +%s)
            
            if [[ $((current_time - last_seen)) -lt 30 ]]; then
                # Member is healthy
                redis_cmd HSET "asg:${ASG_NAME}:health:${member_id}" status healthy >/dev/null
                ((healthy_count++))
            else
                # Member is unhealthy
                redis_cmd HSET "asg:${ASG_NAME}:health:${member_id}" status unhealthy >/dev/null
                ((unhealthy_count++))
            fi
        fi
    done <<< "$members"
    
    # Update health summary
    redis_cmd HSET "asg:${ASG_NAME}:health:summary" \
        healthy_count "$healthy_count" \
        unhealthy_count "$unhealthy_count" \
        last_leader_check "$(date +%s)" >/dev/null
}

cleanup_old_events() {
    # Keep only the last 1000 events
    redis_cmd ZREMRANGEBYRANK "asg:${ASG_NAME}:events" 0 -1001 >/dev/null
}

manage_leader_gated_service() {
    if [[ -z "$GATED_SERVICE" ]]; then
        return  # No service to gate
    fi
    
    local should_be_active=$(should_service_be_active "$SERVICE_TYPE" && echo "true" || echo "false")
    local is_currently_active=$(systemctl is-active "$GATED_SERVICE" >/dev/null 2>&1 && echo "true" || echo "false")
    
    if [[ "$should_be_active" == "true" && "$is_currently_active" == "false" ]]; then
        log "Leader starting gated service: $GATED_SERVICE"
        start_gated_service "$GATED_SERVICE"
        add_to_role "active"
        remove_from_role "standby"
        update_service_state "active"
    elif [[ "$should_be_active" == "false" && "$is_currently_active" == "true" ]]; then
        log "Leader stopping gated service: $GATED_SERVICE"
        stop_gated_service "$GATED_SERVICE"
        remove_from_role "active"
        add_to_role "standby"
        update_service_state "standby"
    fi
}

update_leader_status() {
    local uptime=$(($(date +%s) - LEADERSHIP_START_TIME))
    local member_count=$(redis_cmd ZCARD "asg:${ASG_NAME}:members")
    
    # Update systemd status
    systemd-notify --status="Leader: ${member_count} members, uptime: ${uptime}s"
}

handle_leadership_challenges() {
    # Check if our lock is still valid
    if ! is_leader; then
        error "Leadership lost - another instance has claimed leadership"
    fi
    
    # Check for split-brain scenarios
    local leader_count=$(redis_cmd SCARD "asg:${ASG_NAME}:roles:leader" 2>/dev/null || echo "0")
    if [[ "$leader_count" -gt 1 ]]; then
        log "WARNING: Multiple leaders detected (split-brain), attempting to resolve"
        resolve_split_brain
    fi
}

resolve_split_brain() {
    # In a split-brain scenario, the instance with the Redis lock should remain leader
    local lock_holder=$(get_leader)
    
    if [[ "$lock_holder" == "$INSTANCE_ID" ]]; then
        log "We hold the lock, cleaning up false leaders"
        
        # Remove all other instances from leader role
        local all_leaders=$(redis_cmd SMEMBERS "asg:${ASG_NAME}:roles:leader")
        while IFS= read -r leader_id; do
            if [[ -n "$leader_id" && "$leader_id" != "$INSTANCE_ID" ]]; then
                log "Removing false leader: $leader_id"
                redis_cmd SREM "asg:${ASG_NAME}:roles:leader" "$leader_id" >/dev/null
                redis_cmd SADD "asg:${ASG_NAME}:roles:slave" "$leader_id" >/dev/null
            fi
        done <<< "$all_leaders"
        
        # Log the resolution
        redis_cmd ZADD "asg:${ASG_NAME}:events" "$(date +%s)" "split_brain_resolved:${INSTANCE_ID}" >/dev/null
    else
        error "Split-brain detected and we don't hold the lock - stepping down"
    fi
}

# Leader graceful shutdown
graceful_leader_shutdown() {
    log "Performing graceful leader shutdown"
    
    # Stop gated service
    if [[ -n "$GATED_SERVICE" ]]; then
        systemctl stop "$GATED_SERVICE" 2>/dev/null || true
    fi
    
    # Release leadership
    release_leader_lock
    
    # Log leadership end
    local timestamp=$(date +%s)
    local leadership_duration=$((timestamp - LEADERSHIP_START_TIME))
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "leader_shutdown:${INSTANCE_ID}:duration:${leadership_duration}" >/dev/null
    
    log "Leader shutdown completed after ${leadership_duration} seconds"
    
    # Start member service to continue cluster participation
    systemctl start asg-instance@member.service &
}

# Override cleanup for leader-specific actions
trap graceful_leader_shutdown EXIT

# Main execution
main() {
    log "Starting leader service main function"
    leader_main_loop
}

# Execute main function
main "$@"