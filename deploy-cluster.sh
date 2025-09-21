#!/bin/bash
# Example deployment script for ASG cluster coordination
# This script shows how to deploy and configure the clustering system

set -euo pipefail

# Configuration
ASG_NAME="${1:-asg-example}"
SERVICE_TYPE="${2:-multi-instance}"  # or single-instance
GATED_SERVICE="${3:-example-clustered-web.service}"
REDIS_HOST="${ASG_NAME}.asgcluster.mydomain.com"

echo "Deploying ASG cluster coordination for: $ASG_NAME"
echo "Service type: $SERVICE_TYPE"
echo "Gated service: $GATED_SERVICE"
echo "Redis host: $REDIS_HOST"

# Create deployment directory
DEPLOY_DIR="/opt/asg-cluster"
mkdir -p "$DEPLOY_DIR"

# Copy all coordination scripts
cp /opt/asg-cluster-coordinator/asg-*.sh "$DEPLOY_DIR/"
cp /opt/asg-cluster-coordinator/asg-instance@.service /etc/systemd/system/
cp /opt/asg-cluster-coordinator/asg-cluster.target /etc/systemd/system/

# Make scripts executable
chmod +x "$DEPLOY_DIR"/asg-*.sh

# Create environment file for the cluster service
cat > /etc/systemd/system/asg-instance@.service.d/override.conf << EOF
[Service]
Environment=ASG_NAME=$ASG_NAME
Environment=SERVICE_TYPE=$SERVICE_TYPE
Environment=GATED_SERVICE=$GATED_SERVICE
Environment=REDIS_HOST=$REDIS_HOST
EOF

# Create systemd directory if it doesn't exist
mkdir -p /etc/systemd/system/asg-instance@.service.d

# Update script paths in the service file
sed -i "s|/opt/asg-cluster-coordinator/|$DEPLOY_DIR/|g" /etc/systemd/system/asg-instance@.service

# Copy example service files
if [[ "$GATED_SERVICE" == "example-clustered-web.service" ]]; then
    cp /opt/asg-cluster-coordinator/example-clustered-web.service /etc/systemd/system/
elif [[ "$GATED_SERVICE" == "example-clustered-database.service" ]]; then
    cp /opt/asg-cluster-coordinator/example-clustered-database.service /etc/systemd/system/
fi

# Install required packages
echo "Installing required packages..."
if command -v yum >/dev/null; then
    yum install -y redis-tools
elif command -v apt-get >/dev/null; then
    apt-get update && apt-get install -y redis-tools
fi

# Reload systemd
systemctl daemon-reload

# Enable the cluster target and service (but don't start it yet)
systemctl enable asg-cluster.target
systemctl enable asg-instance@bootstrap.service

echo "Deployment completed!"
echo ""
echo "To start the cluster coordination:"
echo "  systemctl start asg-cluster.target"
echo "  # OR start just the bootstrap service:"
echo "  systemctl start asg-instance@bootstrap.service"
echo ""
echo "To stop the entire cluster:"
echo "  systemctl stop asg-cluster.target"
echo ""
echo "To monitor cluster status:"
echo "  systemctl status asg-cluster.target"
echo "  journalctl -u asg-instance@* -f"
echo ""
echo "To manually disable an instance:"
echo "  systemctl start asg-instance@disabled.service"
echo ""
echo "Administrative commands via Redis:"
echo "  # Re-enable a disabled instance"
echo "  redis-cli -h $REDIS_HOST set asg:$ASG_NAME:reenable:\$(instance-id) admin_request"
echo ""
echo "  # Force health check"
echo "  redis-cli -h $REDIS_HOST set asg:$ASG_NAME:admin:\$(instance-id) health_check"
echo ""
echo "Cluster monitoring via Redis:"
echo "  # View cluster members"
echo "  redis-cli -h $REDIS_HOST zrange asg:$ASG_NAME:members 0 -1 withscores"
echo ""
echo "  # View cluster events"
echo "  redis-cli -h $REDIS_HOST zrange asg:$ASG_NAME:events -10 -1 withscores"
echo ""
echo "  # View cluster state"
echo "  redis-cli -h $REDIS_HOST hgetall asg:$ASG_NAME:cluster:state"