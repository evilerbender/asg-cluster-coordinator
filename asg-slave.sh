#!/bin/bash
# ASG Cluster Slave Script
# Follower role, monitor leader, and attempt leadership acquisition when appropriate

set -euo pipefail

# Source common utilities
source /opt/asg-cluster-coordinator/asg-common.sh

# Slave-specific configuration
SLAVE_HEARTBEAT_INTERVAL=10   # seconds
LEADER_MONITOR_INTERVAL=15    # seconds
LEADERSHIP_ATTEMPT_INTERVAL=30 # seconds
LEADER_TIMEOUT=45             # seconds before considering leader dead
SERVICE_TYPE="${SERVICE_TYPE:-multi-instance}"  # or single-instance
GATED_SERVICE="${GATED_SERVICE:-}"  # Service to gate based on cluster role

log "Starting ASG cluster slave service for instance ${INSTANCE_ID}"

# Setup signal handlers
setup_signal_handlers

# Slave state
LAST_LEADERSHIP_ATTEMPT=0
SLAVE_START_TIME=$(date +%s)
CURRENT_LEADER=""

# Notify systemd that we're starting
systemd-notify --status="Initializing cluster slave role"

slave_main_loop() {
    log "Entering slave main loop"
    
    # Wait for dependencies
    wait_for_dependencies
    
    # Initialize slave state
    initialize_slave_state
    
    # Notify systemd we're ready
    systemd-notify --ready --status="Active cluster slave"
    
    # Main slave loop
    while true; do
        slave_cycle
        sleep $SLAVE_HEARTBEAT_INTERVAL
    done
}

initialize_slave_state() {
    log "Initializing slave state"
    
    # Ensure we're in correct role sets
    add_to_role "slave" 
    remove_from_role "leader"
    update_member_role "slave"
    
    # Discover current leader
    CURRENT_LEADER=$(get_leader)
    if [[ -n "$CURRENT_LEADER" ]]; then
        log "Current cluster leader: $CURRENT_LEADER"
    else
        log "No current cluster leader detected"
    fi
    
    # Log slave start
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "slave_started:${INSTANCE_ID}" >/dev/null
    
    # Manage gated service based on service type
    manage_slave_gated_service
    
    log "Slave state initialized"
}

slave_cycle() {
    # Send slave heartbeat
    send_slave_heartbeat
    
    # Monitor leader health
    monitor_leader_health
    
    # Attempt leadership if appropriate
    attempt_leadership_acquisition
    
    # Manage gated service
    manage_slave_gated_service
    
    # Update slave status
    update_slave_status
}

send_slave_heartbeat() {
    # Send regular member heartbeat
    send_heartbeat
    
    # Update slave-specific status
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:member:${INSTANCE_ID}" \
        role slave \
        last_heartbeat "$timestamp" \
        slave_since "$SLAVE_START_TIME" >/dev/null
}

monitor_leader_health() {
    local current_time=$(date +%s)
    local previous_leader="$CURRENT_LEADER"
    
    # Get current leader
    CURRENT_LEADER=$(get_leader)
    
    if [[ -n "$CURRENT_LEADER" ]]; then
        # Check leader heartbeat
        local leader_last_seen=$(redis_cmd ZSCORE "asg:${ASG_NAME}:members" "$CURRENT_LEADER" 2>/dev/null || echo "0")
        local leader_age=$((current_time - leader_last_seen))
        
        if [[ $leader_age -gt $LEADER_TIMEOUT ]]; then
            log "Leader $CURRENT_LEADER appears dead (last seen ${leader_age}s ago)"
            handle_dead_leader
        elif [[ "$CURRENT_LEADER" != "$previous_leader" ]]; then
            log "Leader changed from '$previous_leader' to '$CURRENT_LEADER'"
            handle_leader_change
        fi
    else
        if [[ -n "$previous_leader" ]]; then
            log "Leader $previous_leader is no longer present"
        fi
        log "No leader detected, cluster needs leadership"
        LAST_LEADERSHIP_ATTEMPT=0  # Reset cooldown
    fi
}

handle_dead_leader() {
    log "Handling dead leader: $CURRENT_LEADER"
    
    # Log the dead leader event
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "leader_timeout:${CURRENT_LEADER}:detected_by:${INSTANCE_ID}" >/dev/null
    
    # Reset leadership attempt cooldown
    LAST_LEADERSHIP_ATTEMPT=0
    CURRENT_LEADER=""
}

handle_leader_change() {
    log "Adapting to new leader: $CURRENT_LEADER"
    
    # Log the leader change
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "leader_change_detected:${CURRENT_LEADER}:by:${INSTANCE_ID}" >/dev/null
    
    # Adapt service state to new leadership
    manage_slave_gated_service
}

attempt_leadership_acquisition() {
    local current_time=$(date +%s)
    
    if should_attempt_leadership "$current_time"; then
        log "Attempting to acquire leadership"
        LAST_LEADERSHIP_ATTEMPT="$current_time"
        
        if acquire_leader_lock; then
            log "Successfully acquired leadership!"
            transition_to_leader
        else
            local current_leader=$(get_leader)
            log "Failed to acquire leadership, current leader: $current_leader"
        fi
    fi
}

should_attempt_leadership() {
    local current_time="$1"
    
    # Don't attempt too frequently
    if [[ $((current_time - LAST_LEADERSHIP_ATTEMPT)) -lt $LEADERSHIP_ATTEMPT_INTERVAL ]]; then
        return 1
    fi
    
    # Only attempt if no leader or leader appears dead
    if [[ -z "$CURRENT_LEADER" ]]; then
        log "No leader present, attempting leadership"
        return 0
    fi
    
    # Check if current leader is responsive
    local leader_last_seen=$(redis_cmd ZSCORE "asg:${ASG_NAME}:members" "$CURRENT_LEADER" 2>/dev/null || echo "0")
    local leader_age=$((current_time - leader_last_seen))
    
    if [[ $leader_age -gt $LEADER_TIMEOUT ]]; then
        log "Leader appears dead (${leader_age}s old), attempting leadership"
        return 0
    fi
    
    return 1
}

transition_to_leader() {
    log "Transitioning from slave to leader role"
    
    # Update our role immediately
    update_member_role "leader"
    
    # Log the transition
    local timestamp=$(date +%s)
    local slave_duration=$((timestamp - SLAVE_START_TIME))
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "slave_to_leader:${INSTANCE_ID}:slave_duration:${slave_duration}" >/dev/null
    
    # Start leader service
    systemctl start asg-instance@leader.service &
    
    # Wait a moment for leader service to start
    sleep 2
    
    # Stop this slave service
    log "Leader service started, stopping slave service"
    exit 0
}

manage_slave_gated_service() {
    if [[ -z "$GATED_SERVICE" ]]; then
        return  # No service to gate
    fi
    
    local should_be_active=$(should_service_be_active "$SERVICE_TYPE" && echo "true" || echo "false")
    local is_currently_active=$(systemctl is-active "$GATED_SERVICE" >/dev/null 2>&1 && echo "true" || echo "false")
    
    if [[ "$SERVICE_TYPE" == "single-instance" ]]; then
        # For single-instance services, slaves should be in standby
        if [[ "$is_currently_active" == "true" ]]; then
            log "Stopping gated service (single-instance slave should be standby): $GATED_SERVICE"
            stop_gated_service "$GATED_SERVICE"
            remove_from_role "active"
            add_to_role "standby"
            update_service_state "standby"
        fi
    else
        # For multi-instance services, slaves can be active
        if [[ "$should_be_active" == "true" && "$is_currently_active" == "false" ]]; then
            log "Starting gated service (multi-instance slave): $GATED_SERVICE"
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
    fi
}

update_slave_status() {
    local uptime=$(($(date +%s) - SLAVE_START_TIME))
    local member_count=$(redis_cmd ZCARD "asg:${ASG_NAME}:members")
    local leader_status=""
    
    if [[ -n "$CURRENT_LEADER" ]]; then
        leader_status="leader: $CURRENT_LEADER"
    else
        leader_status="no leader"
    fi
    
    # Update systemd status
    systemd-notify --status="Slave: ${member_count} members, ${leader_status}, uptime: ${uptime}s"
}

# Monitor for unexpected role changes
check_role_consistency() {
    # Verify we haven't accidentally become leader
    if is_leader; then
        log "Detected we became leader, transitioning to leader service"
        transition_to_leader
    fi
    
    # Verify we're still in slave role set
    local is_slave=$(redis_cmd SISMEMBER "asg:${ASG_NAME}:roles:slave" "$INSTANCE_ID" 2>/dev/null || echo "0")
    if [[ "$is_slave" != "1" ]]; then
        log "No longer in slave role set, re-adding"
        add_to_role "slave"
        remove_from_role "leader"
    fi
}

# Slave graceful shutdown
graceful_slave_shutdown() {
    log "Performing graceful slave shutdown"
    
    # Stop gated service
    if [[ -n "$GATED_SERVICE" ]]; then
        systemctl stop "$GATED_SERVICE" 2>/dev/null || true
    fi
    
    # Log slave end
    local timestamp=$(date +%s)
    local slave_duration=$((timestamp - SLAVE_START_TIME))
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "slave_shutdown:${INSTANCE_ID}:duration:${slave_duration}" >/dev/null
    
    log "Slave shutdown completed after ${slave_duration} seconds"
    
    # Call common cleanup
    cleanup_member
}

# Override cleanup for slave-specific actions
trap graceful_slave_shutdown EXIT

# Extended slave cycle with consistency checks
slave_cycle_extended() {
    slave_cycle
    
    # Perform periodic consistency checks
    local current_time=$(date +%s)
    if [[ $((current_time % 60)) -eq 0 ]]; then  # Every minute
        check_role_consistency
    fi
}

# Main execution
main() {
    log "Starting slave service main function"
    
    # Override the basic slave cycle with extended version
    while true; do
        slave_cycle_extended
        sleep $SLAVE_HEARTBEAT_INTERVAL
    done
}

# Execute main function
main "$@"