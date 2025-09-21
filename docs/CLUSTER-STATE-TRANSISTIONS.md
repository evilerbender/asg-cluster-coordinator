# Cluster State Transitions

This document contains complete details of each cluster state transition.

## Overview

The ASG cluster coordination system uses a hierarchical state machine with multiple orthogonal state dimensions. This document provides exhaustive detail on every possible state transition, including conditions, actions, and failure recovery.

## State Hierarchy

### Primary States (Mutually Exclusive)
- **Bootstrap**: Initial instance configuration and cluster discovery
- **Member**: Active cluster participant
- **Disabled**: Maintenance mode, excluded from cluster operations

### Secondary States (Requires Member)
- **Leader**: Holds Redis lock, coordinates cluster
- **Slave**: Follows leader, ready to assume leadership

### Tertiary States (Requires Leader/Slave)
- **Active**: Gated service is running
- **Standby**: Gated service is stopped

## Complete State Transition Matrix

### 1. Bootstrap State Transitions

#### Bootstrap → Member
**Trigger**: Bootstrap process completion
**Conditions**:
- Redis connectivity established
- Instance configuration complete
- Cluster discovery finished
- Dependencies satisfied

**Actions**:
```bash
# Pre-transition validation
validate_bootstrap_completion() {
    ✓ redis-cli ping == PONG
    ✓ Instance metadata available
    ✓ Required packages installed
    ✓ Network connectivity verified
    ✓ Security groups configured
}

# Atomic transition
MULTI
  # Remove bootstrap state
  DEL asg:${ASG_NAME}:bootstrap:${INSTANCE_ID}
  
  # Add to cluster membership
  ZADD asg:${ASG_NAME}:members $(date +%s) ${INSTANCE_ID}
  
  # Set member metadata
  HSET asg:${ASG_NAME}:member:${INSTANCE_ID} \
    state member \
    joined_at $(date +%s) \
    private_ip ${PRIVATE_IP} \
    availability_zone ${AVAILABILITY_ZONE}
  
  # Initialize as slave (will attempt leadership)
  SADD asg:${ASG_NAME}:roles:slave ${INSTANCE_ID}
  
  # Log transition
  ZADD asg:${ASG_NAME}:events $(date +%s) "bootstrap_to_member:${INSTANCE_ID}"
EXEC

# SystemD service transition
systemctl stop asg-instance@bootstrap.service
systemctl start asg-instance@member.service
```

**Failure Recovery**:
```bash
# Bootstrap failure scenarios
if ! validate_bootstrap_completion; then
    case $FAILURE_TYPE in
        "redis_unreachable")
            retry_with_exponential_backoff redis_connection
            ;;
        "dependencies_missing")
            reinstall_dependencies
            restart_bootstrap
            ;;
        "network_issues")
            wait_for_network_stability
            retry_bootstrap
            ;;
    esac
fi
```

#### Bootstrap → Disabled
**Trigger**: Administrative intervention or repeated bootstrap failures
**Conditions**: Manual disable signal or failure threshold exceeded

**Actions**:
```bash
# Emergency disable during bootstrap
MULTI
  DEL asg:${ASG_NAME}:bootstrap:${INSTANCE_ID}
  HSET asg:${ASG_NAME}:disabled:${INSTANCE_ID} \
    disabled_at $(date +%s) \
    reason "bootstrap_failure" \
    failure_count ${FAILURE_COUNT}
  ZADD asg:${ASG_NAME}:events $(date +%s) "bootstrap_to_disabled:${INSTANCE_ID}"
EXEC

systemctl stop asg-instance@bootstrap.service
systemctl start asg-instance@disabled.service
```

---

### 2. Member State Transitions

#### Member → Leader
**Trigger**: Successful leader lock acquisition
**Conditions**:
- No existing leader OR existing leader is dead
- Member heartbeat is current
- Redis lock acquisition succeeds

**Actions**:
```bash
# Leadership acquisition attempt
attempt_leadership() {
    # Verify eligibility
    local current_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
    local my_last_heartbeat=$(redis-cli ZSCORE asg:${ASG_NAME}:members ${INSTANCE_ID})
    local current_time=$(date +%s)
    
    # Check if we're eligible
    if [[ -n "$current_leader" ]]; then
        local leader_last_seen=$(redis-cli ZSCORE asg:${ASG_NAME}:members $current_leader)
        local leader_age=$((current_time - leader_last_seen))
        
        if [[ $leader_age -lt 45 ]]; then
            echo "Leader is alive, not attempting takeover"
            return 1
        fi
    fi
    
    # Attempt atomic leadership acquisition
    local result=$(redis-cli SET asg:${ASG_NAME}:leader:lock ${INSTANCE_ID} EX 30 NX)
    
    if [[ "$result" == "OK" ]]; then
        # Successful leadership acquisition
        MULTI
          # Update role sets
          SREM asg:${ASG_NAME}:roles:slave ${INSTANCE_ID}
          SADD asg:${ASG_NAME}:roles:leader ${INSTANCE_ID}
          
          # Set leader metadata
          HSET asg:${ASG_NAME}:leader:info \
            instance_id ${INSTANCE_ID} \
            acquired_at $(date +%s) \
            last_heartbeat $(date +%s)
          
          # Update member role
          HSET asg:${ASG_NAME}:member:${INSTANCE_ID} role leader
          
          # Log transition
          ZADD asg:${ASG_NAME}:events $(date +%s) "member_to_leader:${INSTANCE_ID}"
        EXEC
        
        # SystemD service transition
        systemctl stop asg-instance@member.service
        systemctl start asg-instance@leader.service
        
        return 0
    else
        echo "Leadership acquisition failed"
        return 1
    fi
}
```

#### Member → Slave
**Trigger**: Failed leadership attempt or existing leader detected
**Conditions**: Another instance holds leadership

**Actions**:
```bash
# Explicit slave role assignment
transition_to_slave() {
    MULTI
      # Ensure in slave role set
      SADD asg:${ASG_NAME}:roles:slave ${INSTANCE_ID}
      SREM asg:${ASG_NAME}:roles:leader ${INSTANCE_ID}
      
      # Update member metadata
      HSET asg:${ASG_NAME}:member:${INSTANCE_ID} role slave
      
      # Log transition
      ZADD asg:${ASG_NAME}:events $(date +%s) "member_to_slave:${INSTANCE_ID}"
    EXEC
    
    # SystemD service transition
    systemctl stop asg-instance@member.service
    systemctl start asg-instance@slave.service
}
```

#### Member → Disabled
**Trigger**: Administrative disable command or health failure
**Conditions**: Disable signal received or health checks failing

**Actions**:
```bash
# Graceful member disable
disable_member() {
    local disable_reason="${1:-manual}"
    
    # Stop any gated services first
    if [[ -n "$GATED_SERVICE" ]]; then
        systemctl stop "$GATED_SERVICE"
    fi
    
    MULTI
      # Remove from cluster membership
      ZREM asg:${ASG_NAME}:members ${INSTANCE_ID}
      
      # Remove from all role sets
      SREM asg:${ASG_NAME}:roles:member ${INSTANCE_ID}
      SREM asg:${ASG_NAME}:roles:slave ${INSTANCE_ID}
      SREM asg:${ASG_NAME}:roles:active ${INSTANCE_ID}
      SREM asg:${ASG_NAME}:roles:standby ${INSTANCE_ID}
      
      # Set disabled state
      HSET asg:${ASG_NAME}:disabled:${INSTANCE_ID} \
        disabled_at $(date +%s) \
        reason "$disable_reason"
      
      # Clean up member metadata
      DEL asg:${ASG_NAME}:member:${INSTANCE_ID}
      
      # Log transition
      ZADD asg:${ASG_NAME}:events $(date +%s) "member_to_disabled:${INSTANCE_ID}:${disable_reason}"
    EXEC
    
    systemctl stop asg-instance@member.service
    systemctl start asg-instance@disabled.service
}
```

---

### 3. Leader State Transitions

#### Leader → Member
**Trigger**: Leadership lost (lock expired, manual release, or failure)
**Conditions**: Redis lock no longer held by this instance

**Actions**:
```bash
# Graceful leadership release
release_leadership() {
    local release_reason="${1:-manual}"
    
    # Stop gated service if single-instance type
    if [[ "$SERVICE_TYPE" == "single-instance" && -n "$GATED_SERVICE" ]]; then
        systemctl stop "$GATED_SERVICE"
    fi
    
    MULTI
      # Release leadership
      DEL asg:${ASG_NAME}:leader:lock
      DEL asg:${ASG_NAME}:leader:info
      
      # Update role sets
      SREM asg:${ASG_NAME}:roles:leader ${INSTANCE_ID}
      SADD asg:${ASG_NAME}:roles:slave ${INSTANCE_ID}
      
      # Update member metadata
      HSET asg:${ASG_NAME}:member:${INSTANCE_ID} role slave
      
      # Log transition
      ZADD asg:${ASG_NAME}:events $(date +%s) "leader_to_member:${INSTANCE_ID}:${release_reason}"
    EXEC
    
    systemctl stop asg-instance@leader.service
    systemctl start asg-instance@member.service
}
```

#### Leader → Disabled
**Trigger**: Administrative disable or critical failure
**Conditions**: Disable signal or leader health failure

**Actions**:
```bash
# Emergency leader disable
emergency_leader_disable() {
    local disable_reason="${1:-emergency}"
    
    # CRITICAL: Release leadership immediately
    MULTI
      DEL asg:${ASG_NAME}:leader:lock
      DEL asg:${ASG_NAME}:leader:info
      SREM asg:${ASG_NAME}:roles:leader ${INSTANCE_ID}
      ZADD asg:${ASG_NAME}:events $(date +%s) "leader_emergency_disable:${INSTANCE_ID}:${disable_reason}"
    EXEC
    
    # Stop all services
    systemctl stop "$GATED_SERVICE" 2>/dev/null || true
    
    # Complete disable process
    disable_member "$disable_reason"
}
```

---

### 4. Slave State Transitions

#### Slave → Leader
**Trigger**: Leader failure detected, successful lock acquisition
**Conditions**: Current leader is unresponsive, lock acquisition succeeds

**Actions**:
```bash
# Leadership takeover by slave
takeover_leadership() {
    local previous_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
    local leader_last_seen=$(redis-cli ZSCORE asg:${ASG_NAME}:members $previous_leader)
    local current_time=$(date +%s)
    local leader_age=$((current_time - leader_last_seen))
    
    if [[ $leader_age -gt 45 ]]; then
        echo "Leader $previous_leader is dead (${leader_age}s), attempting takeover"
        
        # Attempt leadership acquisition
        local result=$(redis-cli SET asg:${ASG_NAME}:leader:lock ${INSTANCE_ID} EX 30 NX)
        
        if [[ "$result" == "OK" ]]; then
            MULTI
              # Update role sets
              SREM asg:${ASG_NAME}:roles:slave ${INSTANCE_ID}
              SADD asg:${ASG_NAME}:roles:leader ${INSTANCE_ID}
              
              # Set new leader info
              HSET asg:${ASG_NAME}:leader:info \
                instance_id ${INSTANCE_ID} \
                acquired_at $(date +%s) \
                previous_leader "$previous_leader" \
                takeover_reason "leader_timeout"
              
              # Update member role
              HSET asg:${ASG_NAME}:member:${INSTANCE_ID} role leader
              
              # Log leadership change
              ZADD asg:${ASG_NAME}:events $(date +%s) "slave_to_leader:${INSTANCE_ID}:takeover:${previous_leader}"
            EXEC
            
            systemctl stop asg-instance@slave.service
            systemctl start asg-instance@leader.service
        fi
    fi
}
```

#### Slave → Member
**Trigger**: Cluster membership change or administrative action
**Conditions**: Directed to return to general member role

**Actions**:
```bash
# Slave demotion to member
demote_to_member() {
    MULTI
      SREM asg:${ASG_NAME}:roles:slave ${INSTANCE_ID}
      HSET asg:${ASG_NAME}:member:${INSTANCE_ID} role member
      ZADD asg:${ASG_NAME}:events $(date +%s) "slave_to_member:${INSTANCE_ID}"
    EXEC
    
    systemctl stop asg-instance@slave.service
    systemctl start asg-instance@member.service
}
```

#### Slave → Disabled
**Trigger**: Health failure or administrative action
**Conditions**: Similar to member disable

**Actions**:
```bash
# Slave disable (similar to member disable)
disable_slave() {
    local disable_reason="${1:-manual}"
    
    # Stop gated service
    if [[ -n "$GATED_SERVICE" ]]; then
        systemctl stop "$GATED_SERVICE"
    fi
    
    # Execute standard member disable process
    disable_member "$disable_reason"
}
```

---

### 5. Active/Standby Service State Transitions

#### Active → Standby
**Trigger**: Service should stop running (role change, service type change)
**Conditions**: 
- Single-instance service and no longer leader
- Multi-instance service and capacity exceeded
- Administrative stop

**Actions**:
```bash
# Service deactivation
transition_to_standby() {
    local reason="${1:-role_change}"
    
    # Gracefully stop gated service
    if [[ -n "$GATED_SERVICE" ]]; then
        systemctl stop "$GATED_SERVICE"
    fi
    
    MULTI
      # Update role sets
      SREM asg:${ASG_NAME}:roles:active ${INSTANCE_ID}
      SADD asg:${ASG_NAME}:roles:standby ${INSTANCE_ID}
      
      # Update service state
      HSET asg:${ASG_NAME}:member:${INSTANCE_ID} service_state standby
      
      # Log transition
      ZADD asg:${ASG_NAME}:events $(date +%s) "active_to_standby:${INSTANCE_ID}:${reason}"
    EXEC
    
    systemctl stop asg-instance@active.service
    systemctl start asg-instance@standby.service
}
```

#### Standby → Active
**Trigger**: Service should start running (role change, capacity available)
**Conditions**:
- Single-instance service and became leader
- Multi-instance service and under capacity
- Administrative start

**Actions**:
```bash
# Service activation
transition_to_active() {
    local reason="${1:-role_change}"
    
    MULTI
      # Update role sets
      SREM asg:${ASG_NAME}:roles:standby ${INSTANCE_ID}
      SADD asg:${ASG_NAME}:roles:active ${INSTANCE_ID}
      
      # Update service state
      HSET asg:${ASG_NAME}:member:${INSTANCE_ID} service_state active
      
      # Log transition
      ZADD asg:${ASG_NAME}:events $(date +%s) "standby_to_active:${INSTANCE_ID}:${reason}"
    EXEC
    
    systemctl stop asg-instance@standby.service
    systemctl start asg-instance@active.service
    
    # Start gated service
    if [[ -n "$GATED_SERVICE" ]]; then
        systemctl start "$GATED_SERVICE"
    fi
}
```

---

### 6. Disabled State Transitions

#### Disabled → Member
**Trigger**: Re-enable signal received and health checks pass
**Conditions**:
- Re-enable signal present
- Health validation passes
- Cluster capacity available

**Actions**:
```bash
# Re-enable from disabled state
reenable_member() {
    local reenable_reason="${1:-admin_request}"
    
    # Validate re-enable conditions
    if ! validate_reenable_conditions; then
        echo "Re-enable conditions not met"
        return 1
    fi
    
    MULTI
      # Remove disabled state
      DEL asg:${ASG_NAME}:disabled:${INSTANCE_ID}
      
      # Add back to cluster
      ZADD asg:${ASG_NAME}:members $(date +%s) ${INSTANCE_ID}
      
      # Set member metadata
      HSET asg:${ASG_NAME}:member:${INSTANCE_ID} \
        state member \
        rejoined_at $(date +%s) \
        reenable_reason "$reenable_reason"
      
      # Start as slave
      SADD asg:${ASG_NAME}:roles:slave ${INSTANCE_ID}
      
      # Log re-enable
      ZADD asg:${ASG_NAME}:events $(date +%s) "disabled_to_member:${INSTANCE_ID}:${reenable_reason}"
    EXEC
    
    systemctl stop asg-instance@disabled.service
    systemctl start asg-instance@member.service
}
```

---

## Transition Validation and Error Handling

### Pre-Transition Validation
```bash
validate_transition() {
    local from_state="$1"
    local to_state="$2"
    
    case "${from_state}_to_${to_state}" in
        "bootstrap_to_member")
            validate_bootstrap_completion
            ;;
        "member_to_leader")
            validate_leadership_eligibility
            ;;
        "leader_to_member")
            validate_leadership_release
            ;;
        "slave_to_leader")
            validate_leadership_takeover
            ;;
        *)
            validate_general_transition "$from_state" "$to_state"
            ;;
    esac
}
```

### Post-Transition Verification
```bash
verify_transition() {
    local expected_state="$1"
    
    # Verify Redis state
    local redis_state=$(redis-cli HGET asg:${ASG_NAME}:member:${INSTANCE_ID} role)
    
    # Verify SystemD state
    local systemd_state=$(systemctl is-active asg-instance@${expected_state}.service)
    
    if [[ "$redis_state" != "$expected_state" || "$systemd_state" != "active" ]]; then
        echo "Transition verification failed"
        echo "Redis state: $redis_state"
        echo "SystemD state: $systemd_state"
        return 1
    fi
    
    return 0
}
```

### Rollback Procedures
```bash
rollback_transition() {
    local failed_transition="$1"
    local previous_state="$2"
    
    echo "Rolling back failed transition: $failed_transition"
    
    case "$failed_transition" in
        "member_to_leader")
            # Release any locks acquired
            redis-cli DEL asg:${ASG_NAME}:leader:lock
            # Restart member service
            systemctl stop asg-instance@leader.service
            systemctl start asg-instance@member.service
            ;;
        "leader_to_member")
            # Re-acquire leadership if possible
            attempt_leadership_reacquisition
            ;;
        *)
            # Generic rollback
            systemctl stop asg-instance@*.service
            systemctl start asg-instance@${previous_state}.service
            ;;
    esac
}
```

This comprehensive state transition documentation ensures reliable cluster behavior under all conditions and provides clear procedures for handling transition failures.