# Service Gates - Single-Instance

This document contains complete details of service gating for single-instance services that require exclusive leadership.

## Overview

Single-instance service gating ensures that exactly one instance of a service runs across the entire cluster at any given time. This pattern is essential for services that cannot run concurrently due to state conflicts, resource contention, or data consistency requirements.

The single-instance pattern uses Redis-based leadership coordination to ensure only the cluster leader runs the gated service, with automatic failover when leadership changes.

## Single-Instance Service Characteristics

### Service Types Requiring Single-Instance Gating
- **Databases**: MySQL primary, PostgreSQL primary, MongoDB primary
- **Message Queue Leaders**: RabbitMQ cluster coordinator, ActiveMQ master
- **Scheduler Services**: Cron job coordinators, task schedulers
- **Migration Services**: Database migration runners, data synchronization
- **Lock Managers**: Distributed lock services, session coordinators
- **Configuration Management**: Consul agent leaders, etcd leaders
- **Backup Coordinators**: Centralized backup orchestrators
- **Log Aggregators**: Centralized log collection services

### Key Properties
- **Exclusive Execution**: Only one instance can run at a time
- **Leader Dependency**: Service only runs on the cluster leader
- **Automatic Failover**: Service moves to new leader when leadership changes
- **State Preservation**: Service state must be externalized or transferable

## Leadership-Based Service Coordination

### 1. Leader Election and Service Activation
```bash
# Service activation tied to leadership
handle_leadership_acquired() {
    local instance_id="$1"
    local previous_leader="$2"
    
    echo "Leadership acquired by $instance_id, activating single-instance service"
    
    # Pre-activation checks
    validate_single_instance_activation() {
        # Verify no other instances are running the service
        local active_instances=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:active)
        
        if [[ -n "$active_instances" ]]; then
            echo "WARNING: Found existing active instances for single-instance service"
            
            for active_instance in $active_instances; do
                if [[ "$active_instance" != "$instance_id" ]]; then
                    echo "Force stopping service on non-leader instance: $active_instance"
                    force_stop_service_on_instance "$active_instance"
                fi
            done
        fi
        
        # Verify leadership lock is held
        local lock_holder=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
        if [[ "$lock_holder" != "$instance_id" ]]; then
            echo "ERROR: Leadership lock not held by $instance_id"
            return 1
        fi
        
        return 0
    }
    
    if validate_single_instance_activation; then
        # Wait for previous leader cleanup if applicable
        if [[ -n "$previous_leader" ]]; then
            wait_for_previous_leader_cleanup "$previous_leader" 30
        fi
        
        # Atomic state transition
        MULTI
          # Clear all active instances (safety measure)
          DEL asg:${ASG_NAME}:roles:active
          DEL asg:${ASG_NAME}:roles:standby
          
          # Set this instance as active
          SADD asg:${ASG_NAME}:roles:active $instance_id
          
          # Set all other members as standby
          local all_members=$(redis-cli ZRANGE asg:${ASG_NAME}:members 0 -1)
          for member in $all_members; do
              if [[ "$member" != "$instance_id" ]]; then
                  SADD asg:${ASG_NAME}:roles:standby $member
                  HSET asg:${ASG_NAME}:member:$member service_state standby
              fi
          done
          
          # Update leader service state
          HSET asg:${ASG_NAME}:member:$instance_id service_state active
          HSET asg:${ASG_NAME}:member:$instance_id activated_at $(date +%s)
          HSET asg:${ASG_NAME}:member:$instance_id activation_reason "leadership_acquired"
          
          # Log activation
          ZADD asg:${ASG_NAME}:events $(date +%s) "single_instance_activate:$instance_id:previous:$previous_leader"
        EXEC
        
        # Start the gated service
        start_single_instance_service "$instance_id"
        
    else
        echo "Single-instance activation validation failed"
        return 1
    fi
}

# Start the actual service
start_single_instance_service() {
    local instance_id="$1"
    
    if [[ -n "$GATED_SERVICE" ]]; then
        echo "Starting single-instance service: $GATED_SERVICE on $instance_id"
        
        # Pre-start preparations
        prepare_service_startup() {
            # Check for service-specific requirements
            case "$GATED_SERVICE" in
                "mysql"|"mariadb")
                    # Ensure data directory is accessible
                    test -d /var/lib/mysql && chown -R mysql:mysql /var/lib/mysql
                    ;;
                "postgresql")
                    # Ensure PostgreSQL data directory
                    test -d /var/lib/postgresql && chown -R postgres:postgres /var/lib/postgresql
                    ;;
                "mongodb"|"mongod")
                    # Ensure MongoDB data directory
                    test -d /var/lib/mongodb && chown -R mongodb:mongodb /var/lib/mongodb
                    ;;
            esac
        }
        
        prepare_service_startup
        
        # Start service with monitoring
        systemctl start "$GATED_SERVICE"
        
        # Wait for service readiness
        if wait_for_service_ready "$GATED_SERVICE" 60; then
            echo "Single-instance service $GATED_SERVICE started successfully"
            
            # Update service status
            redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_health "healthy"
            redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_started_at $(date +%s)
            
            # Start health monitoring
            start_single_instance_health_monitoring "$instance_id"
            
            # Log successful startup
            ZADD asg:${ASG_NAME}:events $(date +%s) "single_instance_started:$instance_id:$GATED_SERVICE"
            
        else
            echo "Single-instance service $GATED_SERVICE failed to start"
            
            # Rollback activation
            rollback_single_instance_activation "$instance_id" "service_start_failed"
            
            return 1
        fi
    else
        echo "No gated service configured for single-instance mode"
    fi
}
```

### 2. Leadership Loss and Service Deactivation
```bash
# Handle leadership loss
handle_leadership_lost() {
    local instance_id="$1"
    local new_leader="$2"
    local loss_reason="${3:-unknown}"
    
    echo "Leadership lost by $instance_id (reason: $loss_reason), deactivating single-instance service"
    
    # Immediate service shutdown
    stop_single_instance_service "$instance_id" "leadership_lost"
    
    # Update cluster state
    MULTI
      # Remove from active role
      SREM asg:${ASG_NAME}:roles:active $instance_id
      SADD asg:${ASG_NAME}:roles:standby $instance_id
      
      # Update service state
      HSET asg:${ASG_NAME}:member:$instance_id service_state standby
      HSET asg:${ASG_NAME}:member:$instance_id deactivated_at $(date +%s)
      HSET asg:${ASG_NAME}:member:$instance_id deactivation_reason "leadership_lost:$loss_reason"
      
      # Log deactivation
      ZADD asg:${ASG_NAME}:events $(date +%s) "single_instance_deactivate:$instance_id:reason:$loss_reason:new_leader:$new_leader"
    EXEC
    
    echo "Single-instance service deactivated on $instance_id"
}

# Stop single-instance service
stop_single_instance_service() {
    local instance_id="$1"
    local stop_reason="${2:-manual}"
    
    echo "Stopping single-instance service on $instance_id (reason: $stop_reason)"
    
    # Stop health monitoring first
    stop_single_instance_health_monitoring "$instance_id"
    
    if [[ -n "$GATED_SERVICE" ]]; then
        echo "Stopping service: $GATED_SERVICE"
        
        # Service-specific graceful shutdown
        graceful_service_shutdown() {
            case "$GATED_SERVICE" in
                "mysql"|"mariadb")
                    # MySQL graceful shutdown
                    mysql -e "FLUSH LOGS; FLUSH TABLES WITH READ LOCK;" 2>/dev/null || true
                    systemctl stop "$GATED_SERVICE"
                    ;;
                "postgresql")
                    # PostgreSQL graceful shutdown
                    systemctl stop "$GATED_SERVICE"
                    ;;
                "mongodb"|"mongod")
                    # MongoDB graceful shutdown
                    mongo admin --eval "db.shutdownServer()" 2>/dev/null || true
                    systemctl stop "$GATED_SERVICE"
                    ;;
                *)
                    # Generic graceful shutdown
                    systemctl stop "$GATED_SERVICE"
                    ;;
            esac
        }
        
        # Execute graceful shutdown with timeout
        timeout 30 bash -c "$(declare -f graceful_service_shutdown); graceful_service_shutdown" || {
            echo "Graceful shutdown timed out, forcing stop"
            systemctl kill "$GATED_SERVICE"
            sleep 5
            systemctl kill -s KILL "$GATED_SERVICE"
        }
        
        # Verify service is stopped
        if systemctl is-active --quiet "$GATED_SERVICE"; then
            echo "WARNING: Service $GATED_SERVICE is still running after stop attempt"
        else
            echo "Service $GATED_SERVICE stopped successfully"
        fi
        
        # Update service health
        redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_health "stopped"
        redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_stopped_at $(date +%s)
    fi
}
```

### 3. Leadership Transfer Coordination
```bash
# Coordinate service transfer during leadership changes
coordinate_service_transfer() {
    local outgoing_leader="$1"
    local incoming_leader="$2"
    local transfer_reason="${3:-leadership_change}"
    
    echo "Coordinating single-instance service transfer: $outgoing_leader -> $incoming_leader"
    
    # Phase 1: Prepare outgoing leader for transfer
    prepare_outgoing_leader() {
        echo "Preparing outgoing leader $outgoing_leader for service transfer"
        
        # Service-specific pre-transfer actions
        case "$GATED_SERVICE" in
            "mysql"|"mariadb")
                # Flush logs and tables for consistent state
                mysql -e "FLUSH LOGS; FLUSH TABLES;" 2>/dev/null || true
                ;;
            "postgresql")
                # Checkpoint database
                psql -c "CHECKPOINT;" 2>/dev/null || true
                ;;
            "mongodb"|"mongod")
                # Sync database state
                mongo admin --eval "db.runCommand({fsync: 1})" 2>/dev/null || true
                ;;
        esac
        
        # Set transfer state
        redis-cli HSET asg:${ASG_NAME}:member:$outgoing_leader transfer_state "preparing"
        redis-cli HSET asg:${ASG_NAME}:member:$outgoing_leader transfer_target "$incoming_leader"
    }
    
    # Phase 2: Stop service on outgoing leader
    stop_service_on_outgoing_leader() {
        echo "Stopping service on outgoing leader $outgoing_leader"
        
        redis-cli HSET asg:${ASG_NAME}:member:$outgoing_leader transfer_state "stopping"
        
        stop_single_instance_service "$outgoing_leader" "leadership_transfer"
        
        # Wait for complete shutdown
        wait_for_service_stop "$GATED_SERVICE" 30
        
        redis-cli HSET asg:${ASG_NAME}:member:$outgoing_leader transfer_state "stopped"
    }
    
    # Phase 3: Start service on incoming leader
    start_service_on_incoming_leader() {
        echo "Starting service on incoming leader $incoming_leader"
        
        redis-cli HSET asg:${ASG_NAME}:member:$incoming_leader transfer_state "starting"
        
        # Ensure clean state before starting
        ensure_clean_service_state "$incoming_leader"
        
        start_single_instance_service "$incoming_leader"
        
        redis-cli HSET asg:${ASG_NAME}:member:$incoming_leader transfer_state "active"
    }
    
    # Phase 4: Verify transfer completion
    verify_transfer_completion() {
        echo "Verifying service transfer completion"
        
        # Check that service is running only on new leader
        local active_count=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
        local leader_is_active=$(redis-cli SISMEMBER asg:${ASG_NAME}:roles:active $incoming_leader)
        
        if [[ $active_count -eq 1 && $leader_is_active -eq 1 ]]; then
            echo "Service transfer completed successfully"
            
            # Clean up transfer state
            redis-cli HDEL asg:${ASG_NAME}:member:$outgoing_leader transfer_state transfer_target
            redis-cli HDEL asg:${ASG_NAME}:member:$incoming_leader transfer_state
            
            # Log successful transfer
            ZADD asg:${ASG_NAME}:events $(date +%s) "single_instance_transfer_success:$outgoing_leader:$incoming_leader:$transfer_reason"
            
            return 0
        else
            echo "Service transfer verification failed"
            
            # Log failed transfer
            ZADD asg:${ASG_NAME}:events $(date +%s) "single_instance_transfer_failure:$outgoing_leader:$incoming_leader:active_count:$active_count"
            
            # Attempt recovery
            recover_from_transfer_failure "$outgoing_leader" "$incoming_leader"
            
            return 1
        fi
    }
    
    # Execute transfer phases
    prepare_outgoing_leader
    stop_service_on_outgoing_leader
    start_service_on_incoming_leader
    verify_transfer_completion
}
```

## Health Monitoring and Recovery

### 1. Single-Instance Health Monitoring
```bash
# Health monitoring for single-instance services
start_single_instance_health_monitoring() {
    local instance_id="$1"
    
    echo "Starting single-instance health monitoring for $instance_id"
    
    # Enhanced health monitoring for single-instance services
    monitor_single_instance_health() {
        local check_interval=${SINGLE_INSTANCE_HEALTH_INTERVAL:-15}
        local failure_threshold=${SINGLE_INSTANCE_FAILURE_THRESHOLD:-2}
        local consecutive_failures=0
        
        while true; do
            # Verify leadership is still held
            local current_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
            
            if [[ "$current_leader" != "$instance_id" ]]; then
                echo "Leadership lost during health monitoring, stopping service"
                handle_leadership_lost "$instance_id" "$current_leader" "health_check_detected"
                break
            fi
            
            # Check service health
            if check_single_instance_service_health "$instance_id"; then
                consecutive_failures=0
                
                # Update health status
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_health "healthy"
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id last_health_check $(date +%s)
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id consecutive_failures 0
                
            else
                consecutive_failures=$((consecutive_failures + 1))
                
                echo "Single-instance health check failed for $instance_id ($consecutive_failures/$failure_threshold)"
                
                # Update health status
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_health "unhealthy"
                redis-cli HSET asg:${ASG_NAME}:member:$instance_id consecutive_failures $consecutive_failures
                
                if [[ $consecutive_failures -ge $failure_threshold ]]; then
                    echo "Single-instance health failure threshold reached for $instance_id"
                    
                    # Log critical failure
                    ZADD asg:${ASG_NAME}:events $(date +%s) "single_instance_health_failure:$instance_id:failures:$consecutive_failures"
                    
                    # Trigger single-instance recovery
                    recover_single_instance_service "$instance_id"
                    break
                fi
            fi
            
            sleep $check_interval
        done
    }
    
    # Start monitoring in background
    monitor_single_instance_health &
    
    # Store monitor PID
    local monitor_pid=$!
    redis-cli HSET asg:${ASG_NAME}:member:$instance_id single_instance_monitor_pid $monitor_pid
}

# Enhanced health checks for single-instance services
check_single_instance_service_health() {
    local instance_id="$1"
    
    # Basic SystemD check
    if ! systemctl is-active --quiet "$GATED_SERVICE"; then
        echo "Service $GATED_SERVICE is not active"
        return 1
    fi
    
    # Service-specific health checks
    case "$GATED_SERVICE" in
        "mysql"|"mariadb")
            # MySQL health check
            mysql -e "SELECT 1;" >/dev/null 2>&1
            ;;
        "postgresql")
            # PostgreSQL health check
            sudo -u postgres psql -c "SELECT 1;" >/dev/null 2>&1
            ;;
        "mongodb"|"mongod")
            # MongoDB health check
            mongo --eval "db.runCommand('ping')" >/dev/null 2>&1
            ;;
        "redis-server")
            # Redis health check
            redis-cli ping | grep -q PONG
            ;;
        *)
            # Generic port check
            if [[ -n "$HEALTH_CHECK_PORT" ]]; then
                nc -z localhost "$HEALTH_CHECK_PORT"
            else
                # No specific health check, assume healthy if service is running
                return 0
            fi
            ;;
    esac
}
```

### 2. Single-Instance Recovery
```bash
# Recover failed single-instance service
recover_single_instance_service() {
    local instance_id="$1"
    local recovery_strategy="${SINGLE_INSTANCE_RECOVERY_STRATEGY:-restart_with_failover}"
    
    echo "Recovering failed single-instance service on $instance_id using strategy: $recovery_strategy"
    
    case "$recovery_strategy" in
        "restart_only")
            # Try to restart service on same instance
            restart_single_instance_service "$instance_id"
            ;;
            
        "restart_with_failover")
            # Try restart, failover to new leader if restart fails
            if ! restart_single_instance_service "$instance_id"; then
                trigger_leadership_failover "$instance_id" "service_failure"
            fi
            ;;
            
        "immediate_failover")
            # Immediately failover to new leader
            trigger_leadership_failover "$instance_id" "service_failure"
            ;;
    esac
}

# Restart single-instance service
restart_single_instance_service() {
    local instance_id="$1"
    local max_restart_attempts=${SINGLE_INSTANCE_MAX_RESTARTS:-2}
    
    echo "Attempting to restart single-instance service on $instance_id"
    
    # Verify leadership before restart
    local current_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
    if [[ "$current_leader" != "$instance_id" ]]; then
        echo "Cannot restart service: $instance_id is no longer leader"
        return 1
    fi
    
    for attempt in $(seq 1 $max_restart_attempts); do
        echo "Single-instance restart attempt $attempt/$max_restart_attempts"
        
        # Stop health monitoring during restart
        stop_single_instance_health_monitoring "$instance_id"
        
        # Service-specific restart procedure
        case "$GATED_SERVICE" in
            "mysql"|"mariadb")
                # MySQL restart with recovery
                systemctl stop "$GATED_SERVICE"
                sleep 5
                
                # Check for recovery needs
                if [[ -f /var/lib/mysql/ib_logfile0 ]]; then
                    echo "MySQL restart detected, checking for recovery"
                fi
                
                systemctl start "$GATED_SERVICE"
                ;;
                
            "postgresql")
                # PostgreSQL restart
                systemctl restart "$GATED_SERVICE"
                ;;
                
            "mongodb"|"mongod")
                # MongoDB restart with repair if needed
                systemctl stop "$GATED_SERVICE"
                
                # Check if repair is needed
                if ! mongod --dbpath /var/lib/mongodb --repair --nojournal >/dev/null 2>&1; then
                    echo "MongoDB repair completed"
                fi
                
                systemctl start "$GATED_SERVICE"
                ;;
                
            *)
                # Generic restart
                systemctl restart "$GATED_SERVICE"
                ;;
        esac
        
        # Wait for service readiness
        if wait_for_service_ready "$GATED_SERVICE" 90; then
            echo "Single-instance service restart successful on $instance_id"
            
            # Update health status
            redis-cli HSET asg:${ASG_NAME}:member:$instance_id service_health "healthy"
            redis-cli HSET asg:${ASG_NAME}:member:$instance_id consecutive_failures 0
            redis-cli HSET asg:${ASG_NAME}:member:$instance_id last_restart $(date +%s)
            redis-cli HSET asg:${ASG_NAME}:member:$instance_id restart_attempt $attempt
            
            # Resume health monitoring
            start_single_instance_health_monitoring "$instance_id"
            
            # Log successful recovery
            ZADD asg:${ASG_NAME}:events $(date +%s) "single_instance_restart_success:$instance_id:attempt:$attempt"
            
            return 0
        else
            echo "Single-instance service restart failed on $instance_id (attempt $attempt)"
            
            # Exponential backoff before next attempt
            sleep $((attempt * 15))
        fi
    done
    
    echo "All single-instance restart attempts failed for $instance_id"
    
    # Log restart failure
    ZADD asg:${ASG_NAME}:events $(date +%s) "single_instance_restart_failure:$instance_id:attempts:$max_restart_attempts"
    
    return 1
}

# Trigger leadership failover due to service failure
trigger_leadership_failover() {
    local failed_leader="$1"
    local failure_reason="${2:-service_failure}"
    
    echo "Triggering leadership failover from $failed_leader (reason: $failure_reason)"
    
    # Release leadership immediately
    MULTI
      DEL asg:${ASG_NAME}:leader:lock
      DEL asg:${ASG_NAME}:leader:info
      SREM asg:${ASG_NAME}:roles:leader $failed_leader
      SADD asg:${ASG_NAME}:roles:slave $failed_leader
      HSET asg:${ASG_NAME}:member:$failed_leader role slave
      ZADD asg:${ASG_NAME}:events $(date +%s) "leadership_failover_triggered:$failed_leader:$failure_reason"
    EXEC
    
    # Stop service on failed leader
    stop_single_instance_service "$failed_leader" "leadership_failover"
    
    # Wait for new leader election and service activation
    wait_for_new_leader_and_service 60
    
    echo "Leadership failover completed"
}
```

This comprehensive single-instance service gating documentation ensures reliable operation of services that require exclusive execution within the cluster coordination system.