# ASG Service Clustering System

Enterprise-grade service clustering and coordination system for AWS Auto Scaling Groups using SystemD service templates and Redis-based coordination.

## Table of Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Service Patterns](#service-patterns)
- [Quick Start](#quick-start)
- [Configuration](#configuration)
- [State Management](#state-management)
- [Operations](#operations)
- [Troubleshooting](#troubleshooting)
- [Documentation](#documentation)

## Overview

This system provides automatic service clustering and coordination for applications running in AWS Auto Scaling Groups. It ensures high availability through leader election, automatic failover, and intelligent service distribution across cluster members.

### Key Features

- **Redis-Based Coordination**: Distributed coordination using AWS ElastiCache Redis
- **SystemD Integration**: Native SystemD service templates with state management
- **Automatic Leader Election**: Consensus-based leadership with automatic failover
- **Service Gating**: Support for both single-instance and multi-instance service patterns
- **AWS Integration**: Native ASG lifecycle handling and CloudWatch integration
- **Health Monitoring**: Comprehensive health checks with automatic recovery
- **Zero-Downtime Scaling**: Graceful handling of scale-out and scale-in events

### Use Cases

- **Database Clustering**: MySQL/PostgreSQL primary-replica coordination
- **Message Queue Coordination**: RabbitMQ/Apache Kafka cluster management
- **Load Balancer Orchestration**: HAProxy/Nginx cluster coordination
- **Microservice Leadership**: Service mesh coordination and leadership
- **Batch Processing**: Distributed job coordination and scheduling
- **Configuration Management**: Consul/etcd cluster coordination

## Architecture

### System Components

```
┌─────────────────┐    ┌──────────────────┐    ┌─────────────────┐
│   AWS ASG       │    │   Redis Cluster  │    │   Service       │
│                 │    │   (ElastiCache)  │    │   Applications  │
│ ┌─────────────┐ │    │                  │    │                 │
│ │ Instance 1  │◄┼────┼──────────────────┼────┤ ┌─────────────┐ │
│ │ (Leader)    │ │    │                  │    │ │   Gated     │ │
│ └─────────────┘ │    │  Leadership      │    │ │   Service   │ │
│ ┌─────────────┐ │    │  Coordination    │    │ └─────────────┘ │
│ │ Instance 2  │◄┼────┼──────────────────┼────┤ ┌─────────────┐ │
│ │ (Slave)     │ │    │                  │    │ │   Gated     │ │
│ └─────────────┘ │    │  State           │    │ │   Service   │ │
│ ┌─────────────┐ │    │  Management      │    │ └─────────────┘ │
│ │ Instance 3  │◄┼────┼──────────────────┼────┤ ┌─────────────┐ │
│ │ (Slave)     │ │    │                  │    │ │   Gated     │ │
│ └─────────────┘ │    │                  │    │ │   Service   │ │
└─────────────────┘    └──────────────────┘    │ └─────────────┘ │
                                               └─────────────────┘
```

### Core Services

- **`asg-instance@.service`**: SystemD template service for role-based coordination
- **`asg-cluster.target`**: SystemD target for cluster-wide operations
- **Role Scripts**: `asg-bootstrap.sh`, `asg-member.sh`, `asg-leader.sh`, `asg-slave.sh`, etc.
- **Common Library**: `asg-common.sh` with shared coordination functions

### Redis Schema

```
asg:{asgName}:members           # Sorted set of cluster members with heartbeat timestamps
asg:{asgName}:leader:lock       # Leadership lock with TTL
asg:{asgName}:leader:info       # Leader metadata
asg:{asgName}:roles:{role}      # Sets of instances in specific roles
asg:{asgName}:member:{id}       # Individual member metadata
asg:{asgName}:events            # Audit log of cluster events
```

## Service Patterns

### Single-Instance Services

Services that require exclusive execution (databases, schedulers, coordinators):

```bash
# Configuration
SERVICE_TYPE="single-instance"
GATED_SERVICE="mysql"

# Behavior
# - Only runs on cluster leader
# - Automatic failover when leadership changes
# - Zero-downtime leadership transfer
```

**Examples**: MySQL primary, PostgreSQL primary, MongoDB primary, Cron coordinators

### Multi-Instance Services

Services that can run on multiple instances simultaneously (web servers, caches, workers):

```bash
# Configuration
SERVICE_TYPE="multi-instance"
GATED_SERVICE="nginx"
TARGET_ACTIVE_SERVICES=3
MAX_ACTIVE_SERVICES=5

# Behavior
# - Runs on multiple cluster members
# - Dynamic capacity management
# - Load-based scaling
```

**Examples**: Nginx, HAProxy, Redis cluster nodes, RabbitMQ nodes, Worker processes

## Quick Start

### 1. Prerequisites

- AWS Auto Scaling Group configured
- Redis cluster (AWS ElastiCache recommended)
- EC2 instances with SystemD support

### 2. Installation

```bash
# Clone the repository
git clone https://github.com/evilerbender/asg-cluster-coordinator.git
cd asg-cluster-coordinator

# Install the system
sudo ./install.sh

# Configure for your environment
sudo cp asg-common.sh.example asg-common.sh
sudo vim asg-common.sh  # Edit configuration
```

### 3. Configuration

Edit `/opt/asg-cluster-coordinator/asg-common.sh`:

```bash
# Basic Configuration
ASG_NAME="my-application-asg"
REDIS_HOST="my-asg.redis.amazonaws.com"
REDIS_PORT="6379"

# Service Configuration
SERVICE_TYPE="single-instance"  # or "multi-instance"
GATED_SERVICE="mysql"
TARGET_ACTIVE_SERVICES=3        # For multi-instance only
MAX_ACTIVE_SERVICES=5           # For multi-instance only

# Health Check Configuration
HEALTH_CHECK_PORT="3306"
HEALTH_CHECK_INTERVAL=30
```

### 4. AWS Launch Template

Include in your EC2 Launch Template user data:

```bash
#!/bin/bash
# Install and start the clustering system
systemctl enable asg-instance@bootstrap.service
systemctl start asg-instance@bootstrap.service
```

### 5. Deploy

```bash
# Create new Auto Scaling Group or update existing
aws autoscaling update-auto-scaling-group \
    --auto-scaling-group-name my-application-asg \
    --launch-template LaunchTemplateName=my-template,Version=1
```

## Configuration

### Environment Variables

| Variable | Description | Default | Required |
|----------|-------------|---------|----------|
| `ASG_NAME` | Auto Scaling Group name | - | Yes |
| `REDIS_HOST` | Redis server hostname | - | Yes |
| `REDIS_PORT` | Redis server port | 6379 | No |
| `SERVICE_TYPE` | Service pattern type | single-instance | No |
| `GATED_SERVICE` | SystemD service to gate | - | No |
| `TARGET_ACTIVE_SERVICES` | Target active instances (multi-instance) | 3 | No |
| `MAX_ACTIVE_SERVICES` | Maximum active instances (multi-instance) | ASG size | No |
| `HEALTH_CHECK_PORT` | Port for health checks | - | No |
| `HEALTH_CHECK_INTERVAL` | Health check frequency (seconds) | 30 | No |

### Service-Specific Configuration

#### Database Services (MySQL/PostgreSQL)
```bash
SERVICE_TYPE="single-instance"
GATED_SERVICE="mysql"
HEALTH_CHECK_PORT="3306"
SINGLE_INSTANCE_RECOVERY_STRATEGY="restart_with_failover"
```

#### Load Balancers (HAProxy/Nginx)
```bash
SERVICE_TYPE="multi-instance"
GATED_SERVICE="haproxy"
TARGET_ACTIVE_SERVICES=3
MAX_ACTIVE_SERVICES=5
HEALTH_CHECK_PORT="80"
```

#### Message Queues (RabbitMQ)
```bash
SERVICE_TYPE="multi-instance"
GATED_SERVICE="rabbitmq-server"
TARGET_ACTIVE_SERVICES=3
HEALTH_CHECK_PORT="5672"
```

## State Management

### Cluster Roles

| Role | Description | Service State | Constraints |
|------|-------------|---------------|-------------|
| `bootstrap` | Initial instance setup | - | Transitions to `member` |
| `member` | Active cluster participant | - | Base role for all participants |
| `leader` | Cluster coordinator | Active (single-instance) | Only one per cluster |
| `slave` | Follower instances | Standby/Active | Multiple per cluster |
| `active` | Running gated service | Running | Based on capacity rules |
| `standby` | Ready but not running | Stopped | Waiting for activation |
| `disabled` | Maintenance mode | Stopped | Excluded from cluster |

### State Transitions

```
┌─────────────┐    ┌────────────┐    ┌────────────┐
│  Bootstrap  ├────► Member     ├────► Leader     │
└─────────────┘    └─────┬──────┘    └─────┬──────┘
                         │                 │
                         ▼                 ▼
                   ┌─────────────┐   ┌────────────┐
                   │    Slave    ◄───┤  Disabled  │
                   └─────┬───────┘   └────────────┘
                         │
                         ▼
                   ┌─────────────┐
                   │ Active/     │
                   │ Standby     │
                   └─────────────┘
```

## Operations

### Cluster Management

```bash
# Check cluster status
sudo systemctl status asg-cluster.target

# View cluster members
redis-cli -h your-redis-host ZRANGE asg:your-asg:members 0 -1 WITHSCORES

# View current leader
redis-cli -h your-redis-host GET asg:your-asg:leader:lock

# Emergency cluster stop
sudo systemctl stop asg-cluster.target

# Disable specific instance
sudo touch /tmp/asg-disable-signal
```

### Service Operations

```bash
# View service status across cluster
redis-cli -h your-redis-host SMEMBERS asg:your-asg:roles:active

# Force leadership election
redis-cli -h your-redis-host DEL asg:your-asg:leader:lock

# Scale active services (multi-instance)
redis-cli -h your-redis-host HSET asg:your-asg:config TARGET_ACTIVE_SERVICES 5
```

### Monitoring

```bash
# View cluster events
redis-cli -h your-redis-host ZREVRANGE asg:your-asg:events 0 10 WITHSCORES

# Check instance health
redis-cli -h your-redis-host HGET asg:your-asg:member:i-1234567890abcdef0 service_health

# Monitor leadership changes
redis-cli -h your-redis-host --latency-history -i 1 GET asg:your-asg:leader:lock
```

## Troubleshooting

### Common Issues

#### Split-Brain Conditions
**Symptom**: Multiple leaders detected
**Solution**: 
```bash
# Check for multiple leaders
redis-cli SMEMBERS asg:your-asg:roles:leader

# Force clean leadership election
redis-cli DEL asg:your-asg:leader:lock
redis-cli DEL asg:your-asg:leader:info
```

#### Service Startup Failures
**Symptom**: Services fail to start on leader
**Solution**:
```bash
# Check service logs
journalctl -u your-gated-service -f

# Verify service configuration
systemctl status your-gated-service

# Check cluster role status
systemctl status asg-instance@leader.service
```

#### Redis Connectivity Issues
**Symptom**: Instances cannot join cluster
**Solution**:
```bash
# Test Redis connectivity
redis-cli -h your-redis-host ping

# Check security groups
# Verify ElastiCache configuration
# Check DNS resolution
```

### Debug Mode

Enable detailed logging:
```bash
export ASG_DEBUG=1
systemctl restart asg-instance@member.service
journalctl -u asg-instance@member.service -f
```

## Documentation

### Detailed Documentation

- **[AWS ASG Event Signals](docs/AWS-ASG-EVENT-SIGNALS.md)**: AWS event handling and response procedures
- **[Cluster Initialization](docs/CLUSTER-INIT.md)**: Complete cluster formation walkthrough
- **[State Transitions](docs/CLUSTER-STATE-TRANSISTIONS.md)**: Detailed state transition matrix
- **[Scaling Events](docs/SCALING-EVENTS.md)**: Cluster behavior during ASG scaling
- **[Multi-Instance Service Gates](docs/SERVICE-GATES-MULTI-INSTANCE.md)**: Multi-instance service lifecycle
- **[Single-Instance Service Gates](docs/SERVICE-GATES-SINGLE-INSTANCE.md)**: Single-instance service coordination

### API Reference

- **[Redis Schema](docs/REDIS-SCHEMA.md)**: Complete Redis data structure documentation
- **[Configuration Reference](docs/CONFIGURATION.md)**: All configuration options and defaults
- **[Monitoring Guide](docs/MONITORING.md)**: Health checks, metrics, and alerting

### Example Configurations

- **[MySQL Cluster](examples/mysql-cluster/)**: Single-instance database coordination
- **[HAProxy Cluster](examples/haproxy-cluster/)**: Multi-instance load balancer coordination
- **[RabbitMQ Cluster](examples/rabbitmq-cluster/)**: Message queue cluster coordination

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## Contributing

Please read [CONTRIBUTING.md](CONTRIBUTING.md) for details on our code of conduct and the process for submitting pull requests.

## Support

- **Issues**: [GitHub Issues](https://github.com/evilerbender/asg-cluster-coordinator/issues)
- **Documentation**: [Wiki](https://github.com/evilerbender/asg-cluster-coordinator/wiki)
- **Discussions**: [GitHub Discussions](https://github.com/evilerbender/asg-cluster-coordinator/discussions)
