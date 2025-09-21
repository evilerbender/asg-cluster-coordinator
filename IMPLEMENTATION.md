# ASG Cluster Coordination System - Implementation

This directory contains a complete implementation of the ASG Service Clustering system with SystemD units, coordination scripts, and administrative tools.

## Components

### Core SystemD Service
- **`asg-instance@.service`** - Main service template that manages different cluster roles
- **`asg-cluster.target`** - Coordination target for cluster-wide operations

### Coordination Scripts
- **`asg-common.sh`** - Shared utilities for Redis operations and cluster coordination
- **`asg-bootstrap.sh`** - Initial instance setup and cluster discovery
- **`asg-member.sh`** - Cluster membership management and leader election attempts
- **`asg-leader.sh`** - Leader coordination and cluster maintenance
- **`asg-slave.sh`** - Follower role with leadership monitoring
- **`asg-active.sh`** - Service state management for active instances
- **`asg-standby.sh`** - Service state management for standby instances
- **`asg-disabled.sh`** - Maintenance mode for cluster member exclusion

### Example Services
- **`example-clustered-web.service`** - Multi-instance web service example (nginx)
- **`example-clustered-database.service`** - Single-instance database example (PostgreSQL)

### Administrative Tools
- **`asg-admin.sh`** - Command-line utility for cluster administration
- **`deploy-cluster.sh`** - Deployment script for setting up the clustering system

### Documentation
- **`README.md`** - Core design specification
- **`IMPLEMENTATION.md`** - This implementation guide
- **`ASG-Service-Clustering-DESIGN.md`** - Detailed design assessment
- **`Service-Clustering-Coordination-DESIGN.md`** - Redis schema patterns
- **`SYSTEMD-TARGET-INTEGRATION.md`** - Target integration documentation

## Service Flow

### Instance Lifecycle
```
AWS Launch → Bootstrap → Member → Leader/Slave → Active/Standby
                                              ↓
                                          Disabled (maintenance)
```

### Role Transitions
1. **Bootstrap**: Initial setup, discovers cluster, transitions to Member
2. **Member**: Sends heartbeats, attempts leader election
3. **Leader**: Maintains Redis lock, performs cluster coordination
4. **Slave**: Monitors leader, ready to take over leadership
5. **Active**: Runs the gated service (leader + slaves for multi-instance)
6. **Standby**: Service stopped (slaves for single-instance services)
7. **Disabled**: Maintenance mode, excluded from cluster

## Service Gating

The system controls when clustered services should run based on cluster role:

### Multi-Instance Services
- **Leader**: Active (runs service)
- **Slaves**: Active (runs service)
- **Pattern**: Load balancing, caching, read replicas

### Single-Instance Services  
- **Leader**: Active (runs service)
- **Slaves**: Standby (service stopped)
- **Pattern**: Primary databases, coordination services

## Deployment

### Quick Start
```bash
# Deploy for multi-instance web service
./deploy-cluster.sh my-web-cluster multi-instance example-clustered-web.service

# Deploy for single-instance database
./deploy-cluster.sh my-db-cluster single-instance example-clustered-database.service

# Start entire cluster coordination
systemctl start asg-cluster.target

# OR start just the bootstrap service
systemctl start asg-instance@bootstrap.service
```

### Configuration
Environment variables for cluster configuration:
- `ASG_NAME` - Cluster name (default: asg-example)
- `SERVICE_TYPE` - multi-instance or single-instance
- `GATED_SERVICE` - SystemD service to control
- `REDIS_HOST` - Redis coordination endpoint

## Administration

### Monitoring
```bash
# Show cluster target status
systemctl status asg-cluster.target

# Show cluster status via admin tool
./asg-admin.sh status

# List cluster members
./asg-admin.sh members

# View recent events
./asg-admin.sh events 20

# Check cluster health
./asg-admin.sh health

# Monitor all cluster services
journalctl -u asg-instance@* -f
```

### Instance Management
```bash
# Start/stop entire cluster
systemctl start asg-cluster.target
systemctl stop asg-cluster.target

# Disable instance for maintenance
./asg-admin.sh disable i-1234567890abcdef0 maintenance

# Re-enable instance
./asg-admin.sh enable i-1234567890abcdef0

# Force enable (bypass health checks)
./asg-admin.sh force-enable i-1234567890abcdef0

# Request health check
./asg-admin.sh health-check i-1234567890abcdef0
```

### Direct Redis Commands
```bash
# View cluster members
redis-cli -h $REDIS_HOST zrange asg:$ASG_NAME:members 0 -1 withscores

# View cluster events
redis-cli -h $REDIS_HOST zrange asg:$ASG_NAME:events -10 -1 withscores

# View cluster state
redis-cli -h $REDIS_HOST hgetall asg:$ASG_NAME:cluster:state

# View role assignments
redis-cli -h $REDIS_HOST smembers asg:$ASG_NAME:roles:leader
redis-cli -h $REDIS_HOST smembers asg:$ASG_NAME:roles:slave
```

## Features

### Robust Coordination
- Redis-based leader election with TTL locks
- Automatic failure detection and recovery
- Split-brain prevention and resolution
- Graceful leadership transitions

### Service Management
- Automatic service start/stop based on cluster role
- Health monitoring and automatic restart
- Support for both multi-instance and single-instance patterns
- Maintenance mode with controlled re-enabling

### Operational Excellence
- Comprehensive logging and event tracking
- Health checks and monitoring integration
- Administrative controls for maintenance
- Configurable timeouts and intervals

### AWS Integration
- ASG-native design with instance metadata
- ElastiCache Redis for coordination
- Multi-AZ resilience through Redis clustering
- Support for multiple independent clusters

## Advanced Usage

### Custom Services
To cluster your own service:

1. Create a SystemD service file (without `WantedBy=` in `[Install]`)
2. Configure the clustering system with your service name
3. Deploy using `deploy-cluster.sh`
4. The coordination system will start/stop your service based on cluster role

### Multiple Clusters
Each ASG can have its own cluster with isolated coordination:
```bash
# Web tier cluster
./deploy-cluster.sh web-tier multi-instance web.service

# Database tier cluster  
./deploy-cluster.sh db-tier single-instance database.service

# Cache tier cluster
./deploy-cluster.sh cache-tier multi-instance redis.service
```

### Monitoring Integration
The system exposes cluster state via Redis for integration with monitoring systems:
- Cluster membership and health in Redis keys
- Event streams for alerting
- Role assignments for service discovery
- Leader election status for coordination

This implementation provides enterprise-grade cluster coordination for AWS ASG environments with production-ready operational controls.