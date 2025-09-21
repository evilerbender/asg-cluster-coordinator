# ASG Cluster Initialization

This document details the formation of a new ASG cluster and includes very detailed walkthrough of how the cluster initially forms and transitions to a fully formed cluster.

## Overview

Cluster initialization is the process by which the first instance in an Auto Scaling Group establishes the foundational cluster state and subsequent instances join to form a complete, operational cluster. This process must handle various scenarios including cold starts, partial failures, and network partitions.

## Initialization Scenarios

### Scenario 1: Cold Start - No Existing Cluster

**Trigger**: First instance launched in empty ASG
**Goal**: Establish new cluster with this instance as founder

#### Phase 1: Bootstrap Discovery (0-30 seconds)

```bash
# Instance starts asg-instance@bootstrap.service
systemctl start asg-instance@bootstrap.service

# Bootstrap script begins
./asg-bootstrap.sh
├── wait_for_dependencies()        # Wait for Redis connectivity
├── configure_instance()           # Install packages, set hostname
├── discover_cluster()             # Check for existing cluster
└── prepare_membership()           # Ready for cluster participation
```

**Redis Discovery Operations**:
```bash
# Check if any cluster already exists
MEMBERS_COUNT=$(redis-cli ZCARD asg:${ASG_NAME}:members)
BOOTSTRAP_COUNT=$(redis-cli KEYS asg:${ASG_NAME}:bootstrap:* | wc -l)

if [[ $MEMBERS_COUNT -eq 0 && $BOOTSTRAP_COUNT -le 1 ]]; then
    echo "No existing cluster detected - will form new cluster"
    CLUSTER_EXISTS=false
else
    echo "Existing cluster detected - will join existing cluster"
    CLUSTER_EXISTS=true
fi
```

#### Phase 2: Cluster Foundation (30-60 seconds)

**If No Cluster Exists**:
```bash
# Mark as cluster founder
redis-cli HSET asg:${ASG_NAME}:cluster:formation \
    founder_id "${INSTANCE_ID}" \
    formation_started "$(date +%s)" \
    expected_size "${ASG_DESIRED_CAPACITY}"

# Transition to member
transition_to_member
├── systemctl start asg-instance@member.service
├── register_member()              # Add to Redis cluster
└── systemctl stop asg-instance@bootstrap.service
```

#### Phase 3: Leadership Election (60-120 seconds)

```bash
# Member script attempts leadership
./asg-member.sh
└── attempt_leader_election()
    ├── check_existing_leader()     # Verify no leader exists
    ├── acquire_leader_lock()       # SET asg:${ASG_NAME}:leader:lock ${INSTANCE_ID} EX 30 NX
    └── if successful:
        ├── transition_to_leader()  # Start asg-instance@leader.service
        └── initialize_cluster_management()
```

**Cluster State After Cold Start**:
```
Instance State: Leader + Active (for multi-instance) or Leader + Standby (for single-instance)
Redis State:
  - asg:${ASG_NAME}:members: {instance-id: timestamp}
  - asg:${ASG_NAME}:leader:lock: instance-id
  - asg:${ASG_NAME}:roles:leader: {instance-id}
  - asg:${ASG_NAME}:cluster:state: {total_members: 1, leader_id: instance-id}
```

---

### Scenario 2: Join Existing Cluster

**Trigger**: Instance launched into ASG with existing cluster
**Goal**: Safely join as new member without disrupting operations

#### Phase 1: Cluster Discovery (0-20 seconds)

```bash
# Bootstrap detects existing cluster
EXISTING_MEMBERS=$(redis-cli ZRANGE asg:${ASG_NAME}:members 0 -1)
CURRENT_LEADER=$(redis-cli GET asg:${ASG_NAME}:leader:lock)

echo "Found existing cluster:"
echo "  Members: ${#EXISTING_MEMBERS[@]}"
echo "  Leader: $CURRENT_LEADER"
echo "  Joining as new member..."
```

#### Phase 2: Safe Cluster Join (20-60 seconds)

```bash
# Wait for cluster stability before joining
wait_for_cluster_stability() {
    local stable_count=0
    local required_stability=3  # 3 consecutive stable checks
    
    while [[ $stable_count -lt $required_stability ]]; do
        local leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
        local member_count=$(redis-cli ZCARD asg:${ASG_NAME}:members)
        
        sleep 5
        
        local new_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
        local new_member_count=$(redis-cli ZCARD asg:${ASG_NAME}:members)
        
        if [[ "$leader" == "$new_leader" && "$member_count" == "$new_member_count" ]]; then
            ((stable_count++))
        else
            stable_count=0  # Reset if cluster changed
        fi
    done
}
```

#### Phase 3: Member Integration (60-90 seconds)

```bash
# Transition to member with cluster awareness
transition_to_member() {
    register_member()
    
    # Determine initial role based on cluster state
    local current_leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
    
    if [[ -n "$current_leader" ]]; then
        echo "Leader exists: $current_leader - joining as slave"
        add_to_role "slave"
        update_member_role "slave"
    else
        echo "No leader present - will attempt leadership election"
        # Continue with normal member behavior (attempt leadership)
    fi
}
```

---

### Scenario 3: Concurrent Initialization

**Trigger**: Multiple instances launched simultaneously
**Goal**: Prevent multiple leaders, ensure single cluster forms

#### Phase 1: Coordination Window (0-45 seconds)

```bash
# Use instance launch time and ID for coordination
LAUNCH_TIME=$(curl -s http://169.254.169.254/latest/meta-data/instance-launch-time)
INSTANCE_ID=$(curl -s http://169.254.169.254/latest/meta-data/instance-id)

# Create coordination window
COORDINATION_KEY="asg:${ASG_NAME}:coordination:${LAUNCH_TIME}"
redis-cli SADD "$COORDINATION_KEY" "$INSTANCE_ID"
redis-cli EXPIRE "$COORDINATION_KEY" 300  # 5 minute window

# Wait for coordination period
COORDINATION_DELAY=$((30 + (RANDOM % 15)))  # 30-45 seconds
echo "Waiting ${COORDINATION_DELAY}s for coordination..."
sleep $COORDINATION_DELAY
```

#### Phase 2: Leadership Election Coordination (45-90 seconds)

```bash
# Determine election order based on instance ID (lexicographic)
COORDINATING_INSTANCES=$(redis-cli SMEMBERS "$COORDINATION_KEY" | sort)
FIRST_INSTANCE=$(echo "$COORDINATING_INSTANCES" | head -n1)

if [[ "$INSTANCE_ID" == "$FIRST_INSTANCE" ]]; then
    echo "I am the coordination leader - attempting cluster leadership"
    attempt_cluster_leadership
else
    echo "Deferring to coordination leader: $FIRST_INSTANCE"
    wait_for_cluster_formation
fi
```

#### Phase 3: Follower Integration (90-120 seconds)

```bash
wait_for_cluster_formation() {
    local max_wait=60
    local wait_time=0
    
    while [[ $wait_time -lt $max_wait ]]; do
        local leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
        
        if [[ -n "$leader" ]]; then
            echo "Cluster leader established: $leader"
            echo "Joining as member/slave"
            join_existing_cluster
            return 0
        fi
        
        sleep 5
        ((wait_time += 5))
    done
    
    echo "Coordination timeout - attempting leadership anyway"
    attempt_cluster_leadership
}
```

---

## Detailed State Transitions During Initialization

### Bootstrap → Member Transition

```bash
# Bootstrap completion checklist
bootstrap_completion_checklist() {
    ✓ Redis connectivity established
    ✓ Required packages installed
    ✓ Instance configuration complete
    ✓ Cluster discovery complete
    ✓ Network dependencies satisfied
    ✓ Security groups configured
    ✓ Instance metadata available
}

# Atomic transition
MULTI
  ZADD asg:${ASG_NAME}:members $(date +%s) ${INSTANCE_ID}
  HSET asg:${ASG_NAME}:member:${INSTANCE_ID} state member joined_at $(date +%s)
  DEL asg:${ASG_NAME}:bootstrap:${INSTANCE_ID}
  ZADD asg:${ASG_NAME}:events $(date +%s) "bootstrap_completed:${INSTANCE_ID}"
EXEC
```

### Member → Leader Transition

```bash
# Leadership acquisition checklist
leadership_acquisition_checklist() {
    ✓ Member heartbeat established
    ✓ No existing leader detected (or leader is dead)
    ✓ Redis lock acquisition successful
    ✓ Leadership metadata set
    ✓ Other members notified
    ✓ Cluster maintenance capabilities verified
}

# Atomic leadership acquisition
MULTI
  SET asg:${ASG_NAME}:leader:lock ${INSTANCE_ID} EX 30 NX
  SREM asg:${ASG_NAME}:roles:slave ${INSTANCE_ID}
  SADD asg:${ASG_NAME}:roles:leader ${INSTANCE_ID}
  HSET asg:${ASG_NAME}:leader:info instance_id ${INSTANCE_ID} acquired_at $(date +%s)
  ZADD asg:${ASG_NAME}:events $(date +%s) "leader_elected:${INSTANCE_ID}"
EXEC
```

### Leader → Active/Standby Service State

```bash
# Service gating based on service type
initialize_service_state() {
    local service_type="${SERVICE_TYPE:-multi-instance}"
    
    if [[ "$service_type" == "single-instance" ]]; then
        # Leader should be active for single-instance services
        systemctl start asg-instance@active.service
        add_to_role "active"
        update_service_state "active"
    else
        # For multi-instance, leader can be active immediately
        systemctl start asg-instance@active.service
        add_to_role "active"
        update_service_state "active"
    fi
}
```

---

## Cluster Formation Verification

### Health Checks During Initialization

```bash
# Comprehensive cluster health verification
verify_cluster_formation() {
    echo "=== Cluster Formation Verification ==="
    
    # 1. Leadership verification
    local leader=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
    local leader_count=$(redis-cli SCARD asg:${ASG_NAME}:roles:leader)
    
    if [[ $leader_count -eq 1 ]]; then
        echo "✓ Single leader confirmed: $leader"
    else
        echo "✗ Leadership issue: $leader_count leaders detected"
        return 1
    fi
    
    # 2. Member consistency
    local member_count=$(redis-cli ZCARD asg:${ASG_NAME}:members)
    local expected_count=$(redis-cli HGET asg:${ASG_NAME}:cluster:formation expected_size)
    
    echo "✓ Members: $member_count (expected: $expected_count)"
    
    # 3. Service state consistency
    local active_count=$(redis-cli SCARD asg:${ASG_NAME}:roles:active)
    local standby_count=$(redis-cli SCARD asg:${ASG_NAME}:roles:standby)
    
    echo "✓ Service states: $active_count active, $standby_count standby"
    
    # 4. Event log verification
    local recent_events=$(redis-cli ZRANGE asg:${ASG_NAME}:events -5 -1)
    echo "✓ Recent events:"
    echo "$recent_events" | while read event; do
        echo "    $event"
    done
}
```

### Formation Timeline Metrics

```bash
# Track formation performance
record_formation_metrics() {
    local formation_start=$(redis-cli HGET asg:${ASG_NAME}:cluster:formation formation_started)
    local formation_end=$(date +%s)
    local formation_duration=$((formation_end - formation_start))
    
    redis-cli HSET asg:${ASG_NAME}:cluster:metrics \
        formation_duration "$formation_duration" \
        formation_completed "$formation_end" \
        initial_members "$member_count"
        
    echo "Cluster formation completed in ${formation_duration} seconds"
}
```

## Error Recovery During Initialization

### Common Failure Scenarios

1. **Redis Connectivity Loss**:
   ```bash
   # Exponential backoff retry
   retry_redis_connection() {
       local attempt=1
       local max_attempts=10
       local delay=2
       
       while [[ $attempt -le $max_attempts ]]; do
           if redis-cli ping >/dev/null 2>&1; then
               return 0
           fi
           
           echo "Redis connection attempt $attempt failed, retrying in ${delay}s"
           sleep $delay
           delay=$((delay * 2))
           ((attempt++))
       done
       
       return 1
   }
   ```

2. **Split-Brain During Formation**:
   ```bash
   # Detect and resolve multiple leaders
   resolve_formation_split_brain() {
       local leaders=$(redis-cli SMEMBERS asg:${ASG_NAME}:roles:leader)
       local leader_count=$(echo "$leaders" | wc -l)
       
       if [[ $leader_count -gt 1 ]]; then
           echo "Split-brain detected during formation: $leader_count leaders"
           
           # Use Redis lock holder as authoritative leader
           local lock_holder=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
           
           for leader in $leaders; do
               if [[ "$leader" != "$lock_holder" ]]; then
                   redis-cli SREM asg:${ASG_NAME}:roles:leader "$leader"
                   echo "Removed false leader: $leader"
               fi
           done
       fi
   }
   ```

3. **Timeout During Formation**:
   ```bash
   # Formation timeout handler
   handle_formation_timeout() {
       echo "Cluster formation timeout detected"
       
       # Check if we should restart formation
       local member_count=$(redis-cli ZCARD asg:${ASG_NAME}:members)
       
       if [[ $member_count -eq 0 ]]; then
           echo "No members found - restarting formation process"
           systemctl restart asg-instance@bootstrap.service
       else
           echo "Members exist - attempting to join existing cluster"
           join_existing_cluster
       fi
   }
   ```

This comprehensive initialization process ensures reliable cluster formation under various conditions while maintaining consistency and preventing split-brain scenarios.