# Scaling Events

This document contains complete details of cluster behavior during AWS Auto Scaling Group scaling events.

## Overview

AWS Auto Scaling Groups (ASG) can scale out (add instances) or scale in (remove instances) based on CloudWatch metrics, scheduled actions, or manual intervention. The cluster coordination system must handle these events gracefully while maintaining service availability and data consistency.

## ASG Scaling Event Types

### 1. Scale-Out Events (Adding Instances)

#### Event Sources
- **CloudWatch Alarms**: CPU, memory, or custom metrics exceed thresholds
- **Scheduled Scaling**: Predictable traffic patterns (daily/weekly cycles)
- **Manual Scaling**: Administrative capacity adjustments
- **Target Tracking**: Automatic adjustments to maintain target metric values

#### Scaling Timeline
```
T+0s:    ASG launches new EC2 instance
T+30s:   Instance reaches InService state
T+60s:   User data scripts begin execution
T+120s:  Bootstrap service starts cluster discovery
T+180s:  Instance joins cluster as member
T+210s:  Instance transitions to slave role
T+240s:  Instance may acquire leadership (if leader dead)
T+300s:  Gated services may start (based on role and capacity)
```

#### Cluster Integration Process
```bash
# New instance bootstrap sequence
scale_out_integration() {
    local new_instance_id="$1"
    
    echo "Processing scale-out event for instance: $new_instance_id"
    
    # Phase 1: Monitor bootstrap progress
    monitor_bootstrap_progress() {
        local timeout=300  # 5 minutes maximum
        local elapsed=0
        
        while [[ $elapsed -lt $timeout ]]; do
            local bootstrap_state=$(redis-cli EXISTS asg:${ASG_NAME}:bootstrap:${new_instance_id})
            
            if [[ $bootstrap_state -eq 1 ]]; then
                echo "Instance $new_instance_id bootstrap in progress"
                sleep 10
                elapsed=$((elapsed + 10))
            else
                # Check if joined as member
                local member_score=$(redis-cli ZSCORE asg:${ASG_NAME}:members ${new_instance_id})
                if [[ -n "$member_score" ]]; then
                    echo "Instance $new_instance_id successfully joined cluster"
                    return 0
                fi
                echo "Instance $new_instance_id bootstrap failed or incomplete"
                return 1
            fi
        done
        
        echo "Bootstrap timeout for instance $new_instance_id"
        return 1
    }
    
    # Phase 2: Validate cluster health after integration
    validate_cluster_health_post_scale_out() {
        local expected_capacity=$(redis-cli ZCARD asg:${ASG_NAME}:members)
        local leader_count=$(redis-cli SCARD asg:${ASG_NAME}:roles:leader)
        local active_count=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
        
        # Verify single leader
        if [[ $leader_count -ne 1 ]]; then
            echo "ERROR: Invalid leader count after scale-out: $leader_count"
            trigger_leader_election
        fi
        
        # Verify service capacity constraints
        case "$SERVICE_TYPE" in
            "single-instance")
                if [[ $active_count -gt 1 ]]; then
                    echo "ERROR: Multiple active services for single-instance type"
                    enforce_single_instance_constraint
                fi
                ;;
            "multi-instance")
                local max_active=${MAX_ACTIVE_SERVICES:-$expected_capacity}
                if [[ $active_count -gt $max_active ]]; then
                    echo "WARNING: Active services exceed maximum: $active_count > $max_active"
                    scale_down_active_services $((active_count - max_active))
                fi
                ;;
        esac
        
        # Log scale-out completion
        ZADD asg:${ASG_NAME}:events $(date +%s) "scale_out_complete:${new_instance_id}:capacity:${expected_capacity}"
    }
    
    monitor_bootstrap_progress && validate_cluster_health_post_scale_out
}
```

#### Service Capacity Management During Scale-Out
```bash
# Handle service activation for new instances
manage_service_activation_scale_out() {
    local new_instance_id="$1"
    
    case "$SERVICE_TYPE" in
        "single-instance")
            # Only activate if no leader or if this instance becomes leader
            local current_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
            
            if [[ "$current_leader" == "$new_instance_id" ]]; then
                echo "New instance $new_instance_id is leader, activating service"
                activate_gated_service "$new_instance_id"
            else
                echo "New instance $new_instance_id is not leader, remaining standby"
                set_service_standby "$new_instance_id"
            fi
            ;;
            
        "multi-instance")
            local current_active=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
            local max_active=${MAX_ACTIVE_SERVICES:-$(redis-cli ZCARD asg:${ASG_NAME}:members)}
            
            if [[ $current_active -lt $max_active ]]; then
                echo "Activating service on new instance $new_instance_id (capacity available)"
                activate_gated_service "$new_instance_id"
            else
                echo "New instance $new_instance_id on standby (at capacity)"
                set_service_standby "$new_instance_id"
            fi
            ;;
    esac
}
```

### 2. Scale-In Events (Removing Instances)

#### Event Sources
- **CloudWatch Alarms**: Metrics below scale-in thresholds
- **Scheduled Scaling**: Predictable low-traffic periods
- **Manual Scaling**: Administrative capacity reductions
- **Instance Health**: Unhealthy instances replaced

#### Pre-Termination Lifecycle

AWS ASG sends termination signals before actually terminating instances:

```bash
# Handle ASG termination lifecycle hook
handle_termination_lifecycle() {
    local instance_id="$1"
    local lifecycle_token="$2"
    
    echo "Processing termination lifecycle for instance: $instance_id"
    
    # Phase 1: Graceful service shutdown
    graceful_service_shutdown() {
        local instance_role=$(redis-cli HGET asg:${ASG_NAME}:member:${instance_id} role)
        
        case "$instance_role" in
            "leader")
                echo "Terminating instance is leader, initiating leadership transfer"
                
                # Release leadership immediately
                MULTI
                  DEL asg:${ASG_NAME}:leader:lock
                  DEL asg:${ASG_NAME}:leader:info
                  SREM asg:${ASG_NAME}:roles:leader ${instance_id}
                  ZADD asg:${ASG_NAME}:events $(date +%s) "leader_preemptive_release:${instance_id}:termination"
                EXEC
                
                # Stop gated service if single-instance
                if [[ "$SERVICE_TYPE" == "single-instance" && -n "$GATED_SERVICE" ]]; then
                    systemctl stop "$GATED_SERVICE"
                fi
                
                # Wait for new leader election
                wait_for_new_leader 30
                ;;
                
            "slave"|"member")
                echo "Terminating non-leader instance $instance_id"
                
                # Stop gated service if active
                local service_state=$(redis-cli HGET asg:${ASG_NAME}:member:${instance_id} service_state)
                if [[ "$service_state" == "active" && -n "$GATED_SERVICE" ]]; then
                    systemctl stop "$GATED_SERVICE"
                fi
                ;;
        esac
    }
    
    # Phase 2: Cluster membership cleanup
    cleanup_cluster_membership() {
        MULTI
          # Remove from all role sets
          SREM asg:${ASG_NAME}:roles:leader ${instance_id}
          SREM asg:${ASG_NAME}:roles:slave ${instance_id}
          SREM asg:${ASG_NAME}:roles:active ${instance_id}
          SREM asg:${ASG_NAME}:roles:standby ${instance_id}
          
          # Remove from members
          ZREM asg:${ASG_NAME}:members ${instance_id}
          
          # Clean up member metadata
          DEL asg:${ASG_NAME}:member:${instance_id}
          
          # Log termination
          ZADD asg:${ASG_NAME}:events $(date +%s) "scale_in_termination:${instance_id}"
        EXEC
        
        echo "Cluster membership cleaned up for instance $instance_id"
    }
    
    # Phase 3: Signal completion to ASG
    complete_lifecycle_action() {
        # Use AWS CLI to complete lifecycle action
        aws autoscaling complete-lifecycle-action \
            --lifecycle-hook-name "termination-hook" \
            --auto-scaling-group-name "$ASG_NAME" \
            --instance-id "$instance_id" \
            --lifecycle-action-token "$lifecycle_token" \
            --lifecycle-action-result CONTINUE
        
        echo "Lifecycle action completed for instance $instance_id"
    }
    
    # Execute phases sequentially
    graceful_service_shutdown
    cleanup_cluster_membership
    complete_lifecycle_action
}
```

#### Leadership Transfer During Scale-In
```bash
# Ensure leadership continuity during scale-in
ensure_leadership_continuity() {
    local terminating_instance="$1"
    
    # Check if terminating instance is the leader
    local current_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
    
    if [[ "$current_leader" == "$terminating_instance" ]]; then
        echo "Terminating instance is leader, orchestrating transfer"
        
        # Get eligible slaves for leadership
        local eligible_slaves=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:slave)
        
        if [[ -n "$eligible_slaves" ]]; then
            # Find most suitable successor
            local best_candidate=""
            local best_score=0
            
            for slave in $eligible_slaves; do
                if [[ "$slave" != "$terminating_instance" ]]; then
                    local last_heartbeat=$(redis-cli ZSCORE asg:${ASG_NAME}:members $slave)
                    local current_time=$(date +%s)
                    local recency=$((current_time - last_heartbeat))
                    
                    # Prefer slaves with recent heartbeats
                    local score=$((1000 - recency))
                    
                    if [[ $score -gt $best_score ]]; then
                        best_score=$score
                        best_candidate="$slave"
                    fi
                fi
            done
            
            if [[ -n "$best_candidate" ]]; then
                echo "Designating $best_candidate as preferred successor"
                
                # Set succession preference (slaves will check this)
                redis-cli SETEX asg:${ASG_NAME}:succession:preferred $best_candidate 60
                
                # Release leadership to trigger election
                redis-cli DEL asg:${ASG_NAME}:leader:lock
                
                # Wait for succession
                wait_for_successor_election "$best_candidate" 30
            else
                echo "No suitable successor found"
                redis-cli DEL asg:${ASG_NAME}:leader:lock
            fi
        else
            echo "No slaves available for leadership succession"
            redis-cli DEL asg:${ASG_NAME}:leader:lock
        fi
    fi
}
```

#### Service Redistribution During Scale-In
```bash
# Redistribute services after instance termination
redistribute_services_scale_in() {
    local terminated_instance="$1"
    
    # Check if terminated instance was running active services
    local was_active=$(redis-cli SISMEMBER asg:${ASG_NAME}:roles:active $terminated_instance)
    
    if [[ $was_active -eq 1 ]]; then
        echo "Terminated instance was running active service, redistributing"
        
        case "$SERVICE_TYPE" in
            "single-instance")
                # Service must be activated on new leader
                local new_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
                
                if [[ -n "$new_leader" ]]; then
                    echo "Activating service on new leader: $new_leader"
                    activate_gated_service "$new_leader"
                else
                    echo "No leader available, service will start when leader is elected"
                fi
                ;;
                
            "multi-instance")
                # Activate service on standby instance if any
                local standby_instances=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:standby)
                local current_active=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
                local target_active=${TARGET_ACTIVE_SERVICES:-$current_active}
                
                if [[ $current_active -lt $target_active && -n "$standby_instances" ]]; then
                    local standby_array=($standby_instances)
                    local chosen_standby="${standby_array[0]}"
                    
                    echo "Activating service on standby instance: $chosen_standby"
                    activate_gated_service "$chosen_standby"
                else
                    echo "No capacity increase needed or no standby instances available"
                fi
                ;;
        esac
    fi
}
```

### 3. Cluster Capacity Management

#### Dynamic Capacity Calculations
```bash
# Calculate optimal service distribution
calculate_service_distribution() {
    local total_instances=$(redis-cli ZCARD asg:${ASG_NAME}:members)
    local current_active=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
    
    case "$SERVICE_TYPE" in
        "single-instance")
            echo "target_active=1 max_active=1"
            ;;
            
        "multi-instance")
            # Use configuration or calculate based on capacity
            local target_active=${TARGET_ACTIVE_SERVICES}
            local max_active=${MAX_ACTIVE_SERVICES}
            
            if [[ -z "$target_active" ]]; then
                # Default to 75% of instances active
                target_active=$(( (total_instances * 3) / 4 ))
                target_active=$((target_active < 1 ? 1 : target_active))
            fi
            
            if [[ -z "$max_active" ]]; then
                # Maximum is all instances
                max_active=$total_instances
            fi
            
            echo "target_active=$target_active max_active=$max_active"
            ;;
    esac
}
```

#### Rebalancing After Scaling Events
```bash
# Rebalance service distribution after scaling
rebalance_services() {
    local event_type="$1"  # "scale_out" or "scale_in"
    
    eval $(calculate_service_distribution)
    
    local current_active=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
    local current_standby=$(redis-cli SCARD asg:${ASG_NAME}:roles:standby)
    
    echo "Current distribution: active=$current_active standby=$current_standby"
    echo "Target distribution: target_active=$target_active max_active=$max_active"
    
    if [[ $current_active -lt $target_active ]]; then
        # Need to activate more services
        local needed=$((target_active - current_active))
        local standby_instances=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:standby | head -n $needed)
        
        echo "Activating $needed services from standby"
        
        for standby_instance in $standby_instances; do
            activate_gated_service "$standby_instance"
        done
        
    elif [[ $current_active -gt $max_active ]]; then
        # Need to deactivate some services
        local excess=$((current_active - max_active))
        
        # Prefer to deactivate non-leader instances
        local active_instances=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:active)
        local current_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
        local non_leader_active=""
        
        for active_instance in $active_instances; do
            if [[ "$active_instance" != "$current_leader" ]]; then
                non_leader_active="$non_leader_active $active_instance"
            fi
        done
        
        local to_deactivate=$(echo $non_leader_active | tr ' ' '\n' | head -n $excess)
        
        echo "Deactivating $excess services"
        
        for instance in $to_deactivate; do
            deactivate_gated_service "$instance"
        done
    fi
    
    # Log rebalancing completion
    ZADD asg:${ASG_NAME}:events $(date +%s) "rebalance_complete:${event_type}:active:${current_active}:target:${target_active}"
}
```

### 4. Scaling Event Monitoring and Alerting

#### ASG Event Integration
```bash
# Monitor ASG events via CloudWatch or SNS
monitor_asg_events() {
    # Can be integrated with CloudWatch Events or SNS notifications
    local event_source="$1"  # "cloudwatch" or "sns" or "polling"
    
    case "$event_source" in
        "cloudwatch")
            # CloudWatch Events rule for ASG events
            monitor_cloudwatch_asg_events
            ;;
        "sns")
            # SNS topic subscription for ASG notifications
            monitor_sns_asg_events
            ;;
        "polling")
            # Poll ASG API for changes
            monitor_asg_api_polling
            ;;
    esac
}

# CloudWatch Events monitoring
monitor_cloudwatch_asg_events() {
    # Expected CloudWatch Events:
    # - EC2 Instance Launch Successful
    # - EC2 Instance Terminate Successful
    # - EC2 Instance Launch Unsuccessful
    # - EC2 Instance Terminate Unsuccessful
    
    echo "Monitoring CloudWatch Events for ASG: $ASG_NAME"
    
    # This would typically be handled by a CloudWatch Events rule
    # that triggers a Lambda function or sends to SQS
}

# SNS notification monitoring
monitor_sns_asg_events() {
    local sns_topic_arn="$1"
    
    echo "Monitoring SNS topic for ASG events: $sns_topic_arn"
    
    # SNS message format for ASG events:
    # {
    #   "AutoScalingGroupName": "my-asg",
    #   "ActivityId": "activity-id",
    #   "Event": "autoscaling:EC2_INSTANCE_LAUNCH",
    #   "InstanceId": "i-1234567890abcdef0",
    #   "Details": {...}
    # }
}
```

#### Health Monitoring During Scaling
```bash
# Monitor cluster health during scaling events
monitor_scaling_health() {
    local scaling_type="$1"  # "scale_out" or "scale_in"
    local expected_final_capacity="$2"
    
    local timeout=600  # 10 minutes
    local check_interval=15
    local elapsed=0
    
    echo "Monitoring scaling health: $scaling_type to capacity $expected_final_capacity"
    
    while [[ $elapsed -lt $timeout ]]; do
        local current_capacity=$(redis-cli ZCARD asg:${ASG_NAME}:members)
        local leader_count=$(redis-cli SCARD asg:${ASG_NAME}:roles:leader)
        local active_count=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
        
        echo "Current state: capacity=$current_capacity leaders=$leader_count active=$active_count"
        
        # Check for healthy state
        if [[ $current_capacity -eq $expected_final_capacity && $leader_count -eq 1 ]]; then
            echo "Scaling event completed successfully"
            
            # Final validation
            validate_cluster_consistency
            return 0
        fi
        
        # Check for error conditions
        if [[ $leader_count -gt 1 ]]; then
            echo "ERROR: Multiple leaders detected during scaling"
            trigger_leader_election
        fi
        
        if [[ $leader_count -eq 0 && $current_capacity -gt 0 ]]; then
            echo "WARNING: No leader with active cluster"
            trigger_leader_election
        fi
        
        sleep $check_interval
        elapsed=$((elapsed + check_interval))
    done
    
    echo "Scaling health monitoring timeout"
    return 1
}
```

### 5. Error Recovery During Scaling

#### Partial Scaling Failures
```bash
# Handle partial scaling failures
handle_partial_scaling_failure() {
    local scaling_event="$1"
    local failed_instances="$2"
    
    echo "Handling partial scaling failure: $scaling_event"
    echo "Failed instances: $failed_instances"
    
    case "$scaling_event" in
        "scale_out")
            # Some instances failed to join cluster
            for failed_instance in $failed_instances; do
                echo "Cleaning up failed scale-out instance: $failed_instance"
                
                # Remove any partial Redis state
                redis-cli DEL asg:${ASG_NAME}:bootstrap:${failed_instance}
                redis-cli ZREM asg:${ASG_NAME}:members ${failed_instance}
                redis-cli DEL asg:${ASG_NAME}:member:${failed_instance}
                
                # Log failure
                ZADD asg:${ASG_NAME}:events $(date +%s) "scale_out_failure:${failed_instance}"
            done
            
            # Rebalance with successful instances
            rebalance_services "scale_out"
            ;;
            
        "scale_in")
            # Some instances failed to terminate gracefully
            for failed_instance in $failed_instances; do
                echo "Force cleaning failed scale-in instance: $failed_instance"
                
                # Force cleanup Redis state
                cleanup_instance_force "$failed_instance"
                
                # Log forced cleanup
                ZADD asg:${ASG_NAME}:events $(date +%s) "scale_in_force_cleanup:${failed_instance}"
            done
            
            # Trigger new leader election if needed
            local leader_count=$(redis-cli SCARD asg:${ASG_NAME}:roles:leader)
            if [[ $leader_count -eq 0 ]]; then
                trigger_leader_election
            fi
            ;;
    esac
}
```

#### Split-Brain Prevention During Scaling
```bash
# Prevent split-brain conditions during scaling events
prevent_split_brain() {
    local current_leaders=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:leader)
    local leader_count=$(echo "$current_leaders" | wc -w)
    
    if [[ $leader_count -gt 1 ]]; then
        echo "CRITICAL: Split-brain detected with $leader_count leaders"
        echo "Leaders: $current_leaders"
        
        # Find most legitimate leader based on lock timestamp
        local legitimate_leader=""
        local latest_lock_time=0
        
        for leader in $current_leaders; do
            local lock_holder=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
            local lock_time=$(redis-cli HGET asg:${ASG_NAME}:leader:info acquired_at)
            
            if [[ "$lock_holder" == "$leader" && $lock_time -gt $latest_lock_time ]]; then
                latest_lock_time=$lock_time
                legitimate_leader="$leader"
            fi
        done
        
        if [[ -n "$legitimate_leader" ]]; then
            echo "Resolving split-brain: keeping leader $legitimate_leader"
            
            # Demote illegitimate leaders
            for leader in $current_leaders; do
                if [[ "$leader" != "$legitimate_leader" ]]; then
                    echo "Demoting illegitimate leader: $leader"
                    
                    # Force demotion
                    MULTI
                      SREM asg:${ASG_NAME}:roles:leader $leader
                      SADD asg:${ASG_NAME}:roles:slave $leader
                      HSET asg:${ASG_NAME}:member:$leader role slave
                      ZADD asg:${ASG_NAME}:events $(date +%s) "split_brain_resolution:demote:$leader"
                    EXEC
                fi
            done
        else
            echo "No legitimate leader found, triggering fresh election"
            
            # Clear all leadership and trigger election
            for leader in $current_leaders; do
                redis-cli SREM asg:${ASG_NAME}:roles:leader $leader
                redis-cli SADD asg:${ASG_NAME}:roles:slave $leader
            done
            
            redis-cli DEL asg:${ASG_NAME}:leader:lock
            redis-cli DEL asg:${ASG_NAME}:leader:info
            
            trigger_leader_election
        fi
    fi
}
```

This comprehensive scaling events documentation ensures the cluster maintains consistency and availability during all AWS Auto Scaling Group operations.