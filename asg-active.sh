#!/bin/bash
# ASG Cluster Active Script
# Service state management for active instances

set -euo pipefail

# Source common utilities
source /opt/asg-cluster-coordinator/asg-common.sh

# Active-specific configuration
ACTIVE_CHECK_INTERVAL=15      # seconds
SERVICE_HEALTH_CHECK_INTERVAL=30  # seconds
GATED_SERVICE="${GATED_SERVICE:-}"  # Service to manage
SERVICE_TYPE="${SERVICE_TYPE:-multi-instance}"  # or single-instance

log "Starting ASG cluster active service for instance ${INSTANCE_ID}"

# Setup signal handlers
setup_signal_handlers

# Active state
ACTIVE_START_TIME=$(date +%s)

# Notify systemd that we're starting
systemd-notify --status="Initializing active service state"

active_main_loop() {
    log "Entering active main loop"
    
    # Wait for dependencies
    wait_for_dependencies
    
    # Initialize active state
    initialize_active_state
    
    # Notify systemd we're ready
    systemd-notify --ready --status="Service is active"
    
    # Main active loop
    while true; do
        active_cycle
        sleep $ACTIVE_CHECK_INTERVAL
    done
}

initialize_active_state() {
    log "Initializing active service state"
    
    # Verify we should be active
    if ! should_service_be_active "$SERVICE_TYPE"; then
        error "Cannot start active service: cluster role does not permit active state"
    fi
    
    # Add to active role set
    add_to_role "active"
    remove_from_role "standby"
    update_service_state "active"
    
    # Start the gated service if specified
    if [[ -n "$GATED_SERVICE" ]]; then
        log "Starting gated service: $GATED_SERVICE"
        start_gated_service "$GATED_SERVICE"
    fi
    
    # Log active state start
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "active_started:${INSTANCE_ID}" >/dev/null
    
    log "Active service state initialized"
}

active_cycle() {
    # Verify we should still be active
    check_active_eligibility
    
    # Monitor gated service health
    monitor_gated_service_health
    
    # Update active status
    update_active_status
    
    # Send active heartbeat
    send_active_heartbeat
}

check_active_eligibility() {
    if ! should_service_be_active "$SERVICE_TYPE"; then
        log "No longer eligible to be active, transitioning to standby"
        transition_to_standby
    fi
}

monitor_gated_service_health() {
    if [[ -z "$GATED_SERVICE" ]]; then
        return  # No service to monitor
    fi
    
    local current_time=$(date +%s)
    if [[ $((current_time % SERVICE_HEALTH_CHECK_INTERVAL)) -eq 0 ]]; then
        check_gated_service_health
    fi
}

check_gated_service_health() {
    local service_status=$(systemctl is-active "$GATED_SERVICE" 2>/dev/null || echo "inactive")
    
    case "$service_status" in
        "active")
            # Service is healthy
            redis_cmd HSET "asg:${ASG_NAME}:service:${INSTANCE_ID}" \
                status healthy \
                last_check "$(date +%s)" \
                service_name "$GATED_SERVICE" >/dev/null
            ;;
        "failed"|"inactive")
            # Service has failed, attempt restart
            log "Gated service $GATED_SERVICE is $service_status, attempting restart"
            restart_gated_service
            ;;
        *)
            log "Gated service $GATED_SERVICE status: $service_status"
            ;;
    esac
}

restart_gated_service() {
    log "Restarting gated service: $GATED_SERVICE"
    
    # Record the restart attempt
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "service_restart:${INSTANCE_ID}:${GATED_SERVICE}" >/dev/null
    
    # Restart the service
    systemctl restart "$GATED_SERVICE" || {
        log "Failed to restart $GATED_SERVICE, marking as unhealthy"
        redis_cmd HSET "asg:${ASG_NAME}:service:${INSTANCE_ID}" \
            status unhealthy \
            last_failure "$(date +%s)" \
            failure_reason "restart_failed" >/dev/null
    }
}

transition_to_standby() {
    log "Transitioning from active to standby state"
    
    # Start standby service
    systemctl start asg-instance@standby.service &
    
    # Wait a moment for standby service to start
    sleep 2
    
    # Stop this active service
    log "Standby service started, stopping active service"
    exit 0
}

send_active_heartbeat() {
    # Update active status
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:active:${INSTANCE_ID}" \
        last_heartbeat "$timestamp" \
        uptime "$((timestamp - ACTIVE_START_TIME))" \
        service_type "$SERVICE_TYPE" >/dev/null
}

update_active_status() {
    local uptime=$(($(date +%s) - ACTIVE_START_TIME))
    local service_status=""
    
    if [[ -n "$GATED_SERVICE" ]]; then
        service_status=$(systemctl is-active "$GATED_SERVICE" 2>/dev/null || echo "unknown")
        service_status=" service: $service_status"
    fi
    
    # Update systemd status
    systemd-notify --status="Active: uptime ${uptime}s${service_status}"
}

# Active graceful shutdown
graceful_active_shutdown() {
    log "Performing graceful active service shutdown"
    
    # Stop gated service gracefully
    if [[ -n "$GATED_SERVICE" ]]; then
        log "Stopping gated service: $GATED_SERVICE"
        systemctl stop "$GATED_SERVICE" 2>/dev/null || true
    fi
    
    # Remove from active role
    remove_from_role "active"
    
    # Log active end
    local timestamp=$(date +%s)
    local active_duration=$((timestamp - ACTIVE_START_TIME))
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "active_shutdown:${INSTANCE_ID}:duration:${active_duration}" >/dev/null
    
    # Clean up active state
    redis_cmd DEL "asg:${ASG_NAME}:active:${INSTANCE_ID}" >/dev/null 2>&1 || true
    redis_cmd DEL "asg:${ASG_NAME}:service:${INSTANCE_ID}" >/dev/null 2>&1 || true
    
    log "Active service shutdown completed after ${active_duration} seconds"
}

# Override cleanup for active-specific actions
trap graceful_active_shutdown EXIT

# Main execution
main() {
    log "Starting active service main function"
    active_main_loop
}

# Execute main function
main "$@"