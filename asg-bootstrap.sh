#!/bin/bash
# ASG Cluster Bootstrap Script
# Initial instance setup, cluster discovery, and transition to member role

set -euo pipefail

# Source common utilities
source /opt/asg-cluster-coordinator/asg-common.sh

# Bootstrap-specific configuration
BOOTSTRAP_TIMEOUT=300  # 5 minutes max for bootstrap
CLUSTER_DISCOVERY_RETRIES=10

log "Starting ASG cluster bootstrap for instance ${INSTANCE_ID}"

# Setup signal handlers
setup_signal_handlers

# Notify systemd that we're starting
systemd-notify --status="Initializing cluster bootstrap"

bootstrap_instance() {
    log "Beginning bootstrap sequence"
    
    # Wait for basic dependencies
    wait_for_dependencies
    
    # Perform initial instance configuration
    configure_instance
    
    # Discover existing cluster
    discover_cluster
    
    # Prepare for cluster membership
    prepare_membership
    
    # Notify systemd we're ready to transition
    systemd-notify --ready --status="Bootstrap complete, transitioning to member"
    
    # Transition to member role
    transition_to_member
}

configure_instance() {
    log "Configuring instance for cluster participation"
    
    # Install required packages if not present
    if ! command -v redis-cli >/dev/null; then
        log "Installing redis-tools"
        yum install -y redis-tools || apt-get update && apt-get install -y redis-tools
    fi
    
    # Set hostname for easier identification
    hostnamectl set-hostname "${ASG_NAME}-${INSTANCE_ID}"
    
    # Configure local firewall rules if needed
    # This would be customized based on the clustered service requirements
    
    log "Instance configuration completed"
}

discover_cluster() {
    log "Discovering existing cluster state"
    
    local retries=$CLUSTER_DISCOVERY_RETRIES
    local cluster_exists=false
    
    while [[ $retries -gt 0 ]]; do
        if check_cluster_exists; then
            cluster_exists=true
            log "Existing cluster discovered"
            break
        else
            log "No existing cluster found, retry $retries"
            sleep 5
            ((retries--))
        fi
    done
    
    if [[ "$cluster_exists" == "true" ]]; then
        log "Joining existing cluster"
        systemd-notify --status="Joining existing cluster"
    else
        log "No existing cluster found, will participate in new cluster formation"
        systemd-notify --status="Preparing for new cluster formation"
    fi
}

check_cluster_exists() {
    # Check if any cluster members exist
    local member_count=$(redis_cmd ZCARD "asg:${ASG_NAME}:members" 2>/dev/null || echo "0")
    [[ "$member_count" -gt 0 ]]
}

prepare_membership() {
    log "Preparing for cluster membership"
    
    # Validate instance readiness
    validate_instance_readiness
    
    # Pre-register basic instance information
    local timestamp=$(date +%s)
    redis_cmd HSET "asg:${ASG_NAME}:bootstrap:${INSTANCE_ID}" \
        state bootstrap \
        started_at "${timestamp}" \
        private_ip "${PRIVATE_IP}" \
        availability_zone "${AVAILABILITY_ZONE}" >/dev/null
    
    # Set TTL for bootstrap state (cleanup if bootstrap fails)
    redis_cmd EXPIRE "asg:${ASG_NAME}:bootstrap:${INSTANCE_ID}" 600  # 10 minutes
    
    log "Membership preparation completed"
}

validate_instance_readiness() {
    log "Validating instance readiness for cluster participation"
    
    # Check network connectivity
    if ! ping -c 1 -W 3 "${REDIS_HOST}" >/dev/null 2>&1; then
        error "Cannot reach Redis host: ${REDIS_HOST}"
    fi
    
    # Check available disk space
    local available_space=$(df /tmp | awk 'NR==2 {print $4}')
    if [[ "$available_space" -lt 1048576 ]]; then  # Less than 1GB
        error "Insufficient disk space for cluster operations"
    fi
    
    # Check required services are available
    if ! systemctl is-enabled network-online.target >/dev/null; then
        log "Enabling network-online.target"
        systemctl enable network-online.target
    fi
    
    log "Instance readiness validation passed"
}

transition_to_member() {
    log "Transitioning from bootstrap to member role"
    
    # Clean up bootstrap state
    redis_cmd DEL "asg:${ASG_NAME}:bootstrap:${INSTANCE_ID}" >/dev/null
    
    # Signal successful bootstrap completion
    local timestamp=$(date +%s)
    redis_cmd ZADD "asg:${ASG_NAME}:events" "${timestamp}" "bootstrap_completed:${INSTANCE_ID}" >/dev/null
    
    # Start member service
    systemctl start asg-instance@member.service &
    
    # Wait a moment for member service to start
    sleep 2
    
    # Stop this bootstrap service
    log "Bootstrap completed successfully, member service started"
    systemd-notify --status="Bootstrap complete"
}

# Cleanup function specific to bootstrap
cleanup_bootstrap() {
    log "Cleaning up bootstrap state"
    redis_cmd DEL "asg:${ASG_NAME}:bootstrap:${INSTANCE_ID}" >/dev/null 2>&1 || true
}

# Override the common cleanup with bootstrap-specific cleanup
trap cleanup_bootstrap EXIT

# Main execution
main() {
    local start_time=$(date +%s)
    
    # Set timeout for bootstrap process
    timeout $BOOTSTRAP_TIMEOUT bootstrap_instance || {
        error "Bootstrap process timed out after ${BOOTSTRAP_TIMEOUT} seconds"
    }
    
    local end_time=$(date +%s)
    local duration=$((end_time - start_time))
    log "Bootstrap completed in ${duration} seconds"
}

# Execute main function
main "$@"