# Release checklist

Use this checklist for an API release. Items that do not apply must be marked N/A with a reason.

## Before deploying

- [ ] Review schema changes for expand-then-contract compatibility with both currently deployed and new API code.
- [ ] Test the migration on a copy of production data and record the result.
- [ ] Confirm a recent, usable database backup; coordinate any manual snapshot with the database owner.
- [ ] Confirm API-018's Railway Pre-Deploy command, image contents, and database connection are ready.
- [ ] Confirm no migration is left in the API container's normal start command.

## Pre-production

- [ ] Deploy the candidate API image to `ppd` before `prod`.
- [ ] Confirm the Railway Pre-Deploy migration succeeds.
- [ ] Run API smoke tests and confirm service health in `ppd`.
- [ ] If the pre-deploy migration fails, do not promote; follow [the migration failure runbook](runbook.md#5-what-to-do-if-a-migration-fails) and verify the previously deployed API remains healthy.

## Production

- [ ] Obtain the required review and production approval.
- [ ] Promote the same image tested in `ppd`.
- [ ] Confirm the production pre-deploy migration succeeds and verify API health.
- [ ] Defer destructive contract migrations to a later release after confirming no deployed code uses the old schema.
