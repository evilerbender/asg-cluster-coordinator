# AI Agent Development Instructions

## Project Overview

This document provides comprehensive instructions for AI agents to continue development on the **ASG Service Clustering System** - an enterprise-grade service clustering and coordination system for AWS Auto Scaling Groups using SystemD service templates and Redis-based coordination.

## Table of Contents

- [System Architecture](#system-architecture)
- [Core Components](#core-components)
- [Development Principles](#development-principles)
- [Code Structure](#code-structure)
- [Testing Strategy](#testing-strategy)
- [Documentation Standards](#documentation-standards)
- [Development Workflow](#development-workflow)
- [Common Tasks](#common-tasks)
- [Troubleshooting](#troubleshooting)
- [Future Development](#future-development)

## System Architecture

### Core Technology Stack
- **SystemD**: Service template system (`asg-instance@.service`)
- **Redis**: Distributed coordination and state management
- **AWS ASG**: Auto Scaling Group integration and lifecycle management
- **Bash**: Primary scripting language for coordination logic
- **AWS CLI**: AWS service integration

### Design Patterns
- **Service Gating**: Control when services start/stop based on cluster state
- **Leadership Election**: Redis-based consensus for single-instance services
- **State Machine**: Role-based transitions (bootstrap → member → leader/slave → active/standby)
- **Event-Driven**: Reactive coordination based on cluster events

### Key Architectural Decisions
1. **SystemD Integration**: Native Linux service management with templates
2. **Redis Coordination**: Centralized state with distributed access
3. **Role-Based Design**: Clear separation of concerns via cluster roles
4. **AWS Native**: Deep integration with ASG lifecycle events
5. **Zero-Downtime**: Graceful scaling and failover operations

## Core Components

### Essential Files

#### **Service Templates**
- `asg-instance@.service` - Main SystemD template service
- `asg-cluster.target` - Coordination target for cluster operations

#### **Role Scripts** (All executable bash scripts)
- `asg-bootstrap.sh` - Initial instance configuration
- `asg-member.sh` - Basic cluster membership
- `asg-leader.sh` - Leadership coordination and service gating
- `asg-slave.sh` - Follower behavior and leadership monitoring
- `asg-active.sh` - Active service state management
- `asg-standby.sh` - Standby service state management
- `asg-disabled.sh` - Maintenance mode coordination

#### **Core Library**
- `asg-common.sh` - Shared functions and configuration
  - Redis operations
  - State management
  - Service gating
  - Health monitoring
  - Utility functions

#### **Administrative Tools**
- `install.sh` - System installation script
- `uninstall.sh` - Clean removal script
- `asg-admin.sh` - Cluster management utilities
- `deploy.sh` - Deployment automation

#### **Documentation**
- `README.md` - Primary project documentation
- `docs/` - Detailed technical documentation
- `examples/` - Service-specific configuration examples

### Redis Schema

**Understand this schema completely before making changes:**

```bash
# Core cluster data
asg:{asgName}:members              # ZSET: instance_id -> last_heartbeat_timestamp
asg:{asgName}:leader:lock          # STRING: current_leader_instance_id (with TTL)
asg:{asgName}:leader:info          # HASH: leader metadata
asg:{asgName}:events               # ZSET: timestamp -> event_description

# Role management
asg:{asgName}:roles:leader         # SET: instances in leader role
asg:{asgName}:roles:slave          # SET: instances in slave role
asg:{asgName}:roles:active         # SET: instances running gated services
asg:{asgName}:roles:standby        # SET: instances with stopped gated services

# Individual instance data
asg:{asgName}:member:{instance_id} # HASH: instance metadata and state
asg:{asgName}:bootstrap:{instance_id} # Temporary bootstrap state
asg:{asgName}:disabled:{instance_id}  # Disabled instance metadata
```

## Development Principles

### **1. Atomicity**
- Use Redis MULTI/EXEC transactions for state changes
- Ensure state transitions are atomic and reversible
- Never leave cluster in inconsistent state

### **2. Idempotency**
- All operations must be safe to repeat
- Scripts should handle being called multiple times
- State transitions should be idempotent

### **3. Graceful Degradation**
- Handle Redis unavailability gracefully
- Provide fallback behaviors for network issues
- Never crash - log errors and continue

### **4. Observability**
- Log all state transitions to Redis events
- Use structured logging with timestamps
- Provide detailed error messages

### **5. Configuration-Driven**
- Use environment variables for configuration
- Provide sensible defaults
- Support both single-instance and multi-instance patterns

## Code Structure

### **Bash Script Standards**

#### **Error Handling**
```bash
set -euo pipefail  # Always use this at script start

# Error handling function
handle_error() {
    local exit_code=$?
    local line_number=$1
    echo "ERROR: Script failed at line $line_number with exit code $exit_code"
    # Log to Redis if possible
    redis-cli ZADD asg:${ASG_NAME}:events $(date +%s) "error:${INSTANCE_ID}:line:${line_number}:code:${exit_code}" || true
    exit $exit_code
}

trap 'handle_error $LINENO' ERR
```

#### **Logging Standards**
```bash
log_info() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] INFO: $*"
}

log_error() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2
}

log_debug() {
    [[ "${ASG_DEBUG:-}" == "1" ]] && echo "[$(date +'%Y-%m-%d %H:%M:%S')] DEBUG: $*"
}
```

#### **Redis Operations**
```bash
# Always check Redis connectivity
check_redis_connectivity() {
    if ! redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" ping >/dev/null 2>&1; then
        log_error "Redis connectivity check failed"
        return 1
    fi
}

# Use proper error handling for Redis operations
redis_safe_operation() {
    local operation="$*"
    if ! eval "$operation"; then
        log_error "Redis operation failed: $operation"
        return 1
    fi
}
```

### **State Transition Pattern**
```bash
transition_to_state() {
    local from_state="$1"
    local to_state="$2"
    local reason="${3:-manual}"
    
    log_info "Transitioning from $from_state to $to_state (reason: $reason)"
    
    # Pre-transition validation
    if ! validate_transition "$from_state" "$to_state"; then
        log_error "Transition validation failed: $from_state -> $to_state"
        return 1
    fi
    
    # Atomic state change
    redis-cli MULTI
    # ... Redis operations ...
    redis-cli EXEC
    
    # Post-transition actions
    systemctl stop "asg-instance@${from_state}.service"
    systemctl start "asg-instance@${to_state}.service"
    
    # Verify transition
    if ! verify_transition "$to_state"; then
        log_error "Transition verification failed"
        rollback_transition "$from_state" "$to_state"
        return 1
    fi
    
    log_info "Successfully transitioned to $to_state"
}
```

## Testing Strategy

### **Unit Testing**
- Test individual functions in isolation
- Mock Redis operations for testing
- Test error conditions and edge cases

### **Integration Testing**
- Test full state transitions
- Verify Redis schema consistency
- Test SystemD service interactions

### **End-to-End Testing**
- Test complete cluster lifecycle
- Verify service gating behavior
- Test scaling events and failover

### **Test Environment Setup**
```bash
# Test configuration
export ASG_NAME="test-cluster"
export REDIS_HOST="localhost"
export REDIS_PORT="6379"
export INSTANCE_ID="test-instance-1"
export SERVICE_TYPE="single-instance"
export GATED_SERVICE="redis-server"
```

## Documentation Standards

### **Code Documentation**
- Comment complex logic and Redis operations
- Document function parameters and return values
- Explain non-obvious business logic

### **API Documentation**
- Document all configuration variables
- Provide examples for each service pattern
- Include troubleshooting guides

### **Architecture Documentation**
- Keep architecture diagrams updated
- Document design decisions and rationale
- Maintain Redis schema documentation

## Development Workflow

### **Making Changes**

1. **Understand the Impact**
   - Identify affected components
   - Consider backward compatibility
   - Plan rollback strategy

2. **Test Locally**
   - Set up test Redis instance
   - Test state transitions
   - Verify service gating

3. **Update Documentation**
   - Update relevant docs in `docs/`
   - Update README if architecture changes
   - Update this AGENTS.md if needed

4. **Validate Integration**
   - Test with real SystemD services
   - Verify Redis schema changes
   - Test scaling scenarios

### **Redis Schema Changes**

**CRITICAL**: Redis schema changes require special care:

1. **Backward Compatibility**
   - Old instances must work with new schema
   - Provide migration path if needed
   - Never break existing clusters

2. **Migration Strategy**
   ```bash
   # Example migration function
   migrate_redis_schema() {
       local old_version="$1"
       local new_version="$2"
       
       log_info "Migrating Redis schema from $old_version to $new_version"
       
       # Perform migration with proper error handling
       redis-cli MULTI
       # Migration operations
       redis-cli EXEC
       
       # Verify migration
       verify_schema_migration "$new_version"
   }
   ```

3. **Schema Versioning**
   - Track schema version in Redis
   - Validate schema compatibility on startup
   - Provide clear upgrade paths

## Common Tasks

### **Adding a New Service Pattern**

1. **Define Configuration**
   ```bash
   # In asg-common.sh
   SERVICE_TYPE="new-pattern"
   NEW_PATTERN_CONFIG="value"
   ```

2. **Implement Service Logic**
   ```bash
   # In appropriate role script
   handle_new_pattern() {
       case "$SERVICE_TYPE" in
           "new-pattern")
               # Implementation
               ;;
       esac
   }
   ```

3. **Update State Management**
   - Add new Redis keys if needed
   - Update state transition logic
   - Add health monitoring

4. **Create Documentation**
   - Add to README service patterns
   - Create example configuration
   - Document in technical docs

### **Adding Health Checks**

1. **Service-Specific Health Check**
   ```bash
   check_service_health() {
       case "$GATED_SERVICE" in
           "new-service")
               # Health check implementation
               new_service_health_check
               ;;
       esac
   }
   ```

2. **Health Monitoring Integration**
   - Add to health monitoring loop
   - Define failure thresholds
   - Implement recovery actions

### **Adding AWS Integration**

1. **AWS API Integration**
   ```bash
   # Use AWS CLI with proper error handling
   aws_operation() {
       local operation="$*"
       if ! aws $operation; then
           log_error "AWS operation failed: $operation"
           return 1
       fi
   }
   ```

2. **CloudWatch Integration**
   - Add custom metrics
   - Implement CloudWatch Events handling
   - Add SNS integration for alerts

## Troubleshooting

### **Common Issues and Solutions**

#### **Split-Brain Prevention**
```bash
prevent_split_brain() {
    local leaders=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:leader)
    local leader_count=$(echo "$leaders" | wc -w)
    
    if [[ $leader_count -gt 1 ]]; then
        log_error "Split-brain detected: $leader_count leaders"
        resolve_split_brain "$leaders"
    fi
}
```

#### **Redis Connectivity Issues**
```bash
handle_redis_outage() {
    log_error "Redis connectivity lost, entering degraded mode"
    
    # Stop leadership if we were leader
    if [[ -f /tmp/asg-leader-state ]]; then
        stop_gated_service "redis_outage"
        rm -f /tmp/asg-leader-state
    fi
    
    # Wait for connectivity restoration
    wait_for_redis_recovery
}
```

#### **Service Startup Failures**
```bash
recover_service_failure() {
    local service="$1"
    local failure_count="$2"
    
    if [[ $failure_count -gt 3 ]]; then
        log_error "Service $service failed $failure_count times, giving up"
        transition_to_disabled "service_failure_threshold"
    else
        log_info "Retrying service $service startup (attempt $failure_count)"
        retry_service_startup "$service"
    fi
}
```

## Future Development

### **Planned Features**

#### **Enhanced Monitoring**
- Prometheus metrics integration
- Grafana dashboard templates
- Advanced health check patterns
- Performance monitoring

#### **Security Enhancements**
- Redis AUTH support
- TLS encryption for Redis
- AWS IAM role integration
- Security audit logging

#### **Operational Improvements**
- Blue/green deployment support
- Canary deployment patterns
- Advanced scaling policies
- Multi-region coordination

#### **Additional Service Patterns**
- Message queue coordination
- Database cluster patterns
- Microservice mesh integration
- Container orchestration

### **Architecture Evolution**

#### **Modular Design**
- Plugin architecture for service patterns
- Extensible health check system
- Configurable state machines
- Custom coordination patterns

#### **Multi-Cloud Support**
- Abstract cloud provider interface
- Support for other auto-scaling systems
- Generic cluster coordination
- Cross-cloud coordination

### **Performance Optimization**
- Redis connection pooling
- Batch Redis operations
- Optimized health checking
- Reduced coordination overhead

## Development Guidelines

### **When Adding Features**

1. **Maintain Backward Compatibility**
   - Existing clusters must continue working
   - Configuration changes should be optional
   - Provide migration tools if needed

2. **Follow Existing Patterns**
   - Use established error handling
   - Follow Redis operation patterns
   - Maintain logging consistency

3. **Test Thoroughly**
   - Test normal operations
   - Test failure scenarios
   - Test scaling events
   - Verify documentation accuracy

4. **Update All Documentation**
   - Technical documentation in `docs/`
   - User-facing documentation in README
   - Configuration examples
   - This agent instruction document

### **Code Review Checklist**

- [ ] Error handling follows established patterns
- [ ] Redis operations are atomic where needed
- [ ] State transitions are properly logged
- [ ] Configuration is properly validated
- [ ] Documentation is updated
- [ ] Backward compatibility is maintained
- [ ] Tests cover new functionality
- [ ] Performance impact is considered

### **Quality Standards**

- **Reliability**: System must handle failures gracefully
- **Performance**: Minimize coordination overhead
- **Maintainability**: Code must be clear and well-documented
- **Observability**: All operations must be traceable
- **Security**: Follow security best practices

## Contact and Resources

### **Key Files to Understand**
1. `asg-common.sh` - Core coordination logic
2. `asg-instance@.service` - SystemD template
3. `asg-leader.sh` - Leadership and service gating
4. `README.md` - User documentation
5. `docs/` - Technical documentation

### **Testing Resources**
- Local Redis setup for testing
- Docker containers for integration testing
- AWS LocalStack for AWS service mocking
- Test scripts in `tests/` directory

### **External Dependencies**
- Redis server (AWS ElastiCache recommended)
- AWS CLI tools
- SystemD (Linux systems)
- Standard Unix utilities (jq, curl, nc, etc.)

---

**Remember**: This is an enterprise-grade system handling critical service coordination. Always prioritize reliability, observability, and graceful failure handling over performance or convenience.
