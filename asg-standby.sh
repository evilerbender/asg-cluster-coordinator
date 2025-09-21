#!/bin/bash
# ASG Cluster Standby Script
# Service state management for standby instances

set -euo pipefail

# Source common utilities
source /opt/asg-cluster-coordinator/asg-common.sh

# Standby-specific configuration
STANDBY_CHECK_INTERVAL=20     # seconds
PROMOTION_CHECK_INTERVAL=30   # seconds
GATED_SERVICE="${GATED_SERVICE:-}"  # Service to manage (kept stopped)
SERVICE_TYPE="${SERVICE_TYPE:-single-instance}"  # Default for standby

log "Starting ASG cluster standby service for instance ${INSTANCE_ID}"

# Setup signal handlers
setup_signal_handlers

# Standby state
STANDBY_START_TIME=$(date +%s)

# Notify systemd that we're starting
systemd-notify --status="Initializing standby service state"

standby_main_loop() {
    log "Entering standby main loop"
    
    # Wait for dependencies
    wait_for_dependencies
    
    # Initialize standby state
    initialize_standby_state
    
    # Notify systemd we're ready
    systemd-notify --ready --status="Service is in standby"
    
    # Main standby loop
    while true; do
        standby_cycle
        sleep $STANDBY_CHECK_INTERVAL
    done
}

initialize_standby_state() {
    log "Initializing standby service state"
    
    # Add to standby role set
    add_to_role "standby"
    remove_from_role "active"
    update_service_state "standby"
    
    # Ensure gated service is stopped
    if [[ -n "$GATED_SERVICE" ]]; then
        log "Ensuring gated service is stopped: $GATED_SERVICE"
        systemctl stop "$GATED_SERVICE" 2>/dev/null || true
    fi
    
    # Log standby state start
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "standby_started:${INSTANCE_ID}" >/dev/null
    
    log "Standby service state initialized"
}

standby_cycle() {
    # Check if we should be promoted to active
    check_promotion_eligibility
    
    # Ensure gated service remains stopped
    ensure_gated_service_stopped
    
    # Update standby status
    update_standby_status
    
    # Send standby heartbeat
    send_standby_heartbeat
}

check_promotion_eligibility() {
    local current_time=$(date +%s)
    
    if [[ $((current_time % PROMOTION_CHECK_INTERVAL)) -eq 0 ]]; then
        if should_service_be_active "$SERVICE_TYPE"; then
            log "Eligible for promotion to active state"
            transition_to_active
        fi
    fi
}

ensure_gated_service_stopped() {
    if [[ -z "$GATED_SERVICE" ]]; then
        return  # No service to manage
    fi
    
    local service_status=$(systemctl is-active "$GATED_SERVICE" 2>/dev/null || echo "inactive")
    
    if [[ "$service_status" == "active" ]]; then
        log "Gated service $GATED_SERVICE is unexpectedly active, stopping it"
        systemctl stop "$GATED_SERVICE" 2>/dev/null || {
            log "Failed to stop $GATED_SERVICE in standby mode"
        }
        
        # Log this event
        local timestamp=$(date +%s)
        redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "standby_stopped_service:${INSTANCE_ID}:${GATED_SERVICE}" >/dev/null
    fi
}

transition_to_active() {
    log "Transitioning from standby to active state"
    
    # Start active service
    systemctl start asg-instance@active.service &
    
    # Wait a moment for active service to start
    sleep 2
    
    # Stop this standby service
    log "Active service started, stopping standby service"
    exit 0
}

send_standby_heartbeat() {
    # Update standby status
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:standby:${INSTANCE_ID}" \
        last_heartbeat "$timestamp" \
        uptime "$((timestamp - STANDBY_START_TIME))" \
        service_type "$SERVICE_TYPE" >/dev/null
}

update_standby_status() {
    local uptime=$(($(date +%s) - STANDBY_START_TIME))
    local service_status=""
    
    if [[ -n "$GATED_SERVICE" ]]; then
        service_status=$(systemctl is-active "$GATED_SERVICE" 2>/dev/null || echo "inactive")
        service_status=" service: $service_status"
    fi
    
    # Update systemd status
    systemd-notify --status="Standby: uptime ${uptime}s${service_status}"
}

# Check if we're monitoring the right cluster member state
check_cluster_role_consistency() {
    # Verify we're still a cluster member
    local member_exists=$(redis_cmd ZSCORE "asg:${ASG_NAME}:members" "$INSTANCE_ID" 2>/dev/null || echo "")
    if [[ -z "$member_exists" ]]; then
        log "No longer a cluster member, exiting standby mode"
        exit 1
    fi
    
    # Check our current role
    local my_role=$(redis_cmd HGET "asg:${ASG_NAME}:member:${INSTANCE_ID}" role 2>/dev/null || echo "")
    if [[ "$my_role" != "leader" && "$my_role" != "slave" ]]; then
        log "Invalid cluster role '$my_role', cannot remain in standby"
        exit 1
    fi
}

# Monitor for specific conditions that would affect standby state
monitor_cluster_changes() {
    # For single-instance services, check if we became leader
    if [[ "$SERVICE_TYPE" == "single-instance" ]]; then
        if is_leader; then
            log "Became cluster leader, should transition to active"
            check_promotion_eligibility
        fi
    fi
    
    # For multi-instance services, we might become active if cluster allows
    if [[ "$SERVICE_TYPE" == "multi-instance" ]]; then
        # Check if there's capacity for more active instances
        local active_count=$(redis_cmd SCARD "asg:${ASG_NAME}:roles:active" 2>/dev/null || echo "0")
        local total_members=$(redis_cmd ZCARD "asg:${ASG_NAME}:members")
        
        # Simple policy: allow up to 80% of members to be active
        local max_active=$((total_members * 80 / 100))
        if [[ $max_active -lt 1 ]]; then
            max_active=1
        fi
        
        if [[ $active_count -lt $max_active ]]; then
            log "Cluster has capacity for more active instances ($active_count/$max_active)"
            check_promotion_eligibility
        fi
    fi
}

# Standby graceful shutdown
graceful_standby_shutdown() {
    log "Performing graceful standby service shutdown"
    
    # Ensure gated service is stopped
    if [[ -n "$GATED_SERVICE" ]]; then
        systemctl stop "$GATED_SERVICE" 2>/dev/null || true
    fi
    
    # Remove from standby role
    remove_from_role "standby"
    
    # Log standby end
    local timestamp=$(date +%s)
    local standby_duration=$((timestamp - STANDBY_START_TIME))
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "standby_shutdown:${INSTANCE_ID}:duration:${standby_duration}" >/dev/null
    
    # Clean up standby state
    redis_cmd DEL "asg:${ASG_NAME}:standby:${INSTANCE_ID}" >/dev/null 2>&1 || true
    
    log "Standby service shutdown completed after ${standby_duration} seconds"
}

# Override cleanup for standby-specific actions
trap graceful_standby_shutdown EXIT

# Extended standby cycle with additional monitoring
standby_cycle_extended() {
    standby_cycle
    
    # Perform periodic consistency checks
    local current_time=$(date +%s)
    if [[ $((current_time % 60)) -eq 0 ]]; then  # Every minute
        check_cluster_role_consistency
        monitor_cluster_changes
    fi
}

# Main execution
main() {
    log "Starting standby service main function"
    
    # Override the basic standby cycle with extended version
    while true; do
        standby_cycle_extended
        sleep $STANDBY_CHECK_INTERVAL
    done
}

# Execute main function
main "$@"