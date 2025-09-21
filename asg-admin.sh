#!/bin/bash
# Administrative utility for managing ASG cluster instances
# This script provides convenient commands for cluster administration

set -euo pipefail

# Configuration
ASG_NAME="${ASG_NAME:-asg-example}"
REDIS_HOST="${REDIS_HOST:-${ASG_NAME}.asgcluster.mydomain.com}"
REDIS_PORT="${REDIS_PORT:-6379}"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

usage() {
    cat << EOF
ASG Cluster Administration Utility

Usage: $0 <command> [options]

Commands:
  status                    Show cluster status
  members                   List cluster members
  events [count]           Show recent cluster events (default: 10)
  leader                   Show current leader
  roles                    Show role assignments
  health                   Show cluster health summary
  
  disable <instance-id> [reason]     Disable an instance
  enable <instance-id>               Re-enable a disabled instance
  force-enable <instance-id>         Force re-enable (bypass checks)
  health-check <instance-id>         Request health check
  
  cleanup                   Clean up expired members
  reset-events             Clear event history
  
Environment Variables:
  ASG_NAME      - Cluster name (default: asg-example)
  REDIS_HOST    - Redis hostname (default: \${ASG_NAME}.asgcluster.mydomain.com)
  REDIS_PORT    - Redis port (default: 6379)

Examples:
  $0 status
  $0 members
  $0 events 20
  $0 disable i-1234567890abcdef0 maintenance
  $0 enable i-1234567890abcdef0
EOF
}

# Redis command wrapper
redis_cmd() {
    redis-cli -h "${REDIS_HOST}" -p "${REDIS_PORT}" "$@" 2>/dev/null || {
        echo -e "${RED}Error: Failed to connect to Redis at ${REDIS_HOST}:${REDIS_PORT}${NC}" >&2
        exit 1
    }
}

# Format timestamp
format_timestamp() {
    local timestamp="$1"
    date -d "@$timestamp" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$timestamp"
}

# Show cluster status
show_status() {
    echo -e "${BLUE}=== ASG Cluster Status: $ASG_NAME ===${NC}"
    
    local cluster_state=$(redis_cmd HGETALL "asg:${ASG_NAME}:cluster:state" | paste - - 2>/dev/null || echo "")
    
    if [[ -n "$cluster_state" ]]; then
        echo "Cluster State:"
        while IFS=$'\t' read -r key value; do
            case "$key" in
                "last_updated")
                    echo "  $key: $(format_timestamp "$value")"
                    ;;
                *)
                    echo "  $key: $value"
                    ;;
            esac
        done <<< "$cluster_state"
    else
        echo -e "${YELLOW}No cluster state information available${NC}"
    fi
    
    echo ""
    show_leader
    echo ""
    show_members
}

# Show cluster members
show_members() {
    echo -e "${BLUE}=== Cluster Members ===${NC}"
    
    local members=$(redis_cmd ZRANGE "asg:${ASG_NAME}:members" 0 -1 WITHSCORES)
    
    if [[ -n "$members" ]]; then
        echo "Instance ID                  Last Seen"
        echo "---------------------------- --------------------------"
        
        local instance_id=""
        while read -r line; do
            if [[ -z "$instance_id" ]]; then
                instance_id="$line"
            else
                local timestamp="$line"
                local formatted_time=$(format_timestamp "$timestamp")
                printf "%-28s %s\n" "$instance_id" "$formatted_time"
                instance_id=""
            fi
        done <<< "$members"
    else
        echo -e "${YELLOW}No cluster members found${NC}"
    fi
}

# Show recent events
show_events() {
    local count="${1:-10}"
    echo -e "${BLUE}=== Recent Cluster Events (last $count) ===${NC}"
    
    local events=$(redis_cmd ZRANGE "asg:${ASG_NAME}:events" -"$count" -1 WITHSCORES)
    
    if [[ -n "$events" ]]; then
        echo "Timestamp            Event"
        echo "-------------------- ----------------------------------------"
        
        local event=""
        while read -r line; do
            if [[ -z "$event" ]]; then
                event="$line"
            else
                local timestamp="$line"
                local formatted_time=$(format_timestamp "$timestamp")
                printf "%-20s %s\n" "$formatted_time" "$event"
                event=""
            fi
        done <<< "$events"
    else
        echo -e "${YELLOW}No events found${NC}"
    fi
}

# Show current leader
show_leader() {
    local leader=$(redis_cmd GET "asg:${ASG_NAME}:leader:lock" 2>/dev/null || echo "")
    
    if [[ -n "$leader" ]]; then
        echo -e "${GREEN}Current Leader: $leader${NC}"
        
        local leader_info=$(redis_cmd HGETALL "asg:${ASG_NAME}:leader:info" | paste - - 2>/dev/null || echo "")
        if [[ -n "$leader_info" ]]; then
            while IFS=$'\t' read -r key value; do
                case "$key" in
                    "acquired_at"|"last_heartbeat")
                        echo "  $key: $(format_timestamp "$value")"
                        ;;
                    *)
                        echo "  $key: $value"
                        ;;
                esac
            done <<< "$leader_info"
        fi
    else
        echo -e "${RED}No current leader${NC}"
    fi
}

# Show role assignments
show_roles() {
    echo -e "${BLUE}=== Role Assignments ===${NC}"
    
    for role in leader slave active standby; do
        local members=$(redis_cmd SMEMBERS "asg:${ASG_NAME}:roles:$role" 2>/dev/null || echo "")
        echo -e "${YELLOW}$role:${NC}"
        if [[ -n "$members" ]]; then
            while read -r member; do
                [[ -n "$member" ]] && echo "  $member"
            done <<< "$members"
        else
            echo "  (none)"
        fi
    done
}

# Show cluster health
show_health() {
    echo -e "${BLUE}=== Cluster Health ===${NC}"
    
    local health_summary=$(redis_cmd HGETALL "asg:${ASG_NAME}:health:summary" | paste - - 2>/dev/null || echo "")
    
    if [[ -n "$health_summary" ]]; then
        echo "Health Summary:"
        while IFS=$'\t' read -r key value; do
            case "$key" in
                "last_leader_check")
                    echo "  $key: $(format_timestamp "$value")"
                    ;;
                *)
                    echo "  $key: $value"
                    ;;
            esac
        done <<< "$health_summary"
    else
        echo -e "${YELLOW}No health information available${NC}"
    fi
}

# Disable an instance
disable_instance() {
    local instance_id="$1"
    local reason="${2:-manual}"
    
    echo "Disabling instance $instance_id (reason: $reason)"
    
    # Set disable signal
    redis_cmd SET "asg:${ASG_NAME}:disable:$instance_id" "$reason" EX 300 >/dev/null
    
    echo -e "${GREEN}Disable signal sent to $instance_id${NC}"
    echo "The instance should transition to disabled state within 30 seconds"
}

# Enable an instance
enable_instance() {
    local instance_id="$1"
    
    echo "Enabling instance $instance_id"
    
    # Set re-enable signal
    redis_cmd SET "asg:${ASG_NAME}:reenable:$instance_id" "admin_request" EX 300 >/dev/null
    
    echo -e "${GREEN}Re-enable signal sent to $instance_id${NC}"
    echo "The instance should transition to member state if conditions are met"
}

# Force enable an instance
force_enable_instance() {
    local instance_id="$1"
    
    echo "Force enabling instance $instance_id (bypassing health checks)"
    
    # Set force enable signal
    redis_cmd SET "asg:${ASG_NAME}:admin:$instance_id" "force_reenable" EX 300 >/dev/null
    
    echo -e "${GREEN}Force enable signal sent to $instance_id${NC}"
    echo "The instance should transition to member state immediately"
}

# Request health check
health_check_instance() {
    local instance_id="$1"
    
    echo "Requesting health check for instance $instance_id"
    
    # Set health check signal
    redis_cmd SET "asg:${ASG_NAME}:admin:$instance_id" "health_check" EX 300 >/dev/null
    
    echo -e "${GREEN}Health check request sent to $instance_id${NC}"
    echo "Check the results with: $0 health"
}

# Clean up expired members
cleanup_expired() {
    echo "Cleaning up expired cluster members..."
    
    local cutoff_time=$(($(date +%s) - 120))  # 2 minutes
    local expired_count=$(redis_cmd ZREMRANGEBYSCORE "asg:${ASG_NAME}:members" 0 "$cutoff_time")
    
    echo -e "${GREEN}Cleaned up $expired_count expired members${NC}"
}

# Reset event history
reset_events() {
    echo "Clearing event history..."
    
    redis_cmd DEL "asg:${ASG_NAME}:events" >/dev/null
    
    echo -e "${GREEN}Event history cleared${NC}"
}

# Main command processing
case "${1:-}" in
    "status")
        show_status
        ;;
    "members")
        show_members
        ;;
    "events")
        show_events "${2:-10}"
        ;;
    "leader")
        show_leader
        ;;
    "roles")
        show_roles
        ;;
    "health")
        show_health
        ;;
    "disable")
        if [[ -z "${2:-}" ]]; then
            echo -e "${RED}Error: Instance ID required${NC}" >&2
            usage
            exit 1
        fi
        disable_instance "$2" "${3:-manual}"
        ;;
    "enable")
        if [[ -z "${2:-}" ]]; then
            echo -e "${RED}Error: Instance ID required${NC}" >&2
            usage
            exit 1
        fi
        enable_instance "$2"
        ;;
    "force-enable")
        if [[ -z "${2:-}" ]]; then
            echo -e "${RED}Error: Instance ID required${NC}" >&2
            usage
            exit 1
        fi
        force_enable_instance "$2"
        ;;
    "health-check")
        if [[ -z "${2:-}" ]]; then
            echo -e "${RED}Error: Instance ID required${NC}" >&2
            usage
            exit 1
        fi
        health_check_instance "$2"
        ;;
    "cleanup")
        cleanup_expired
        ;;
    "reset-events")
        reset_events
        ;;
    "")
        usage
        ;;
    *)
        echo -e "${RED}Error: Unknown command: ${1}${NC}" >&2
        usage
        exit 1
        ;;
esac