#!/bin/bash
# ASG Cluster Disabled Script
# Maintenance mode script for cluster member exclusion

set -euo pipefail

# Source common utilities
source /opt/asg-cluster-coordinator/asg-common.sh

# Disabled-specific configuration
DISABLED_CHECK_INTERVAL=30    # seconds
REENABLE_CHECK_INTERVAL=60    # seconds
GATED_SERVICE="${GATED_SERVICE:-}"  # Service to keep stopped
DISABLE_REASON="${DISABLE_REASON:-manual}"  # Reason for disable

log "Starting ASG cluster disabled service for instance ${INSTANCE_ID}"

# Setup signal handlers
setup_signal_handlers

# Disabled state
DISABLED_START_TIME=$(date +%s)

# Notify systemd that we're starting
systemd-notify --status="Initializing disabled state"

disabled_main_loop() {
    log "Entering disabled main loop"
    
    # Wait for dependencies
    wait_for_dependencies
    
    # Initialize disabled state
    initialize_disabled_state
    
    # Notify systemd we're ready
    systemd-notify --ready --status="Instance disabled for maintenance"
    
    # Main disabled loop
    while true; do
        disabled_cycle
        sleep $DISABLED_CHECK_INTERVAL
    done
}

initialize_disabled_state() {
    log "Initializing disabled state (reason: $DISABLE_REASON)"
    
    # Remove from all active roles
    remove_from_role "member"
    remove_from_role "leader" 
    remove_from_role "slave"
    remove_from_role "active"
    remove_from_role "standby"
    
    # Set disabled state
    update_service_state "disabled"
    
    # Remove from cluster membership temporarily
    redis_cmd ZREM "asg:${ASG_NAME}:members" "$INSTANCE_ID" >/dev/null
    
    # Stop any gated services
    if [[ -n "$GATED_SERVICE" ]]; then
        log "Stopping gated service for maintenance: $GATED_SERVICE"
        systemctl stop "$GATED_SERVICE" 2>/dev/null || true
    fi
    
    # Set disabled metadata
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:disabled:${INSTANCE_ID}" \
        disabled_at "$timestamp" \
        reason "$DISABLE_REASON" \
        private_ip "$PRIVATE_IP" \
        availability_zone "$AVAILABILITY_ZONE" >/dev/null
    
    # Log disabled event
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "disabled:${INSTANCE_ID}:reason:${DISABLE_REASON}" >/dev/null
    
    log "Disabled state initialized"
}

disabled_cycle() {
    # Check for re-enable conditions
    check_reenable_conditions
    
    # Ensure services remain stopped
    ensure_services_stopped
    
    # Update disabled status
    update_disabled_status
    
    # Send disabled heartbeat
    send_disabled_heartbeat
}

check_reenable_conditions() {
    local current_time=$(date +%s)
    
    if [[ $((current_time % REENABLE_CHECK_INTERVAL)) -eq 0 ]]; then
        # Check for re-enable signal
        local reenable_signal=$(redis_cmd GET "asg:${ASG_NAME}:reenable:${INSTANCE_ID}" 2>/dev/null || echo "")
        
        if [[ -n "$reenable_signal" ]]; then
            log "Re-enable signal received: $reenable_signal"
            handle_reenable_request "$reenable_signal"
        fi
        
        # Check for automatic re-enable conditions
        check_automatic_reenable
    fi
}

handle_reenable_request() {
    local reenable_reason="$1"
    
    log "Processing re-enable request: $reenable_reason"
    
    # Clear the re-enable signal
    redis_cmd DEL "asg:${ASG_NAME}:reenable:${INSTANCE_ID}" >/dev/null
    
    # Validate re-enable conditions
    if validate_reenable_conditions; then
        log "Re-enable conditions met, transitioning to member"
        transition_to_member "$reenable_reason"
    else
        log "Re-enable conditions not met, remaining disabled"
        
        # Log the failed re-enable attempt
        local timestamp=$(date +%s)
        redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "reenable_failed:${INSTANCE_ID}:reason:validation_failed" >/dev/null
    fi
}

validate_reenable_conditions() {
    # Check if Redis is still accessible
    if ! check_redis; then
        log "Redis not accessible, cannot re-enable"
        return 1
    fi
    
    # Check if instance is healthy
    if ! validate_instance_health; then
        log "Instance health check failed, cannot re-enable"
        return 1
    fi
    
    # Check cluster capacity
    local member_count=$(redis_cmd ZCARD "asg:${ASG_NAME}:members")
    local max_members=10  # This could be configurable
    
    if [[ $member_count -ge $max_members ]]; then
        log "Cluster at capacity ($member_count/$max_members), cannot re-enable"
        return 1
    fi
    
    return 0
}

validate_instance_health() {
    # Check disk space
    local available_space=$(df /tmp | awk 'NR==2 {print $4}')
    if [[ "$available_space" -lt 1048576 ]]; then  # Less than 1GB
        log "Insufficient disk space: ${available_space}KB"
        return 1
    fi
    
    # Check memory usage
    local memory_usage=$(free | awk 'NR==2{printf "%.0f", $3*100/$2}')
    if [[ "$memory_usage" -gt 95 ]]; then
        log "Memory usage too high: ${memory_usage}%"
        return 1
    fi
    
    # Check if required services are available
    if [[ -n "$GATED_SERVICE" ]]; then
        if ! systemctl status "$GATED_SERVICE" >/dev/null 2>&1; then
            log "Gated service $GATED_SERVICE is not available"
            return 1
        fi
    fi
    
    return 0
}

check_automatic_reenable() {
    # Check if we've been disabled for too long (could indicate a problem)
    local current_time=$(date +%s)
    local disabled_duration=$((current_time - DISABLED_START_TIME))
    local max_disabled_time=3600  # 1 hour
    
    if [[ $disabled_duration -gt $max_disabled_time ]]; then
        log "Been disabled for ${disabled_duration}s, checking automatic re-enable"
        
        # Only auto-enable if the disable reason allows it
        case "$DISABLE_REASON" in
            "manual"|"maintenance")
                log "Manual/maintenance disable, not auto-enabling"
                ;;
            "health"|"temporary")
                log "Health/temporary disable, attempting auto-enable"
                handle_reenable_request "automatic_timeout"
                ;;
        esac
    fi
}

ensure_services_stopped() {
    if [[ -z "$GATED_SERVICE" ]]; then
        return  # No service to manage
    fi
    
    local service_status=$(systemctl is-active "$GATED_SERVICE" 2>/dev/null || echo "inactive")
    
    if [[ "$service_status" == "active" ]]; then
        log "Gated service $GATED_SERVICE is unexpectedly active, stopping it"
        systemctl stop "$GATED_SERVICE" 2>/dev/null || {
            log "Failed to stop $GATED_SERVICE in disabled mode"
        }
        
        # Log this event
        local timestamp=$(date +%s)
        redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "disabled_stopped_service:${INSTANCE_ID}:${GATED_SERVICE}" >/dev/null
    fi
}

transition_to_member() {
    local reenable_reason="$1"
    
    log "Transitioning from disabled to member state (reason: $reenable_reason)"
    
    # Clean up disabled state
    cleanup_disabled_state "$reenable_reason"
    
    # Start member service
    systemctl start asg-instance@member.service &
    
    # Wait a moment for member service to start
    sleep 2
    
    # Stop this disabled service
    log "Member service started, stopping disabled service"
    exit 0
}

cleanup_disabled_state() {
    local reenable_reason="$1"
    
    # Remove disabled metadata
    redis_cmd DEL "asg:${ASG_NAME}:disabled:${INSTANCE_ID}" >/dev/null
    
    # Log re-enable event
    local timestamp=$(date +%s)
    local disabled_duration=$((timestamp - DISABLED_START_TIME))
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "reenabled:${INSTANCE_ID}:reason:${reenable_reason}:duration:${disabled_duration}" >/dev/null
}

send_disabled_heartbeat() {
    # Update disabled status (minimal heartbeat)
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:disabled:${INSTANCE_ID}" \
        last_heartbeat "$timestamp" \
        uptime "$((timestamp - DISABLED_START_TIME))" >/dev/null
}

update_disabled_status() {
    local uptime=$(($(date +%s) - DISABLED_START_TIME))
    
    # Update systemd status
    systemd-notify --status="Disabled: reason=${DISABLE_REASON}, uptime ${uptime}s"
}

# Administrative functions for manual control
handle_admin_commands() {
    # Check for admin commands
    local admin_cmd=$(redis_cmd GET "asg:${ASG_NAME}:admin:${INSTANCE_ID}" 2>/dev/null || echo "")
    
    if [[ -n "$admin_cmd" ]]; then
        log "Received admin command: $admin_cmd"
        
        # Clear the command
        redis_cmd DEL "asg:${ASG_NAME}:admin:${INSTANCE_ID}" >/dev/null
        
        case "$admin_cmd" in
            "reenable")
                handle_reenable_request "admin_command"
                ;;
            "health_check")
                perform_admin_health_check
                ;;
            "force_reenable")
                force_reenable
                ;;
            *)
                log "Unknown admin command: $admin_cmd"
                ;;
        esac
    fi
}

perform_admin_health_check() {
    log "Performing administrative health check"
    
    local health_status="healthy"
    local health_details=""
    
    # Run health validations
    if ! validate_instance_health; then
        health_status="unhealthy"
        health_details="instance_health_failed"
    elif ! check_redis; then
        health_status="unhealthy" 
        health_details="redis_connectivity_failed"
    fi
    
    # Store health check result
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:admin_health:${INSTANCE_ID}" \
        status "$health_status" \
        details "$health_details" \
        checked_at "$timestamp" >/dev/null
    
    log "Admin health check completed: $health_status"
}

force_reenable() {
    log "Force re-enable requested, bypassing normal validations"
    
    # Log the force re-enable
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "force_reenable:${INSTANCE_ID}" >/dev/null
    
    # Transition immediately
    transition_to_member "force_admin"
}

# Disabled graceful shutdown
graceful_disabled_shutdown() {
    log "Performing graceful disabled service shutdown"
    
    # Ensure gated service is stopped
    if [[ -n "$GATED_SERVICE" ]]; then
        systemctl stop "$GATED_SERVICE" 2>/dev/null || true
    fi
    
    # Log disabled end
    local timestamp=$(date +%s)
    local disabled_duration=$((timestamp - DISABLED_START_TIME))
    redis_cmd ZADD "asg:${ASG_NAME}:events" "$timestamp" "disabled_shutdown:${INSTANCE_ID}:duration:${disabled_duration}" >/dev/null
    
    # Clean up disabled state
    redis_cmd DEL "asg:${ASG_NAME}:disabled:${INSTANCE_ID}" >/dev/null 2>&1 || true
    redis_cmd DEL "asg:${ASG_NAME}:admin_health:${INSTANCE_ID}" >/dev/null 2>&1 || true
    
    log "Disabled service shutdown completed after ${disabled_duration} seconds"
}

# Override cleanup for disabled-specific actions
trap graceful_disabled_shutdown EXIT

# Extended disabled cycle with admin command handling
disabled_cycle_extended() {
    disabled_cycle
    
    # Handle admin commands
    handle_admin_commands
}

# Main execution
main() {
    log "Starting disabled service main function"
    
    # Override the basic disabled cycle with extended version
    while true; do
        disabled_cycle_extended
        sleep $DISABLED_CHECK_INTERVAL
    done
}

# Execute main function
main "$@"