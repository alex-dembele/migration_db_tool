#!/bin/bash

# Database Backup and Restore Tool
# Usage:
#   ./nexah_db_tool.sh backup <env> [db1 db2 ...]          # Backup all or specific databases for environment (dev, stag, prod)
#   ./nexah_db_tool.sh restore <env> <date> [db1 db2 ...]  # Restore all or specific databases for environment from specified date (format: YYYY-MM-DD_HH-MM-SS)
# 
# Prerequisites:
# - AWS CLI configured with access to EKS and S3
# - kubectl installed and configured
# - Run this script in a environment where you can access EKS clusters
# 
# Notes:
# - This script automates the bastion setup, exports/imports, verifications, and S3 interactions.
# - Backups are stored in S3 with timestamp: s3://nxh-pic/rds-mysql-dump/db-<env>-account/db-backups-<timestamp>/
# - If no databases are specified, all non-system databases are processed.
# - Verification steps include checking export sizes, SQL syntax, S3 upload confirmation, and post-restore database checks.

# Environment-specific configurations
declare -A RDS_HOSTS=(
    ["dev"]="dev-rds-host-endpoint"
    ["stag"]="stag-rds-host-endpoint"
    ["prod"]="prod-rds-host-endpoint"
)
declare -A NAMESPACES=(
    ["dev"]="internal-services-ns-dev"
    ["stag"]="internal-services-ns-stag"
    ["prod"]="internal-services-ns-prod"
)
declare -A EKS_CLUSTERS=(
    ["dev"]="eks-cluster-dev"
    ["stag"]="eks-cluster-stag"
    ["prod"]="eks-cluster-prod"
)

# Constants
REGION="us-east-1"
RDS_USER="admin"
RDS_PASS="pwd"  # Note: In production, use secrets management (e.g., AWS Secrets Manager) instead of hardcoding
SSL_CA_URL="https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem"
S3_BUCKET="s3://nxh-pic/rds-mysql-dump"
BASTION_NAME="mysql-bastion"
LOCAL_SSL_CA="/tmp/global-bundle.pem"
BASTION_SSL_CA="/tmp/global-bundle.pem"
DUMP_DIR="/tmp"  # Inside bastion

# Function to update kubeconfig for the environment
update_kubeconfig() {
    local env=$1
    echo "Updating kubeconfig for ${EKS_CLUSTERS[$env]}..."
    aws eks update-kubeconfig --region $REGION --name ${EKS_CLUSTERS[$env]} || { echo "Failed to update kubeconfig"; exit 1; }
}

# Function to deploy bastion pod if not running
deploy_bastion() {
    local env=$1
    local namespace=${NAMESPACES[$env]}
    local rds_host=${RDS_HOSTS[$env]}

    if ! kubectl get pod $BASTION_NAME -n $namespace &> /dev/null; then
        echo "Deploying MySQL bastion in namespace $namespace..."
        kubectl run $BASTION_NAME --image=alpine --namespace=$namespace -- sh -c "
            apk add --no-cache mysql-client socat &&
            wget -O /etc/ssl/certs/rds-combined-ca-bundle.pem $SSL_CA_URL &&
            socat TCP-LISTEN:3306,fork TCP:$rds_host:3306 &
            echo 'Bastion is Ready.' && sleep infinity" || { echo "Failed to deploy bastion"; exit 1; }
        
        # Wait for bastion to be ready
        kubectl wait --for=condition=Ready pod/$BASTION_NAME -n $namespace --timeout=60s || { echo "Bastion not ready"; exit 1; }
    else
        echo "Bastion already running."
    fi
}

# Function to install dependencies inside bastion
install_bastion_deps() {
    local env=$1
    local namespace=${NAMESPACES[$env]}

    echo "Installing dependencies in bastion..."
    kubectl exec -it $BASTION_NAME -n $namespace -- sh -c "
        apk add --no-cache python3 py3-pip mariadb-client &&
        pip install awscli --break-system-packages &&
        aws --version &&
        wget $SSL_CA_URL -O $BASTION_SSL_CA" || { echo "Failed to install deps"; exit 1; }
}

# Function to execute command inside bastion
exec_in_bastion() {
    local env=$1
    local cmd=$2
    local namespace=${NAMESPACES[$env]}
    kubectl exec -it $BASTION_NAME -n $namespace -- sh -c "$cmd" || { echo "Failed to exec in bastion: $cmd"; exit 1; }
}

# Function to copy files to/from bastion
copy_to_bastion() {
    local env=$1
    local local_path=$2
    local bastion_path=$3
    local namespace=${NAMESPACES[$env]}
    kubectl cp $local_path $BASTION_NAME:$bastion_path -n $namespace || { echo "Failed to copy to bastion"; exit 1; }
}

copy_from_bastion() {
    local env=$1
    local bastion_path=$2
    local local_path=$3
    local namespace=${NAMESPACES[$env]}
    kubectl cp $BASTION_NAME:$bastion_path $local_path -n $namespace || { echo "Failed to copy from bastion"; exit 1; }
}

# Function for backup
perform_backup() {
    local env=$1
    shift
    local dbs=("$@")
    local dbs_joined=$(IFS=' '; echo "${dbs[*]}")
    local rds_host=${RDS_HOSTS[$env]}
    local timestamp=$(date +"%Y-%m-%d_%H-%M-%S")
    local s3_path="$S3_BUCKET/db-${env}-account/db-backups-$timestamp"

    # Deploy bastion and install deps
    deploy_bastion $env
    install_bastion_deps $env

    # Create export script
    cat > /tmp/export_dbs.sh << EOF
#!/bin/sh
HOST="$rds_host"
USER="$RDS_USER"
PASS="$RDS_PASS"
SSL_CA="$BASTION_SSL_CA"
DUMP_DIR="$DUMP_DIR"
DBS="$dbs_joined"

cd \$DUMP_DIR
if [ -z "\$DBS" ]; then
    mysql --ssl-ca="\$SSL_CA" -h "\$HOST" -u "\$USER" -p"\$PASS" -e "SHOW DATABASES;" | tail -n +2 | while read DB; do
        if [[ "\$DB" != "information_schema" && "\$DB" != "mysql" && "\$DB" != "performance_schema" && "\$DB" != "sys" ]]; then
            echo "Exporting \$DB to \$DB.sql..."
            mysqldump --ssl-ca="\$SSL_CA" -h "\$HOST" -u "\$USER" -p"\$PASS" --routines --events --triggers --databases "\$DB" > "\$DB.sql" || exit 1
        fi
    done
else
    for DB in \$DBS; do
        if [[ "\$DB" =~ ^(information_schema|mysql|performance_schema|sys)\$ ]]; then
            echo "Skipping system database \$DB"
            continue
        fi
        echo "Exporting \$DB to \$DB.sql..."
        mysqldump --ssl-ca="\$SSL_CA" -h "\$HOST" -u "\$USER" -p"\$PASS" --routines --events --triggers --databases "\$DB" > "\$DB.sql" || exit 1
    done
fi
EOF

    # Copy and run export script in bastion
    copy_to_bastion $env /tmp/export_dbs.sh /tmp/export_dbs.sh
    exec_in_bastion $env "chmod +x /tmp/export_dbs.sh && /tmp/export_dbs.sh"

    # Verify exports: Check file sizes and basic syntax
    echo "Verifying exports..."
    exec_in_bastion $env "
        files=\$(ls $DUMP_DIR/*.sql 2>/dev/null)
        for file in \$files; do
            if [ ! -s \"\$file\" ]; then
                echo \"Error: Empty file \$file\"; exit 1;
            fi
            # Basic syntax check (head and tail for CREATE/END)
            head -n 10 \"\$file\" | grep 'CREATE DATABASE' || { echo \"Error: No CREATE in \$file\"; exit 1; }
            tail -n 10 \"\$file\" | grep 'Dump completed' || { echo \"Error: Incomplete dump in \$file\"; exit 1; }
        done
        echo \"All exports verified.\""
    
    # Upload to S3
    echo "Uploading to S3: $s3_path"
    exec_in_bastion $env "aws s3 cp $DUMP_DIR/ $s3_path/ --exclude \"*\" --include \"*.sql\" --recursive" || { echo "S3 upload failed"; exit 1; }

    # Verify S3 upload: List files and check count
    local local_dump_count=$(exec_in_bastion $env "ls $DUMP_DIR/*.sql 2>/dev/null | wc -l")
    local s3_count=$(aws s3 ls $s3_path/ | grep .sql | wc -l)
    if [ "$local_dump_count" -ne "$s3_count" ]; then
        echo "Error: S3 verification failed (local: $local_dump_count, S3: $s3_count)"; exit 1;
    fi
    echo "Backup completed successfully to $s3_path"
}

# Function for restore
perform_restore() {
    local env=$1
    local date=$2
    shift 2
    local dbs=("$@")
    local dbs_joined=$(IFS=' '; echo "${dbs[*]}")
    local rds_host=${RDS_HOSTS[$env]}
    local s3_path="$S3_BUCKET/db-${env}-account/db-backups-$date"

    # Check if backup exists
    if ! aws s3 ls $s3_path/ &> /dev/null; then
        echo "Error: No backup found at $s3_path"; exit 1;
    fi

    # Deploy bastion and install deps
    deploy_bastion $env
    install_bastion_deps $env

    # Download from S3 to bastion
    echo "Downloading from S3: $s3_path"
    if [ -z "$dbs_joined" ]; then
        exec_in_bastion $env "aws s3 cp $s3_path/. $DUMP_DIR/ --recursive" || { echo "S3 download failed"; exit 1; }
    else
        exec_in_bastion $env "
            for db in $dbs_joined; do
                aws s3 cp $s3_path/\$db.sql $DUMP_DIR/ || exit 1
            done" || { echo "S3 download failed"; exit 1; }
    fi

    # Create import script
    cat > /tmp/import_dbs.sh << EOF
#!/bin/sh
HOST="$rds_host"
USER="$RDS_USER"
PASS="$RDS_PASS"
SSL_CA="$BASTION_SSL_CA"
DUMP_DIR="$DUMP_DIR"
DBS="$dbs_joined"

if [ -z "\$DBS" ]; then
    for file in \$DUMP_DIR/*.sql; do
        [ -f "\$file" ] || continue
        db_name=\$(basename "\$file" .sql)
        [ -s "\$file" ] || { echo "Skipping empty file: \$file"; continue; }

        echo "Creating database \$db_name (if not exists)..."
        mariadb --ssl-ca="\$SSL_CA" -h "\$HOST" -u "\$USER" -p"\$PASS" -e "CREATE DATABASE IF NOT EXISTS \\\`\$db_name\\\`;" || exit 1

        echo "Importing \$file into database \$db_name..."
        mariadb --ssl-ca="\$SSL_CA" -h "\$HOST" -u "\$USER" -p"\$PASS" --max_allowed_packet=512M --comments "\$db_name" < "\$file" || exit 1
    done
else
    for db in \$DBS; do
        file="\$DUMP_DIR/\$db.sql"
        if [ ! -f "\$file" ]; then
            echo "Error: Missing file \$file"; exit 1;
        fi
        db_name="\$db"
        [ -s "\$file" ] || { echo "Skipping empty file: \$file"; continue; }

        echo "Creating database \$db_name (if not exists)..."
        mariadb --ssl-ca="\$SSL_CA" -h "\$HOST" -u "\$USER" -p"\$PASS" -e "CREATE DATABASE IF NOT EXISTS \\\`\$db_name\\\`;" || exit 1

        echo "Importing \$file into database \$db_name..."
        mariadb --ssl-ca="\$SSL_CA" -h "\$HOST" -u "\$USER" -p"\$PASS" --max_allowed_packet=512M --comments "\$db_name" < "\$file" || exit 1
    done
fi
EOF

    # Copy and run import script in bastion
    copy_to_bastion $env /tmp/import_dbs.sh /tmp/import_dbs.sh
    exec_in_bastion $env "chmod +x /tmp/import_dbs.sh && /tmp/import_dbs.sh"

    # Verify restore: Connect to RDS and check databases, tables, procedures
    echo "Verifying restore..."
    exec_in_bastion $env "
        DBS=\"$dbs_joined\"
        if [ -z \"\$DBS\" ]; then
            mysql --ssl-ca=\"\$SSL_CA\" -h \"\$HOST\" -u \"\$USER\" -p\"\$PASS\" -e 'SHOW DATABASES;' > /tmp/dbs.txt
            for db in \$(tail -n +2 /tmp/dbs.txt | grep -vE 'information_schema|mysql|performance_schema|sys'); do
                table_count=\$(mysql --ssl-ca=\"\$SSL_CA\" -h \"\$HOST\" -u \"\$USER\" -p\"\$PASS\" -e \"USE \$db; SHOW TABLES;\" | wc -l)
                if [ \$table_count -lt 1 ]; then echo \"Error: No tables in \$db\"; exit 1; fi
                proc_count=\$(mysql --ssl-ca=\"\$SSL_CA\" -h \"\$HOST\" -u \"\$USER\" -p\"\$PASS\" -e \"USE \$db; SHOW PROCEDURE STATUS;\" | wc -l)
                echo \"Verified \$db: \$table_count tables, \$((proc_count-1)) procedures\"
            done
        else
            for db in \$DBS; do
                table_count=\$(mysql --ssl-ca=\"\$SSL_CA\" -h \"\$HOST\" -u \"\$USER\" -p\"\$PASS\" -e \"USE \$db; SHOW TABLES;\" | wc -l)
                if [ \$table_count -lt 1 ]; then echo \"Error: No tables in \$db\"; exit 1; fi
                proc_count=\$(mysql --ssl-ca=\"\$SSL_CA\" -h \"\$HOST\" -u \"\$USER\" -p\"\$PASS\" -e \"USE \$db; SHOW PROCEDURE STATUS;\" | wc -l)
                echo \"Verified \$db: \$table_count tables, \$((proc_count-1)) procedures\"
            done
        fi
        echo \"All databases restored and verified.\"" || { echo "Restore verification failed"; exit 1; }

    echo "Restore completed successfully from $s3_path"
}

# Cleanup function (optional: delete bastion after operation)
cleanup_bastion() {
    local env=$1
    local namespace=${NAMESPACES[$env]}
    kubectl delete pod $BASTION_NAME -n $namespace --force --grace-period=0 &> /dev/null
    echo "Bastion cleaned up."
}

# Main logic
if [ $# -lt 2 ]; then
    echo "Usage: $0 backup <env> [db1 db2 ...] | restore <env> <date> [db1 db2 ...]"
    exit 1
fi

action=$1
env=$2

if [[ ! "${!RDS_HOSTS[@]}" =~ "$env" ]]; then
    echo "Invalid environment: $env (must be dev, stag, or prod)"
    exit 1
fi

update_kubeconfig $env

case $action in
    backup)
        shift 2
        perform_backup $env "$@"
        ;;
    restore)
        if [ $# -lt 3 ]; then
            echo "Restore requires date: YYYY-MM-DD_HH-MM-SS"
            exit 1
        fi
        date=$3
        shift 3
        perform_restore $env $date "$@"
        ;;
    *)
        echo "Invalid action: $action (must be backup or restore)"
        exit 1
        ;;
esac

# Optional: Cleanup after operation
# cleanup_bastion $env