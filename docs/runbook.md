# Migration failure

Runbook for CD-012. Use this procedure when the API Railway Pre-Deploy migration fails. A failed pre-deploy prevents the new deployment from proceeding. Railway does not automatically retry the command. Do not promote the release or repeatedly rerun it without understanding the failure.

## First response

1. Stop the release. Do not promote the image to `prod`.
2. Check the API service in Railway `ppd`: confirm the current deployment and `/health` endpoint are healthy. If the existing deployment is unavailable, treat this as an incident and contact the on-call maintainer immediately.
3. Read the failed deployment's Pre-Deploy logs. Record the migration name, error, deployment, environment, and time. Do not paste database credentials or secrets into an issue or chat.
4. Notify the API and database owners. Do not manually edit Prisma migration history or restore a database as a first response.

## Recovery

- **Configuration or connectivity error:** verify the service environment, database connectivity, and that the image contains the expected Prisma CLI and migrations. Correct the configuration through review, then retry in `ppd`.
- **Migration SQL or schema error:** inspect the actual database state and migration history with the API/database owner. Determine whether any DDL or data changes were applied before deciding on a recovery. Prefer a reviewed forward-fix that remains compatible with the current API; do not assume the failed migration made no changes.
- **The current API is unhealthy or data recovery is needed:** escalate to the incident lead and database owner. Use the approved backup/restore procedure in [the migration policy](database-migrations.md#backups-and-restore). A restore needs explicit approval because it can lose writes after the backup point.

Once corrected, rerun the migration in `ppd`, confirm the existing or new API is healthy, and complete smoke tests before promoting. Record the cause, impact, timeline, fix, and follow-up actions in the incident record.

## Escalation

Contact the API owner for Prisma/schema issues, the database owner for database or backup issues, and the production approver for release decisions. Keep production blocked until `ppd` is healthy and the migration is understood.

**Operational verification pending:** this procedure has not yet been exercised in a controlled `ppd` failure test. Verify that a failed pre-deploy leaves the currently running API available before relying on that acceptance criterion.
