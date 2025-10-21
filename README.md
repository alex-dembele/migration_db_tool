# Database Backup and Restore Tool

This is a Bash script for automating the backup and restoration of MySQL/MariaDB databases in AWS RDS instances running within Kubernetes (EKS) environments. It supports development (dev), staging (stag), and production (prod) environments.

The tool exports databases completely (including data, stored procedures, triggers, events), verifies the exports, uploads to S3 with timestamps, and allows selective database backup/restore.

## Features
- **Backup**: Export all or specific databases, verify integrity, upload to S3 with timestamp (YYYY-MM-DD_HH-MM-SS).
- **Restore**: Download from S3 (by timestamp), import to RDS, verify restoration (tables, procedures).
- **Selective Mode**: Specify databases to backup/restore.
- **Automation**: Handles bastion pod creation, dependencies installation, and Kubernetes interactions.
- **Verification**: Checks for empty files, syntax, S3 upload counts, and post-restore content.

## Prerequisites
- AWS CLI installed and configured with access keys for EKS and S3.
- `kubectl` installed and configured.
- Access to EKS clusters: `eks-cluster-dev`, `eks-cluster-stag`, `eks-cluster-prod`.
- Permissions to create pods in namespaces: `internal-services-ns-dev`, etc.
- RDS credentials (hardcoded in script for simplicity; use secrets management in production).
- S3 bucket: `backups/rds-mysql-dump`.

**Security Note**: The RDS password is hardcoded. In production, replace with environment variables or AWS Secrets Manager.

## Installation
1. Clone the repository:
   ```
   git clone https://github.com/alex-dembele/migration-db-tool.git
   cd migration-db-tool
   ```
2. Make the script executable:
   ```
   chmod +x migration_db_tool.sh
   ```

## Usage
Run the script with the following commands:

- **Backup all databases**:
  ```
  ./migration_db_tool.sh backup <env>
  ```
  Example: `./migration_db_tool.sh backup dev`

- **Backup specific databases**:
  ```
  ./migration_db_tool.sh backup <env> db1 db2 ...
  ```
  Example: `./migration_db_tool.sh backup dev mydb1 mydb2`

- **Restore all databases from a timestamp**:
  ```
  ./migration_db_tool.sh restore <env> <timestamp>
  ```
  Example: `./migration_db_tool.sh restore dev 2025-10-21_14-30-00`
git commit -m "Add README.md with detailed documentation and usage instructions"
- **Restore specific databases from a timestamp**:
  ```
  ./migration_db_tool.sh restore <env> <timestamp> db1 db2 ...
  ```
  Example: `./migration_db_tool.sh restore dev 2025-10-21_14-30-00 mydb1 mydb2`

`<env>` must be one of: `dev`, `stag`, `prod`.

Backups are stored in: `s3://nxh-pic/rds-mysql-dump/db-<env>-account/db-backups-<timestamp>/`

## How It Works
1. Updates kubeconfig for the environment.
2. Deploys a temporary MySQL bastion pod if needed.
3. Installs dependencies (AWS CLI, MariaDB client) in the bastion.
4. For backup: Exports databases using `mysqldump`, verifies, uploads to S3.
5. For restore: Downloads from S3, imports using `mariadb`, verifies databases/tables/procedures.
6. Optional cleanup of bastion (commented out by default).

## Customization
- Edit constants like `RDS_PASS` or use env vars: `export RDS_PASS=yourpass`.
- Uncomment `cleanup_bastion` for automatic pod deletion.

## Contributing
Fork the repo, create a branch, commit changes, and submit a PR.

## License
MIT License. See [LICENSE](LICENSE) for details.

## Contact
For issues, open a GitHub issue.