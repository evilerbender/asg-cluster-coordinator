# Service Clustering Coordination Design - Redis Schema Patterns

## Overview

This document defines Redis/ElastiCache schema patterns for supporting multiple independent ASG clusters within a single Redis instance. The design provides namespace isolation while maximizing resource efficiency and operational simplicity.

## Design Requirements

- **Multiple Independent ASG Clusters**: Support numerous ASG clusters in the same AWS VPC
- **Single Redis Instance**: Cost optimization through shared ElastiCache cluster
- **Complete Isolation**: Prevent cross-cluster interference
- **Coordination Support**: Enable heartbeats, leader locks, and membership management
- **Operational Efficiency**: Shared monitoring and cleanup operations

## Key Naming Convention

Use hierarchical key patterns with cluster isolation:

```
asg:{asgName}:{dataType}:{identifier}
```

**Examples:**
- `asg:web-cluster:leader:lock`
- `asg:api-cluster:members:i-1234567890abcdef0`
- `asg:worker-cluster:heartbeat:i-0987654321fedcba0`

## Schema Patterns

### 1. Leader Election Schema

```redis
# Leader lock with TTL (30-second lease)
SET asg:{asgName}:leader:lock {instanceId} EX 30 NX

# Leader metadata
HSET asg:{asgName}:leader:info
  instance_id i-1234567890abcdef0
  acquired_at 1695123456
  last_heartbeat 1695123486
  
# Leader heartbeat (extends TTL)
EXPIRE asg:{asgName}:leader:lock 30
```

**Benefits:**
- Atomic leader election with `SET ... NX`
- Automatic failover via TTL expiration
- Detailed leader metadata for monitoring

### 2. Cluster Membership Schema

```redis
# Active members set with scores as last_seen timestamp
ZADD asg:{asgName}:members {timestamp} {instanceId}

# Member details hash
HSET asg:{asgName}:member:{instanceId}
  state member
  role slave
  service_state active
  joined_at 1695123456
  last_heartbeat 1695123486
  private_ip 10.0.1.100
  availability_zone us-west-2a

# Member heartbeat pattern
ZADD asg:{asgName}:members {current_timestamp} {instanceId}
EXPIRE asg:{asgName}:member:{instanceId} 60
```

**Features:**
- Sorted set enables time-based queries
- Individual member details with TTL
- Automatic cleanup of expired members

### 3. State Tracking Schema

```redis
# Cluster state summary
HSET asg:{asgName}:cluster:state
  total_members 3
  leader_id i-1234567890abcdef0
  active_members 2
  standby_members 1
  last_updated 1695123486

# Role assignments by type
SADD asg:{asgName}:roles:leader i-1234567890abcdef0
SADD asg:{asgName}:roles:slave i-0987654321fedcba0 i-1111222233334444
SADD asg:{asgName}:roles:active i-1234567890abcdef0 i-0987654321fedcba0
SADD asg:{asgName}:roles:standby i-1111222233334444
```

**Advantages:**
- Fast role-based queries
- Aggregate state tracking
- Support for complex role combinations

### 4. Event Log Schema

```redis
# Cluster events with timestamps
ZADD asg:{asgName}:events {timestamp} "leader_elected:{instanceId}"
ZADD asg:{asgName}:events {timestamp} "member_joined:{instanceId}"
ZADD asg:{asgName}:events {timestamp} "member_left:{instanceId}"

# Limit event history (keep last 100 events)
ZREMRANGEBYRANK asg:{asgName}:events 0 -101
```

**Capabilities:**
- Chronological event tracking
- Automatic history management
- Debugging and audit trails

### 5. Health Check Schema

```redis
# Service health per instance
HSET asg:{asgName}:health:{instanceId}
  status healthy
  last_check 1695123486
  check_count 156
  consecutive_failures 0

# Cluster health summary
HSET asg:{asgName}:health:summary
  healthy_count 3
  unhealthy_count 0
  last_leader_check 1695123486
```

**Monitoring:**
- Individual instance health tracking
- Cluster-wide health aggregation
- Failure pattern detection

## Operational Patterns

### Member Registration (Atomic)

```redis
# Atomic member join transaction
MULTI
ZADD asg:{asgName}:members {timestamp} {instanceId}
HSET asg:{asgName}:member:{instanceId} state member joined_at {timestamp}
SADD asg:{asgName}:roles:slave {instanceId}
HINCRBY asg:{asgName}:cluster:state total_members 1
EXEC
```

### Leader Election Process

```redis
# Attempt to acquire leadership
SET asg:{asgName}:leader:lock {instanceId} EX 30 NX

# If successful, update role assignments
MULTI
SREM asg:{asgName}:roles:slave {instanceId}
SADD asg:{asgName}:roles:leader {instanceId}
HSET asg:{asgName}:leader:info instance_id {instanceId} acquired_at {timestamp}
ZADD asg:{asgName}:events {timestamp} "leader_elected:{instanceId}"
EXEC
```

### Cleanup Expired Members

```redis
# Remove members not seen in 60 seconds
ZREMRANGEBYSCORE asg:{asgName}:members 0 {timestamp-60}

# Lua script for atomic cleanup of expired members
local expired = redis.call('ZRANGEBYSCORE', KEYS[1], 0, ARGV[1])
for i=1,#expired do
  redis.call('DEL', 'asg:' .. ARGV[2] .. ':member:' .. expired[i])
  redis.call('SREM', 'asg:' .. ARGV[2] .. ':roles:slave', expired[i])
  redis.call('SREM', 'asg:' .. ARGV[2] .. ':roles:active', expired[i])
  redis.call('ZADD', 'asg:' .. ARGV[2] .. ':events', ARGV[3], 'member_expired:' .. expired[i])
end
redis.call('ZREMRANGEBYSCORE', KEYS[1], 0, ARGV[1])
return #expired
```

## Multi-Cluster Architecture Benefits

### Cost Efficiency
- **Single ElastiCache Cluster**: Serves multiple ASGs reducing infrastructure costs
- **Shared Resources**: Better utilization of Redis memory and connections
- **Simplified Management**: One cluster to monitor and maintain

### Namespace Isolation
- **Key Prefixing**: `asg:{asgName}` prevents key collisions between clusters
- **Independent Operations**: Each cluster operates without affecting others
- **Scalable Design**: Add new clusters without infrastructure changes

### Operational Advantages
- **Cross-Cluster Visibility**: Optional monitoring across all clusters
- **Shared Tooling**: Common cleanup and monitoring scripts
- **Centralized Logging**: All cluster events in single Redis instance

## Security Considerations

### Redis ACL Implementation (Redis 6+)

```redis
# Create users with key pattern restrictions per ASG
ACL SETUSER asg-web-cluster on >password ~asg:web-cluster:* +@all
ACL SETUSER asg-api-cluster on >password ~asg:api-cluster:* +@all
ACL SETUSER asg-worker-cluster on >password ~asg:worker-cluster:* +@all

# Read-only monitoring user for all clusters
ACL SETUSER monitor on >monitorpass ~asg:*:* +@read
```

### Network Security
- **VPC Endpoints**: Use ElastiCache VPC endpoints for secure communication
- **Security Groups**: Restrict Redis access to ASG instances only
- **Encryption**: Enable encryption in transit and at rest

## Monitoring Schema

### Global Cluster Registry

```redis
# Active cluster registry
SADD clusters:active web-cluster api-cluster worker-cluster

# Cluster metadata
HSET cluster:web-cluster:meta
  created_at 1695000000
  service_type web-frontend
  min_instances 2
  max_instances 10
```

### Metrics Collection

```redis
# Per-cluster operational metrics
HSET metrics:asg:{asgName}
  member_count 3
  leader_changes_24h 2
  avg_heartbeat_interval 10.5
  last_incident 1695000000
  uptime_percentage 99.95
```

### Alerting Thresholds

```redis
# Configurable alerting thresholds per cluster
HSET alerts:asg:{asgName}:thresholds
  max_leader_changes_hour 3
  min_healthy_members 1
  max_heartbeat_gap 30
  max_member_join_time 120
```

## Performance Considerations

### Connection Pooling
- **Shared Connections**: Use connection pooling to minimize Redis connections
- **Connection Limits**: Configure appropriate ElastiCache connection limits
- **Failover Handling**: Implement connection retry logic for ElastiCache failover

### Memory Management
- **TTL Strategy**: Aggressive TTLs on temporary data (heartbeats, locks)
- **Data Lifecycle**: Regular cleanup of old events and metrics
- **Memory Monitoring**: Track Redis memory usage across all clusters

### Scalability Patterns
- **Horizontal Scaling**: Design supports unlimited ASG clusters
- **Vertical Scaling**: Single Redis instance can handle hundreds of small clusters
- **Sharding Strategy**: Consider Redis Cluster for very large deployments

## Implementation Guidelines

### Cluster Onboarding
1. **DNS Configuration**: Set up `{asgName}.asgcluster.mydomain.com` CNAME
2. **ACL Setup**: Create cluster-specific Redis users if using ACLs
3. **Monitoring Integration**: Add cluster to monitoring systems
4. **Testing**: Validate leader election and failover scenarios

### Operational Procedures
1. **Health Checks**: Regular validation of cluster state consistency
2. **Backup Strategy**: ElastiCache automatic backups for disaster recovery
3. **Capacity Planning**: Monitor Redis memory and connection usage
4. **Incident Response**: Procedures for Redis failover and cluster recovery

This schema design provides a robust foundation for multi-cluster ASG coordination while maintaining operational simplicity and cost efficiency through shared Redis infrastructure.