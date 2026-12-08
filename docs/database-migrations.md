# Database migration policy

This policy applies to database migrations shipped with `api-leetcode`. It defines the release process in `leetcode-cd`; it does not configure Railway or change the API image.

## Migration compatibility: expand then contract

Every migration must keep the currently deployed API and the new API compatible with the database while a release is in progress.

1. **Expand:** add new tables or nullable/defaulted columns, or make other backward-compatible changes. Do not rename or drop structures still used by deployed code.
2. Deploy API code that can work with both the old and expanded schema. Backfill data separately when needed, using a safe, repeatable process.
3. Stop using the old schema in application code and verify that no running version depends on it.
4. **Contract:** remove old columns, tables, or constraints in a later release, after the old code has been retired.

Database changes move forward. Rolling back an image does not reverse a migration. Prefer a reviewed, forward-fix migration. Restore a database only through the approved recovery procedure below.

## Where migrations run

Run `prisma migrate deploy` as the API service's **Railway Pre-Deploy Command**, not in the container start command and not as a separate migration job in this repository's deployment workflow.

Railway runs the pre-deploy command after building and before deploying the new application. It runs in a separate container with the service's environment variables; the required CLI and migration files therefore must be present in the image. The command must not depend on the application already running or on changes to its filesystem persisting. A non-zero exit prevents the deployment from proceeding; Railway does not automatically retry the failed pre-deploy command. Configure a finite timeout appropriate to the migration.

Railway's documented behavior means a failed pre-deploy should block the new deployment. Verify in `ppd` that the previously deployed API remains healthy before relying on this as a production safeguard; this behavior has not been operationally tested by this repository change.

**API-018 coordination is required before enabling this flow.** The API owner must confirm that the production image contains the exact Prisma CLI and migration files, the configured command can connect to the target database, and the normal container start no longer runs migrations. API-018 (`Ditmar/api-leetcode#72`) remains open; this document does not imply those API changes are complete.

## Release order

1. Review the migration for expand-then-contract compatibility and test it against a copy of production data.
2. Confirm a recent, usable database backup and coordinate any manual pre-release snapshot with the database owner.
3. Deploy the API image to `ppd`. Confirm the Railway Pre-Deploy migration succeeded, then run the API smoke tests and check service health.
4. If the migration or deployment fails, follow the [migration failure runbook](runbook.md#5-what-to-do-if-a-migration-fails). Do not promote the image to production.
5. Promote the same tested image from `ppd` to `prod` only after review and approval. Repeat the migration and health checks there.
6. Deliver destructive contract changes only in a later release, after confirming no running application version uses the old schema.

## Backups and restore

Backup schedules and restores are Railway operations, not repository configuration. A Railway maintainer with access to each database service must confirm how that database stores its data, configure the appropriate automatic backup schedule, and verify that backups are appearing. Railway volume backups apply to data stored on an attached volume; do not assume they cover a database that is not backed by a Railway volume.

Railway currently documents these volume backup schedules and retention periods:

| Schedule | Runs | Retained |
| --- | --- | --- |
| Daily | Every 24 hours | 6 days |
| Weekly | Every 7 days | 27 days |
| Monthly | Every 30 days | 89 days |

More than one schedule can be enabled for a volume. The database owner must select the required retention and confirm any cost implications before making a change. See [Railway volume backups](https://docs.railway.com/volumes/backups) for current behavior and limitations.

To restore a Railway volume backup:

1. Have the incident lead and database owner identify the target project, environment, service, and backup timestamp. Confirm that restoring it is appropriate for the incident and obtain approval before proceeding.
2. In the service's **Backups** tab, select the intended backup and choose **Restore**.
3. Review the staged change and its details. Railway creates a new volume for the restored backup and leaves the previous volume unmounted.
4. Only an authorized maintainer should apply the staged change and redeploy the service. Verify database and API health, and preserve the previous volume until recovery is confirmed.

Restores are not an image rollback and may discard writes made after the selected recovery point. Railway documents that restoring is limited to the same project and environment; newer backups remain on the previous, unmounted volume. Do not run a restore as part of routine release steps.

**Not yet completed:** automatic backups have not been enabled or verified, retention has not been chosen, and no restore test has been performed. These require explicit operational approval and access to the actual Railway database services. Record the approved settings and the result of a restore test before claiming the backup acceptance criteria are met.

## References

- [Railway Pre-Deploy Command](https://docs.railway.com/deployments/pre-deploy-command)
- [Railway volume backups](https://docs.railway.com/volumes/backups)
