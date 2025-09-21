# SystemD Target Integration for ASG Cluster Coordination

## Overview

The ASG cluster coordination system uses SystemD's target mechanism to provide centralized cluster management through the `asg-cluster.target` unit.

## Target Architecture

### `asg-cluster.target`
- **Purpose**: Coordination point for all cluster services
- **Location**: `/etc/systemd/system/asg-cluster.target`
- **Relationship**: All `asg-instance@*.service` units declare `PartOf=asg-cluster.target`

### Benefits of Target Integration

1. **Unified Control**: Start/stop entire cluster with single command
2. **Dependency Management**: Target can define cluster-wide dependencies
3. **Status Visibility**: Check overall cluster health via target status
4. **Clean Shutdown**: Stopping target gracefully shuts down all cluster services
5. **Boot Integration**: Target can be enabled for automatic cluster startup

## Service Relationships

```
asg-cluster.target
├── asg-instance@bootstrap.service (PartOf)
├── asg-instance@member.service (PartOf)
├── asg-instance@leader.service (PartOf)
├── asg-instance@slave.service (PartOf)
├── asg-instance@active.service (PartOf)
├── asg-instance@standby.service (PartOf)
└── asg-instance@disabled.service (PartOf)
```

## Operational Commands

### Cluster-Wide Operations
```bash
# Start entire cluster system
systemctl start asg-cluster.target

# Stop entire cluster system
systemctl stop asg-cluster.target

# Restart entire cluster system
systemctl restart asg-cluster.target

# Check cluster target status
systemctl status asg-cluster.target

# Enable cluster for boot startup
systemctl enable asg-cluster.target
```

### Individual Service Operations
```bash
# Start specific role (still part of cluster)
systemctl start asg-instance@bootstrap.service

# Check specific service status
systemctl status asg-instance@member.service

# View logs for all cluster services
journalctl -u asg-instance@* -f
```

## Target vs Individual Service Control

### When to Use Target Control
- **Initial deployment**: Starting the entire cluster system
- **Maintenance windows**: Shutting down all cluster services
- **Emergency stops**: Immediate cluster-wide shutdown
- **Boot configuration**: Automatic cluster startup

### When to Use Individual Service Control
- **Role transitions**: Controlled transitions between cluster roles
- **Debugging**: Isolating specific service behavior
- **Manual interventions**: Administrative actions on specific instances
- **Development/testing**: Testing individual components

## Integration with ASG Lifecycle

### Instance Launch
1. AWS Launch Template triggers `cloud-init`
2. `cloud-init` installs and enables `asg-cluster.target`
3. Target starts `asg-instance@bootstrap.service` by default
4. Bootstrap discovers cluster and transitions to appropriate role

### Instance Termination
1. AWS sends termination signal to instance
2. SystemD receives shutdown signal
3. `asg-cluster.target` stops, triggering all cluster services to stop
4. Services perform graceful cleanup (release Redis locks, etc.)
5. Instance terminates cleanly

### Scale Events
- **Scale Out**: New instances bootstrap and join existing cluster
- **Scale In**: Terminated instances clean up and leave cluster gracefully
- **Leader Failure**: Remaining instances detect and elect new leader

## Monitoring and Observability

### Target Status Monitoring
```bash
# Check if cluster is active
systemctl is-active asg-cluster.target

# Get detailed cluster status
systemctl status asg-cluster.target

# List all cluster services
systemctl list-dependencies asg-cluster.target
```

### Service Discovery
The target structure allows monitoring systems to:
- Discover all cluster services via target dependencies
- Monitor cluster health through target status
- Correlate service failures with cluster state
- Implement cluster-aware alerting

## Best Practices

### Deployment
1. Always install `asg-cluster.target` alongside service templates
2. Use `systemctl enable asg-cluster.target` for boot startup
3. Test target operations in non-production environments
4. Document cluster dependencies in target unit file

### Operations
1. Use target control for cluster-wide operations
2. Use individual service control for role-specific actions
3. Monitor target status for overall cluster health
4. Include target status in monitoring dashboards

### Troubleshooting
1. Check target status first when investigating cluster issues
2. Use `journalctl -u asg-cluster.target` for cluster-level events
3. Examine individual services only after target-level analysis
4. Verify target dependencies match expected cluster configuration

## Advanced Configuration

### Custom Target Dependencies
```ini
[Unit]
Description=ASG Cluster Coordination Target
After=network-online.target redis-connectivity.service
Wants=network-online.target
Requires=redis-connectivity.service
```

### Resource Management
The target can define cluster-wide resource constraints:
```ini
[Unit]
# Slice for resource management
Slice=asg-cluster.slice
```

### Conditional Startup
```ini
[Unit]
# Only start if cluster configuration exists
ConditionPathExists=/etc/asg-cluster/config
```

This target integration provides the foundation for enterprise-grade cluster lifecycle management while maintaining the flexibility of individual service control when needed.