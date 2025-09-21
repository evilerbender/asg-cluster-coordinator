# AWS ASG Event Signals and Cluster Actions

This document details each AWS Auto Scaling Group event type and what cluster actions are taken for each by each possible cluster state.

## Overview

AWS Auto Scaling Groups generate various events during their lifecycle. The ASG cluster coordination system must respond appropriately to these events based on the current cluster state and the role of the affected instance.

## AWS ASG Event Types

### 1. Instance Launch Events

#### `autoscaling:EC2_INSTANCE_LAUNCH`
**Trigger**: New instance starts in the ASG
**AWS Metadata**: Instance becomes available, cloud-init begins

**Cluster Actions by State**:

| Current Cluster State | Action Taken | Timeline |
|----------------------|--------------|----------|
| **No Cluster Exists** | New instance enters `bootstrap` state, attempts to form new cluster | 0-60s |
| **Cluster Exists** | New instance enters `bootstrap` state, discovers existing cluster, joins as `member` | 0-90s |
| **Leader Present** | New instance joins as `slave`, attempts leadership if leader is unhealthy | 30-120s |
| **No Leader Present** | New instance joins as `member`, immediately attempts leadership election | 15-45s |

**Redis Operations**:
```bash
# Instance registers for bootstrap
HSET asg:${ASG_NAME}:bootstrap:${INSTANCE_ID} state bootstrap started_at ${timestamp}

# Discovers cluster
ZCARD asg:${ASG_NAME}:members  # Check if cluster exists

# Joins cluster
ZADD asg:${ASG_NAME}:members ${timestamp} ${INSTANCE_ID}
```

#### `autoscaling:EC2_INSTANCE_LAUNCH_ERROR`
**Trigger**: Instance launch failed in the ASG

**Cluster Actions**:
- No direct cluster impact (instance never joined)
- Monitoring systems should detect missing expected capacity
- Leader may adjust expected member counts if configured

---

### 2. Instance Termination Events

#### `autoscaling:EC2_INSTANCE_TERMINATE`
**Trigger**: Instance scheduled for termination
**Timeline**: 30-120 seconds notice before termination

**Cluster Actions by Instance Role**:

| Instance Role | Immediate Actions | Cleanup Actions | Timeline |
|---------------|------------------|-----------------|----------|
| **Bootstrap** | Signal termination to bootstrap process | Clean up bootstrap metadata | 0-30s |
| **Member** | Gracefully leave cluster membership | Remove from member sets, clean heartbeats | 0-45s |
| **Leader** | **CRITICAL**: Release leader lock immediately | Transfer leadership, notify slaves | 0-15s |
| **Slave** | Signal readiness for leadership | Attempt immediate leadership election | 0-30s |
| **Active** | Stop gated service gracefully | Ensure service stops cleanly | 0-60s |
| **Standby** | Confirm service is stopped | Clean up standby metadata | 0-30s |
| **Disabled** | Minimal cleanup required | Remove disabled state | 0-15s |

**Critical Leadership Transition**:
```bash
# Leader being terminated
MULTI
DEL asg:${ASG_NAME}:leader:lock
DEL asg:${ASG_NAME}:leader:info
SREM asg:${ASG_NAME}:roles:leader ${INSTANCE_ID}
ZADD asg:${ASG_NAME}:events ${timestamp} "leader_terminated:${INSTANCE_ID}"
EXEC

# Slaves detect leadership vacancy and compete
SET asg:${ASG_NAME}:leader:lock ${NEW_INSTANCE_ID} EX 30 NX
```

#### `autoscaling:EC2_INSTANCE_TERMINATE_ERROR`
**Trigger**: Instance termination failed

**Cluster Actions**:
- Instance remains in cluster but may be in inconsistent state
- Monitor for split-brain scenarios
- May require manual intervention to force cleanup

---

### 3. Scaling Events

#### `autoscaling:EC2_INSTANCE_LAUNCH_SCALE_OUT`
**Trigger**: ASG scaling out due to demand

**Cluster Actions**:
- Multiple new instances may join simultaneously
- Coordinate to prevent multiple leadership elections
- Stagger join attempts to avoid Redis contention

**Coordination Strategy**:
```bash
# Instances use randomized delays
SLEEP_DELAY=$((RANDOM % 30 + 10))  # 10-40 second delay
sleep $SLEEP_DELAY

# Check cluster capacity before joining
CURRENT_MEMBERS=$(redis-cli ZCARD asg:${ASG_NAME}:members)
if [[ $CURRENT_MEMBERS -lt $MAX_MEMBERS ]]; then
    join_cluster
fi
```

#### `autoscaling:EC2_INSTANCE_TERMINATE_SCALE_IN`
**Trigger**: ASG scaling in due to reduced demand

**Cluster Actions**:
- Prioritize terminating non-leader instances when possible
- Ensure minimum cluster size maintained
- Graceful service redistribution

**Termination Priority**:
1. **Disabled** instances (lowest priority services)
2. **Standby** instances (not actively serving)
3. **Slave** instances (can be replaced)
4. **Leader** instance (highest priority, last resort)

---

### 4. Health Check Events

#### `autoscaling:EC2_INSTANCE_UNHEALTHY`
**Trigger**: ASG health check failure

**Cluster Actions by Role**:

| Instance Role | Action | Recovery |
|---------------|--------|----------|
| **Leader** | **Emergency leadership transfer** | Other instances compete for leadership |
| **Slave** | Remove from slave pool | Instance attempts re-registration when healthy |
| **Active** | Stop gated service, transition to standby | Service fails over to other active instances |
| **Standby** | Minimal impact | Continue monitoring for recovery |

**Emergency Leadership Transfer**:
```bash
# Unhealthy leader detected by slaves
CURRENT_LEADER=$(redis-cli GET asg:${ASG_NAME}:leader:lock)
LEADER_LAST_SEEN=$(redis-cli ZSCORE asg:${ASG_NAME}:members $CURRENT_LEADER)
CURRENT_TIME=$(date +%s)

if [[ $((CURRENT_TIME - LEADER_LAST_SEEN)) -gt 45 ]]; then
    # Leader appears dead, compete for leadership
    acquire_leader_lock
fi
```

---

### 5. AZ Events

#### `autoscaling:EC2_AZ_REBALANCE`
**Trigger**: ASG rebalancing across availability zones

**Cluster Actions**:
- Coordinate leadership to ensure leader survives rebalance
- Maintain cluster quorum during instance replacement
- Update AZ distribution tracking

---

## Event Response Matrix

### Complete Event-State-Action Matrix

| AWS Event | Bootstrap | Member | Leader | Slave | Active | Standby | Disabled |
|-----------|-----------|---------|---------|--------|---------|----------|----------|
| **LAUNCH** | Initialize cluster discovery | N/A | N/A | N/A | N/A | N/A | N/A |
| **TERMINATE** | Clean bootstrap state | Leave cluster | **Release lock + transfer** | Compete for leadership | Stop service gracefully | Clean metadata | Minimal cleanup |
| **UNHEALTHY** | Restart bootstrap | Re-register when healthy | **Emergency transfer** | Remove from pool | Stop service, go standby | Continue monitoring | Attempt recovery |
| **SCALE_OUT** | Coordinate with other new instances | N/A | Monitor new members | Assist new member integration | Load balancing adjustment | Potential promotion | N/A |
| **SCALE_IN** | Early termination candidate | Graceful departure | Avoid termination if possible | Normal termination | Service failover | Easy termination | Preferred termination |

## Monitoring and Alerting

### Critical Events Requiring Immediate Attention

1. **Leader Termination without Successor**: No leadership for >60 seconds
2. **Split-Brain Detection**: Multiple leaders simultaneously
3. **Cluster Isolation**: No members can reach Redis
4. **Cascade Failures**: Multiple rapid terminations

### Metrics to Track

```bash
# Event frequency
asg_events_total{event_type="LAUNCH|TERMINATE|UNHEALTHY"}

# Leadership transitions
asg_leadership_changes_total

# Cluster member count
asg_cluster_size{role="leader|slave|active|standby"}

# Event response time
asg_event_response_duration_seconds{event_type}
```

## Best Practices

### 1. Event Response Timing
- **Leadership events**: Respond within 15 seconds
- **Membership events**: Respond within 30 seconds
- **Service events**: Respond within 60 seconds

### 2. Error Handling
- Always log event reception and actions taken
- Implement exponential backoff for Redis operations
- Have fallback procedures for network partitions

### 3. Testing
- Simulate each event type in test environments
- Verify cluster stability during rapid scaling events
- Test split-brain recovery procedures

This event-driven architecture ensures the cluster can adapt to dynamic AWS environments while maintaining service availability and data consistency.