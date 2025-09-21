# Service Gates - Multi-Instance

This document contains complete details of service gating for multi-instance capable services.

## Overview

Multi-instance service gating allows multiple cluster members to run the same service simultaneously. This pattern is used for stateless services that can benefit from horizontal scaling, such as web servers, load balancers, API gateways, caches, and worker processes.

Unlike single-instance services that require exclusive leadership, multi-instance services use capacity-based coordination to determine how many instances should be active at any given time.

## Multi-Instance Service Characteristics

### Service Types Suitable for Multi-Instance Gating
- **Web Servers**: Nginx, Apache, Node.js applications
- **Load Balancers**: HAProxy, Envoy, Application Load Balancer components
- **Caches**: Redis instances (in cluster mode), Memcached
- **Message Queues**: RabbitMQ nodes, Kafka brokers
- **API Gateways**: Kong, Ambassador, custom API services
- **Worker Processes**: Background job processors, data pipelines

### Key Properties
- **Stateless or Shared State**: Services can run independently or share state through external systems
- **Load Distribution**: Work is distributed across multiple active instances
- **Fault Tolerance**: Service continues operating if some instances fail
- **Capacity Management**: Number of active instances can be dynamically adjusted

## Capacity Management Strategies

### 1. Fixed Capacity
```bash
# Configuration in asg-common.sh
SERVICE_TYPE="multi-instance"
TARGET_ACTIVE_SERVICES=3
MAX_ACTIVE_SERVICES=5
MIN_ACTIVE_SERVICES=1

# Fixed capacity management
manage_fixed_capacity() {
    local current_active=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
    local current_standby=$(redis-cli SCARD asg:${ASG_NAME}:roles:standby)
    local total_available=$((current_active + current_standby))
    
    echo "Fixed capacity management: target=$TARGET_ACTIVE_SERVICES current=$current_active"
    
    if [[ $current_active -lt $TARGET_ACTIVE_SERVICES && $total_available -gt $current_active ]]; then
        # Scale up to target
        local needed=$((TARGET_ACTIVE_SERVICES - current_active))
        local available_standby=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:standby | head -n $needed)
        
        for standby_instance in $available_standby; do
            echo "Activating standby instance: $standby_instance"
            transition_standby_to_active "$standby_instance" "capacity_target"
        done
        
    elif [[ $current_active -gt $TARGET_ACTIVE_SERVICES ]]; then
        # Scale down to target
        local excess=$((current_active - TARGET_ACTIVE_SERVICES))
        scale_down_active_services $excess "capacity_target"
    fi
}
```

### 2. Dynamic Capacity Based on Load
```bash
# Dynamic capacity based on cluster metrics
manage_dynamic_capacity() {
    local cluster_size=$(redis-cli ZCARD asg:${ASG_NAME}:members)
    local current_active=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
    
    # Calculate dynamic target based on cluster size and load
    calculate_dynamic_target() {
        local base_capacity=${MIN_ACTIVE_SERVICES:-1}
        local load_factor=${LOAD_FACTOR:-0.75}
        
        # Dynamic calculation: 75% of available instances
        local dynamic_target=$(echo "$cluster_size * $load_factor" | bc -l | cut -d'.' -f1)
        
        # Apply constraints
        dynamic_target=$((dynamic_target < base_capacity ? base_capacity : dynamic_target))
        dynamic_target=$((dynamic_target > MAX_ACTIVE_SERVICES ? MAX_ACTIVE_SERVICES : dynamic_target))
        
        echo $dynamic_target
    }
    
    local target_active=$(calculate_dynamic_target)
    
    echo "Dynamic capacity management: cluster_size=$cluster_size target=$target_active current=$current_active"
    
    if [[ $current_active -lt $target_active ]]; then
        # Scale up
        local needed=$((target_active - current_active))
        scale_up_services $needed "dynamic_scaling"
        
    elif [[ $current_active -gt $target_active ]]; then
        # Scale down
        local excess=$((current_active - target_active))
        scale_down_active_services $excess "dynamic_scaling"
    fi
}
```

### 3. Metric-Based Capacity
```bash
# Capacity based on service-specific metrics
manage_metric_based_capacity() {
    local service_name="$1"
    
    # Get service-specific metrics from Redis
    local avg_cpu=$(redis-cli HGET asg:${ASG_NAME}:metrics:${service_name} avg_cpu)
    local avg_memory=$(redis-cli HGET asg:${ASG_NAME}:metrics:${service_name} avg_memory)
    local request_rate=$(redis-cli HGET asg:${ASG_NAME}:metrics:${service_name} request_rate)
    
    # Thresholds
    local cpu_scale_up_threshold=${CPU_SCALE_UP_THRESHOLD:-80}
    local cpu_scale_down_threshold=${CPU_SCALE_DOWN_THRESHOLD:-30}
    local memory_scale_up_threshold=${MEMORY_SCALE_UP_THRESHOLD:-85}
    local request_rate_threshold=${REQUEST_RATE_THRESHOLD:-1000}
    
    local scale_action="none"
    local scale_reason=""
    
    # Determine scaling action
    if [[ $(echo "$avg_cpu > $cpu_scale_up_threshold" | bc -l) -eq 1 ]] || 
       [[ $(echo "$avg_memory > $memory_scale_up_threshold" | bc -l) -eq 1 ]] ||
       [[ $(echo "$request_rate > $request_rate_threshold" | bc -l) -eq 1 ]]; then
        
        scale_action="up"
        scale_reason="metrics_high"
        
    elif [[ $(echo "$avg_cpu < $cpu_scale_down_threshold" | bc -l) -eq 1 ]] &&
         [[ $(echo "$avg_memory < 50" | bc -l) -eq 1 ]]; then
        
        scale_action="down"
        scale_reason="metrics_low"
    fi
    
    # Execute scaling action
    case "$scale_action" in
        "up")
            local current_active=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
            if [[ $current_active -lt $MAX_ACTIVE_SERVICES ]]; then
                scale_up_services 1 "$scale_reason"
            fi
            ;;
        "down")
            local current_active=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
            if [[ $current_active -gt $MIN_ACTIVE_SERVICES ]]; then
                scale_down_active_services 1 "$scale_reason"
            fi
            ;;
    esac
    
    # Log capacity decision
    ZADD asg:${ASG_NAME}:events $(date +%s) "capacity_check:${service_name}:${scale_action}:cpu:${avg_cpu}:mem:${avg_memory}:req:${request_rate}"
}
```

## Service Lifecycle Management

### 1. Service Activation
```bash
# Activate a service instance
activate_gated_service() {
    local instance_id="$1"
    local activation_reason="${2:-capacity_increase}"
    
    echo "Activating gated service on instance: $instance_id"
    
    # Pre-activation validation
    validate_activation_eligibility() {
        # Check instance health
        local last_heartbeat=$(redis-cli ZSCORE asg:${ASG_NAME}:members $instance_id)
        local current_time=$(date +%s)
        local heartbeat_age=$((current_time - last_heartbeat))
        
        if [[ $heartbeat_age -gt 60 ]]; then
            echo "Instance $instance_id heartbeat too old: ${heartbeat_age}s"
            return 1
        fi
        
        # Check capacity constraints
        local current_active=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
        if [[ $current_active -ge $MAX_ACTIVE_SERVICES ]]; then
            echo "At maximum capacity: $current_active >= $MAX_ACTIVE_SERVICES"
            return 1
        fi
        
        # Check if already active
        local is_active=$(redis-cli SISMEMBER asg:${ASG_NAME}:roles:active $instance_id)
        if [[ $is_active -eq 1 ]]; then
            echo "Instance $instance_id already active"
            return 1
        fi
        
        return 0
    }
    
    if validate_activation_eligibility; then
        # Atomic state transition
        MULTI
          # Update role sets
          SREM asg:${ASG_NAME}:roles:standby $instance_id
          SADD asg:${ASG_NAME}:roles:active $instance_id
          
          # Update service state
          HSET asg:${ASG_NAME}:member:$instance_id service_state active
          HSET asg:${ASG_NAME}:member:$instance_id activated_at $(date +%s)
          HSET asg:${ASG_NAME}:member:$instance_id activation_reason "$activation_reason"
          
          # Log activation
          ZADD asg:${ASG_NAME}:events $(date +%s) "service_activate:$instance_id:$activation_reason"
        EXEC
        
        # Start the actual service
        if [[ -n "$GATED_SERVICE" ]]; then
            echo "Starting gated service: $GATED_SERVICE"
            systemctl start "$GATED_SERVICE"
            
            # Wait for service to be ready
            wait_for_service_ready "$GATED_SERVICE" 30
            
            if [[ $? -eq 0 ]]; then
                echo "Service $GATED_SERVICE started successfully on $instance_id"
                
                # Update service health status
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_health "healthy"
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_started_at $(date +%s)
                
                # Trigger health monitoring
                start_service_health_monitoring "$instance_id"
                
            else
                echo "Service $GATED_SERVICE failed to start on $instance_id"
                
                # Rollback activation
                rollback_activation "$instance_id" "service_start_failed"
            fi
        else
            echo "No gated service configured, activation complete"
        fi
    else
        echo "Activation eligibility check failed for $instance_id"
        return 1
    fi
}
```

### 2. Service Deactivation
```bash
# Deactivate a service instance
deactivate_gated_service() {
    local instance_id="$1"
    local deactivation_reason="${2:-capacity_decrease}"
    
    echo "Deactivating gated service on instance: $instance_id"
    
    # Graceful service shutdown
    graceful_service_shutdown() {
        if [[ -n "$GATED_SERVICE" ]]; then
            echo "Stopping gated service: $GATED_SERVICE"
            
            # Stop health monitoring first
            stop_service_health_monitoring "$instance_id"
            
            # Graceful shutdown with timeout
            systemctl stop "$GATED_SERVICE"
            
            # Wait for graceful shutdown
            wait_for_service_stop "$GATED_SERVICE" 30
            
            if [[ $? -eq 0 ]]; then
                echo "Service $GATED_SERVICE stopped gracefully on $instance_id"
            else
                echo "Service $GATED_SERVICE did not stop gracefully, forcing"
                systemctl kill "$GATED_SERVICE"
                sleep 5
                systemctl kill -s KILL "$GATED_SERVICE"
            fi
        fi
    }
    
    # Execute shutdown
    graceful_service_shutdown
    
    # Update cluster state
    MULTI
      # Update role sets
      SREM asg:${ASG_NAME}:roles:active $instance_id
      SADD asg:${ASG_NAME}:roles:standby $instance_id
      
      # Update service state
      HSET asg:${ASG_NAME}:member:$instance_id service_state standby
      HSET asg:${ASG_NAME}:member:$instance_id deactivated_at $(date +%s)
      HSET asg:${ASG_NAME}:member:$instance_id deactivation_reason "$deactivation_reason"
      HSET asg:${ASG_NAME}:member:$instance_id service_health "stopped"
      
      # Log deactivation
      ZADD asg:${ASG_NAME}:events $(date +%s) "service_deactivate:$instance_id:$deactivation_reason"
    EXEC
    
    echo "Service deactivated successfully on $instance_id"
}
```

### 3. Smart Instance Selection
```bash
# Select best instances for activation/deactivation
select_instances_for_activation() {
    local count="$1"
    local reason="$2"
    
    # Get all standby instances
    local standby_instances=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:standby)
    
    if [[ -z "$standby_instances" ]]; then
        echo "No standby instances available for activation"
        return 1
    fi
    
    # Score instances based on selection criteria
    local scored_instances=""
    
    for instance in $standby_instances; do
        local score=0
        
        # Factor 1: Instance health (recent heartbeat)
        local last_heartbeat=$(redis-cli ZSCORE asg:${ASG_NAME}:members $instance)
        local current_time=$(date +%s)
        local heartbeat_age=$((current_time - last_heartbeat))
        local health_score=$((100 - heartbeat_age))
        score=$((score + health_score))
        
        # Factor 2: Resource availability
        local cpu_usage=$(redis-cli HGET asg:${ASG_NAME}:member:$instance cpu_usage 2>/dev/null || echo "0")
        local memory_usage=$(redis-cli HGET asg:${ASG_NAME}:member:$instance memory_usage 2>/dev/null || echo "0")
        local resource_score=$((200 - cpu_usage - memory_usage))
        score=$((score + resource_score))
        
        # Factor 3: Availability zone distribution
        local instance_az=$(redis-cli HGET asg:${ASG_NAME}:member:$instance availability_zone)
        local active_in_az=$(redis-cli EVAL "
            local active = redis.call('SMEMBERS', KEYS[1])
            local count = 0
            for i = 1, #active do
                local az = redis.call('HGET', KEYS[2] .. ':' .. active[i], 'availability_zone')
                if az == ARGV[1] then
                    count = count + 1
                end
            end
            return count
        " 2 asg:${ASG_NAME}:roles:active asg:${ASG_NAME}:member $instance_az)
        
        # Prefer AZs with fewer active instances
        local az_score=$((50 - (active_in_az * 10)))
        score=$((score + az_score))
        
        # Factor 4: Historical performance
        local success_rate=$(redis-cli HGET asg:${ASG_NAME}:member:$instance service_success_rate 2>/dev/null || echo "100")
        local performance_score=$((success_rate / 2))
        score=$((score + performance_score))
        
        scored_instances="$scored_instances $score:$instance"
    done
    
    # Sort by score (descending) and select top instances
    local selected=$(echo "$scored_instances" | tr ' ' '\n' | sort -nr | head -n $count | cut -d':' -f2)
    
    echo "$selected"
}

select_instances_for_deactivation() {
    local count="$1"
    local reason="$2"
    
    # Get all active instances
    local active_instances=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:active)
    
    if [[ -z "$active_instances" ]]; then
        echo "No active instances available for deactivation"
        return 1
    fi
    
    # Score instances based on deactivation criteria (lower is better)
    local scored_instances=""
    
    for instance in $active_instances; do
        local score=0
        
        # Factor 1: Avoid leader if possible
        local current_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
        if [[ "$instance" == "$current_leader" ]]; then
            score=$((score + 1000))  # Heavily penalize leader
        fi
        
        # Factor 2: Current load (prefer higher load instances)
        local cpu_usage=$(redis-cli HGET asg:${ASG_NAME}:member:$instance cpu_usage 2>/dev/null || echo "50")
        local memory_usage=$(redis-cli HGET asg:${ASG_NAME}:member:$instance memory_usage 2>/dev/null || echo "50")
        local load_penalty=$((200 - cpu_usage - memory_usage))
        score=$((score + load_penalty))
        
        # Factor 3: Service uptime (prefer recently started services)
        local started_at=$(redis-cli HGET asg:${ASG_NAME}:member:$instance service_started_at 2>/dev/null || echo "0")
        local current_time=$(date +%s)
        local uptime=$((current_time - started_at))
        local uptime_penalty=$((uptime / 60))  # Penalty for longer uptime
        score=$((score - uptime_penalty))
        
        # Factor 4: Availability zone balancing
        local instance_az=$(redis-cli HGET asg:${ASG_NAME}:member:$instance availability_zone)
        local active_in_az=$(redis-cli EVAL "
            local active = redis.call('SMEMBERS', KEYS[1])
            local count = 0
            for i = 1, #active do
                local az = redis.call('HGET', KEYS[2] .. ':' .. active[i], 'availability_zone')
                if az == ARGV[1] then
                    count = count + 1
                end
            end
            return count
        " 2 asg:${ASG_NAME}:roles:active asg:${ASG_NAME}:member $instance_az)
        
        # Prefer to deactivate from AZs with more active instances
        local az_bonus=$((active_in_az * 5))
        score=$((score - az_bonus))
        
        scored_instances="$scored_instances $score:$instance"
    done
    
    # Sort by score (ascending) and select instances with lowest scores
    local selected=$(echo "$scored_instances" | tr ' ' '\n' | sort -n | head -n $count | cut -d':' -f2)
    
    echo "$selected"
}
```

## Health Monitoring and Recovery

### 1. Service Health Monitoring
```bash
# Monitor health of active services
start_service_health_monitoring() {
    local instance_id="$1"
    
    echo "Starting health monitoring for service on $instance_id"
    
    # Background health check loop
    monitor_service_health() {
        local check_interval=${HEALTH_CHECK_INTERVAL:-30}
        local failure_threshold=${HEALTH_FAILURE_THRESHOLD:-3}
        local consecutive_failures=0
        
        while true; do
            if check_service_health "$instance_id"; then
                consecutive_failures=0
                
                # Update health status
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_health "healthy"
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id last_health_check $(date +%s)
                
            else
                consecutive_failures=$((consecutive_failures + 1))
                
                echo "Health check failed for $instance_id ($consecutive_failures/$failure_threshold)"
                
                # Update health status
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_health "unhealthy"
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id health_failures $consecutive_failures
                
                if [[ $consecutive_failures -ge $failure_threshold ]]; then
                    echo "Health failure threshold reached for $instance_id, triggering recovery"
                    
                    # Log health failure
                    ZADD asg:${ASG_NAME}:events $(date +%s) "service_health_failure:$instance_id:failures:$consecutive_failures"
                    
                    # Trigger service recovery
                    recover_failed_service "$instance_id"
                    break
                fi
            fi
            
            sleep $check_interval
        done
    }
    
    # Start monitoring in background
    monitor_service_health &
    
    # Store PID for cleanup
    local monitor_pid=$!
    redis-cli HSET asg:${ASG_NAME}:member:$instance_id health_monitor_pid $monitor_pid
}

# Check service health
check_service_health() {
    local instance_id="$1"
    
    if [[ -n "$GATED_SERVICE" ]]; then
        # Check SystemD service status
        if ! systemctl is-active --quiet "$GATED_SERVICE"; then
            echo "Service $GATED_SERVICE is not active"
            return 1
        fi
        
        # Service-specific health checks
        case "$GATED_SERVICE" in
            "nginx"|"apache2"|"httpd")
                # HTTP service health check
                curl -f -s "http://localhost:${HEALTH_CHECK_PORT:-80}/health" >/dev/null 2>&1
                ;;
            "redis-server")
                # Redis health check
                redis-cli -p ${HEALTH_CHECK_PORT:-6379} ping | grep -q PONG
                ;;
            "haproxy")
                # HAProxy health check
                curl -f -s "http://localhost:${HEALTH_CHECK_PORT:-8080}/stats" >/dev/null 2>&1
                ;;
            *)
                # Generic TCP port check
                if [[ -n "$HEALTH_CHECK_PORT" ]]; then
                    nc -z localhost "$HEALTH_CHECK_PORT"
                else
                    return 0  # No health check configured
                fi
                ;;
        esac
    else
        return 0  # No service to check
    fi
}
```

### 2. Service Recovery
```bash
# Recover failed service
recover_failed_service() {
    local instance_id="$1"
    local recovery_strategy="${RECOVERY_STRATEGY:-restart_and_replace}"
    
    echo "Recovering failed service on $instance_id using strategy: $recovery_strategy"
    
    case "$recovery_strategy" in
        "restart_only")
            # Try to restart the service in place
            restart_service_in_place "$instance_id"
            ;;
            
        "restart_and_replace")
            # Restart service and activate replacement if restart fails
            if ! restart_service_in_place "$instance_id"; then
                replace_failed_service "$instance_id"
            fi
            ;;
            
        "replace_immediately")
            # Immediately replace with standby instance
            replace_failed_service "$instance_id"
            ;;
    esac
}

# Restart service in place
restart_service_in_place() {
    local instance_id="$1"
    local max_restart_attempts=${MAX_RESTART_ATTEMPTS:-3}
    
    echo "Attempting to restart service on $instance_id"
    
    for attempt in $(seq 1 $max_restart_attempts); do
        echo "Restart attempt $attempt/$max_restart_attempts"
        
        # Stop health monitoring during restart
        stop_service_health_monitoring "$instance_id"
        
        # Restart the service
        systemctl restart "$GATED_SERVICE"
        
        # Wait for service to be ready
        if wait_for_service_ready "$GATED_SERVICE" 60; then
            echo "Service restart successful on $instance_id"
            
            # Update health status
            redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_health "healthy"
            redis-cli HSET asg:${ASG_NAME}:member:$instance_id health_failures 0
            redis-cli HSET asg:${ASG_NAME}:member:$instance_id last_restart $(date +%s)
            
            # Resume health monitoring
            start_service_health_monitoring "$instance_id"
            
            # Log successful recovery
            ZADD asg:${ASG_NAME}:events $(date +%s) "service_recovery_success:$instance_id:restart:attempt:$attempt"
            
            return 0
        else
            echo "Service restart failed on $instance_id (attempt $attempt)"
            sleep $((attempt * 10))  # Exponential backoff
        fi
    done
    
    echo "All restart attempts failed for $instance_id"
    
    # Log restart failure
    ZADD asg:${ASG_NAME}:events $(date +%s) "service_restart_failure:$instance_id:attempts:$max_restart_attempts"
    
    return 1
}

# Replace failed service with standby instance
replace_failed_service() {
    local failed_instance="$1"
    
    echo "Replacing failed service instance: $failed_instance"
    
    # Deactivate failed instance
    deactivate_gated_service "$failed_instance" "health_failure"
    
    # Mark instance as unhealthy
    redis-cli HSET asg:${ASG_NAME}:member:$failed_instance service_health "failed"
    redis-cli HSET asg:${ASG_NAME}:member:$failed_instance failure_replaced_at $(date +%s)
    
    # Find replacement instance
    local replacement_instance=$(select_instances_for_activation 1 "replacement")
    
    if [[ -n "$replacement_instance" ]]; then
        echo "Activating replacement instance: $replacement_instance"
        activate_gated_service "$replacement_instance" "health_replacement"
        
        # Log replacement
        ZADD asg:${ASG_NAME}:events $(date +%s) "service_replacement:$failed_instance:$replacement_instance"
        
    else
        echo "No standby instances available for replacement"
        
        # Log replacement failure
        ZADD asg:${ASG_NAME}:events $(date +%s) "service_replacement_failure:$failed_instance:no_standby"
        
        # Could trigger alert or attempt to scale out ASG
    fi
}
```

This comprehensive multi-instance service gating documentation provides detailed procedures for managing horizontally scalable services within the ASG cluster coordination system.