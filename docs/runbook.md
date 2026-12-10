# Runbook: deploys and incidents

This runbook is for the person who deploys, or who is on call when something breaks. It is written in simple English on purpose. Read it top to bottom once, so you know where things are. During an incident, jump straight to the section you need.

> **Prod is broken right now?** Go to [2. How to roll back](#2-how-to-roll-back). Then read [3. How to read logs in Railway](#3-how-to-read-logs-in-railway) to find the cause.

Items marked **TODO (team)** are facts this repository does not contain. Fill them in before you rely on them.

## Contents

1. [How to deploy](#1-how-to-deploy)
2. [How to roll back](#2-how-to-roll-back)
3. [How to read logs in Railway](#3-how-to-read-logs-in-railway)
4. [How to rotate a secret](#4-how-to-rotate-a-secret)
5. [What to do if a migration fails](#5-what-to-do-if-a-migration-fails)
6. [What to do if the database is down](#6-what-to-do-if-the-database-is-down)
7. [Who approves prod](#7-who-approves-prod)
8. [Who to call](#8-who-to-call)
9. [Incident template](#9-incident-template)
10. [Game day](#10-game-day)

## The basics

- Two apps: `api-leetcode` (backend) and `leetcode-spa` (frontend).
- Two environments: `ppd` (pre-production) and `prod`. Both live in the Railway project `leetcode`.
- The desired state is in this repo: `apps/<app>/<env>.json`. A merge to `master` that changes one of these files **is** a deployment. A merge that changes other files (like this one) does not deploy.
- Images come from Docker Hub (`ditmar/<app>:X.Y.Z`). The tag `latest` is never allowed in `ppd` or `prod`.
- The workflows are in the **Actions** tab: `Deploy to Railway`, `Promote Between Environments` and `Rollback Environment`.

You need:

- Write access to this repo, to run workflows and open PRs.
- Access to the Railway project `leetcode`, to read logs and variables.
- Optional: `git`, `jq`, `curl` and the GitHub CLI (`gh`) on your machine. The commands below use them.

### Health check

Each JSON file has a `healthUrl`. This one command checks any app and environment:

```bash
curl -fsS --max-time 10 "$(jq -r '.healthUrl' apps/api-leetcode/prod.json)"
```

If it prints an error, or no answer, the app is not healthy. Change the path to check another app or environment.

---

## 1. How to deploy

### Deploy a new version to `ppd`

1. Make sure the image exists on Docker Hub:

   ```bash
   TARGET_ENV=ppd bash scripts/validate-image.sh ditmar/api-leetcode:0.2.0
   ```

2. Create a branch and change only the `image` line in `apps/api-leetcode/ppd.json`. Commit and open a PR to `master`:

   ```bash
   git checkout -b deploy/api-leetcode-ppd-0.2.0
   git add apps/api-leetcode/ppd.json
   git commit -m "deploy(api-leetcode/ppd): → 0.2.0"
   git push -u origin HEAD
   gh pr create --base master
   ```

3. Get the PR approved and merge it. The merge starts **Deploy to Railway**.
4. If GitHub asks for approval of the `ppd` environment, approve it (see [7. Who approves prod](#7-who-approves-prod)).
5. Watch the run in the Actions tab. It waits for Railway (up to 10 minutes) and then checks the `healthUrl`.
6. Check it yourself: [Verify a deployment](#verify-a-deployment).

### Promote to `prod`

Only `ppd → prod` is allowed. Do not promote until `ppd` is verified.

1. Check that `ppd` and `prod` do not already have the same image. The workflow does not check this, and it would open a PR that redeploys the same image:

   ```bash
   jq -r '.image' apps/api-leetcode/ppd.json apps/api-leetcode/prod.json
   ```

2. Actions → **Promote Between Environments** → Run workflow. Choose `app`, keep `from_environment=ppd` and `to_environment=prod`.

   Or from the terminal:

   ```bash
   gh workflow run promote.yml -f app=api-leetcode -f from_environment=ppd -f to_environment=prod
   ```

3. The workflow opens a PR that updates `prod.json`. Review it, get an approval and merge it. The merge deploys to `prod`.
4. Approve the `prod` environment if GitHub asks, and watch the run.
5. [Verify the deployment](#verify-a-deployment).

### Deploy again without changing anything

Actions → **Deploy to Railway** → Run workflow → choose `app` and `environment`. It deploys the image that the JSON file has right now.

```bash
gh workflow run deploy.yml -f app=api-leetcode -f environment=ppd
```

### Verify a deployment

A green run is a good sign, but check the app yourself:

1. Run the [health check](#health-check) for the app and environment.
2. In Railway: project `leetcode` → the environment → the service → **Deployments**. The newest deployment must be active (not building, not failed) and must use the tag you expect.
3. Open the SPA, or call a known API endpoint, and confirm the new version works.

### What the deploy run does when something fails

`scripts/deploy-railway.sh` sends the new image to Railway, waits for the deployment (default timeout: 600 seconds) and then checks the `healthUrl`.

- If the deployment fails or crashes, times out, or the health check fails **in `prod`**, the script tries an **auto-rollback**: it sets the previous image in Railway and redeploys. Look for `Auto-Rollback` in the run summary.
- The auto-rollback changes **Railway only**. `prod.json` on `master` still shows the new, bad image. Fix it with the steps in [2. How to roll back](#2-how-to-roll-back), so Git and Railway agree again.
- If Railway cancels or replaces the deployment (`REMOVED` or `SKIPPED`), there is no auto-rollback. Check Railway by hand.
- In `ppd` there is no auto-rollback. Fix forward or roll back by hand.

---

## 2. How to roll back

Use this when a deployed version is wrong and you want the previous one back. It takes a few minutes.

### Step 1: find the tag to go back to

```bash
git pull origin master
for s in $(git log --format=%h -n 10 -- apps/api-leetcode/prod.json); do
  echo "$s $(git show "${s}:apps/api-leetcode/prod.json" | jq -r '.image')"
done
```

The braces in `"${s}:..."` matter: in zsh (the default shell on macOS), `$s:apps/...` is read as a modifier of `$s` and every line fails.

Pick the last image that worked. Use the **image**, not "the previous commit": commits that only update deploy metadata also touch the file. The tag is the part after the `:` (for `ditmar/api-leetcode:0.1.0` it is `0.1.0`).

### Step 2: run the rollback

Actions → **Rollback Environment** → Run workflow:

| Input         | Value                                          |
| ------------- | ---------------------------------------------- |
| `app`         | `api-leetcode` or `leetcode-spa`               |
| `environment` | `ppd` or `prod`                                |
| `strategy`    | `manual-tag`                                   |
| `target_tag`  | The tag from step 1, for example `0.1.0`       |
| `reason`      | One clear sentence. It is saved in the commit. |

Or from the terminal:

```bash
gh workflow run rollback.yml \
  -f app=api-leetcode -f environment=prod \
  -f strategy=manual-tag -f target_tag=0.1.0 \
  -f reason="Login returns 500 after 0.2.0"
gh run watch
```

Approve the environment if GitHub asks. Prefer `manual-tag`, because you choose the exact tag. The `git-history` strategy looks in the history of the file and picks the newest image that is **different** from the one running now, in the same Docker repository. It skips an image that an earlier rollback already went away from (`scripts/find-previous-image.sh`). It can still pick a version that was never healthy, so read the **Show rollback plan** step before you trust it.

The workflow checks that the image exists, updates the JSON, asks Railway to deploy and **commits straight to `master`** with `[skip ci]`.

### Step 3: verify

Run the [verification steps](#verify-a-deployment). Then write an incident note ([9. Incident template](#9-incident-template)).

### If the workflow does not work

Roll back through a PR. This is slower, but it only needs git and `jq`. Change **only** the `image` field, with the image from step 1:

```bash
git checkout -b rollback/api-leetcode-prod-to-0.1.0
f=apps/api-leetcode/prod.json
jq --arg img ditmar/api-leetcode:0.1.0 '.image = $img' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
git diff --stat   # only one line should change
git commit -am "rollback(api-leetcode/prod): → 0.1.0 — reason"
git push -u origin HEAD
gh pr create --base master
```

Do not restore the whole old file with `git checkout <sha> -- <file>`. Old versions of the file can miss fields that were added later (for example `healthUrl`). Then the PR check `check-config-changes.sh` fails, because only `image`, `imageDigest`, `notes`, `deployedAt`, `deployedBy` and `commitSha` may change, and `deploy-railway.sh` stops.

Get it approved and merged. The merge deploys the old image.

### If the push to `master` fails after the deploy

Railway already runs the rollback image, but `master` still shows the old one. Open a PR that sets the JSON `image` to the rollback tag.

---

## 3. How to read logs in Railway

1. Open the Railway Dashboard and choose the project `leetcode`.
2. Choose the environment (`ppd` or `prod`) at the top.
3. Click the service (`api-leetcode` or `leetcode-spa`).
4. Open **Deployments** and click the deployment you want. The newest one is at the top.
5. Read the **Build Logs** if the deployment never started, or the **Deploy Logs** if it started and then failed or crashed.

What to look for:

- The first error, not the last one. Later errors are often the result of the first.
- The time of the first error. Compare it with the time of the deploy.
- Words like `ECONNREFUSED`, `password authentication failed`, `Missing environment variable` or `Cannot find module`.

Also read the GitHub run: Actions → the failed run → the failed step. `scripts/deploy-railway.sh` prints the Railway deployment id and status, and the run summary shows the health check result.

Railway menus and button names can change. If a step above does not match what you see, follow the closest option and update this section.

---

## 4. How to rotate a secret

Secrets live in two places. They never go in this repo.

### App variables (for example `JWT_SECRET`, `DATABASE_URL`)

These live in Railway. The list of names is in `apps/<app>/variables.example.env`.

1. Railway → project `leetcode` → the environment → the service → **Variables**.
2. Change the value. Each environment has its own variables, so do `ppd` first and `prod` after.
3. Apply or deploy the change if Railway asks you to.
4. Verify with the [health check](#health-check) and a real request.

You do not need to change this repo.

Rotating `JWT_SECRET` makes tokens signed with the old value invalid, so users must sign in again. Do it when traffic is low.

### GitHub secrets

| Secret                               | Where it is set                                        | How to rotate                                                                                                                             |
| ------------------------------------ | ------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------- |
| `RAILWAY_API_TOKEN`                  | Repo Settings → Secrets and variables → Actions        | Create a new token in Railway (Account Settings → Tokens), update the secret, then delete the old token in Railway.                       |
| `CD_APP_ID` / `CD_APP_PRIVATE_KEY`   | Environment secrets of `ppd` **and** `prod` in Settings | Generate a new private key in the GitHub App settings, update `CD_APP_PRIVATE_KEY` in **both** environments, then delete the old key.     |

After you rotate a GitHub secret, test it on `ppd`: run **Deploy to Railway** manually for `ppd` and check that the run is green.

If a secret leaked, rotate it first and investigate after. Then open an incident note ([9. Incident template](#9-incident-template)).

---

## 5. What to do if a migration fails

Use this procedure when the API Railway Pre-Deploy migration fails. A failed pre-deploy prevents the new deployment from proceeding. Railway does not automatically retry the command. Do not promote the release or repeatedly rerun it without understanding the failure.

### Until API-018 is done
Right now migrations still run when the API boots, so a broken one can put the service in a restart loop with no separate hook output.
- Pause the rollout and hold prod.
- Inspect container logs instead of retrying blindly.
- Roll back the container tag only when the prior build still matches the current schema.

### First response

1. Stop the release. Do not promote the image to `prod`.
2. Check the API service in Railway `ppd`: confirm the current deployment and `/health` endpoint are healthy. If the existing deployment is unavailable, treat this as an incident and contact the on-call maintainer immediately.
3. Read the failed deployment's Pre-Deploy logs. Record the migration name, error, deployment, environment, and time. Do not paste database credentials or secrets into an issue or chat.
4. Notify the API and database owners. Do not manually edit Prisma migration history or restore a database as a first response.

### Recovery

- **Configuration or connectivity error:** verify the service environment, database connectivity, and that the image contains the expected Prisma CLI and migrations. Correct the configuration through review, then retry in `ppd`.
- **Migration SQL or schema error:** inspect the actual database state and migration history with the API/database owner. Determine whether any DDL or data changes were applied before deciding on a recovery. Prefer a reviewed forward-fix that remains compatible with the current API; do not assume the failed migration made no changes.
- **The current API is unhealthy or data recovery is needed:** escalate to the incident lead and database owner. Use the approved backup/restore procedure in [the migration policy](database-migrations.md#backups-and-restore). A restore needs explicit approval because it can lose writes after the backup point.

Once corrected, rerun the migration in `ppd`, confirm the existing or new API is healthy, and complete smoke tests before promoting. Record the cause, impact, timeline, fix, and follow-up actions in the incident record.

### Escalation

Contact the API owner for Prisma/schema issues, the database owner for database or backup issues, and the production approver for release decisions. Keep production blocked until `ppd` is healthy and the migration is understood.

### Operational verification pending

This procedure has not yet been exercised in a controlled `ppd` failure test. Verify that a failed pre-deploy leaves the currently running API available before relying on that acceptance criterion.

---

## 6. What to do if the database is down

This repo does not say where the database runs. The API reads it from the variable `DATABASE_URL`. **TODO (team):** write the database provider and where its status page is.

1. Confirm the problem: run the [health check](#health-check) for the API and read the API deploy logs. Connection errors to the database confirm it.
2. Check if the database is the problem, not the API. If the database is a Railway service in the project `leetcode`, open it in the same environment and read its deployments and logs. If it is outside Railway, check the status page of the provider.
3. Check that `DATABASE_URL` did not change (Railway → service → Variables). A wrong or rotated value gives the same symptoms as a database that is down.
4. Do not redeploy or roll back the API as a first step. A new API version does not bring the database back.
5. Restart or restore the database following the provider's instructions. Ask for help if you do not know how ([8. Who to call](#8-who-to-call)).
6. When the database is back, run the [health check](#health-check) again. If the API stays unhealthy, restart it with **Deploy to Railway** (see [1. How to deploy](#1-how-to-deploy)).
7. Write an incident note.

---

## 7. Who approves prod

Three checks stand between a change and `prod`:

1. **A reviewed PR.** [CONTRIBUTING.md](../CONTRIBUTING.md) says a change to `master` needs a Pull Request with at least one approval, and that `master` must be protected with a ruleset. Treat this as a team rule: nobody merges their own PR without an approval. The ruleset lives in the GitHub settings, not in a file of this repo, so this runbook cannot tell if it is on. **TODO (team):** ask the maintainer to confirm the current rules for `master` (Settings → Rules) and write here what is really enforced.
2. **The environment approval.** The jobs run in the GitHub Environments `ppd` and `prod`. If an environment has required reviewers, one of them must approve each run, including rollbacks. The list is in Settings → Environments → `prod`. This repo does not store that list. **TODO (team):** write who the required reviewers are for `ppd` and `prod`, or that there are none.
3. **Your own check** after the deploy ([Verify a deployment](#verify-a-deployment)).

In an emergency, a rollback also runs inside the environment. If the environment has required reviewers, one of them must approve it, so make sure a reviewer is reachable before you start.

---

## 8. Who to call

| Role                              | Who                     | How to reach them      |
| --------------------------------- | ----------------------- | ---------------------- |
| Repository owner and maintainer   | Ditmar (`@Ditmar`)      | Mention `@Ditmar` in the issue or the PR |
| First responder (on call)         | **TODO (team)**         | **TODO (team)**        |
| Railway account admin             | **TODO (team)**         | **TODO (team)**        |
| Database owner                    | **TODO (team)**         | **TODO (team)**        |

Rules:

- This repository is public. Do not write phone numbers or personal emails here. Use GitHub handles, or point to a private channel.
- Do not stay alone with a `prod` problem for more than 15 minutes. Ask for help.
- Write down in the incident note who you called and at what time.
- Never post secrets, tokens or passwords in an issue, a PR or a chat. Send them in private, or rotate them.

---

## 9. Incident template

Copy this into a new issue (or a file) for every incident, even a small one. Fill in the timeline while it happens, not after.

```markdown
# Incident: <short title>

- **Date:**
- **Environment:** ppd / prod
- **App:** api-leetcode / leetcode-spa
- **Severity:** low / medium / high
- **Written by:**

## What happened

One or two sentences. What did people see?

## Impact

Who was affected, and for how long? What did not work?

## Timeline (UTC)

| Time  | Event                                  |
| ----- | -------------------------------------- |
| HH:MM | First sign of the problem              |
| HH:MM | Problem detected (how?)                |
| HH:MM | First action                           |
| HH:MM | Service back to normal                 |

## Cause

What was the real cause? Use facts from the logs, not guesses.

## Fix

What did you do to stop the problem (rollback, config change, restart)?

## Next steps

| Action | Owner | Due date |
| ------ | ----- | -------- |
|        |       |          |
```

Keep the tone factual. The goal is to learn, not to blame.

---

## 10. Game day

A game day tests this runbook with a real, safe failure. The goal: a person who did not write the runbook solves the scenario in **less than 30 minutes using only this document**.

Suggested scenario (safe, because it only touches `ppd`):

1. The teacher chooses a tag of an image that exists on Docker Hub and asks you to deploy it to `ppd`.
2. The teacher says "this version is broken". Roll `ppd` back to the previous tag using [2. How to roll back](#2-how-to-roll-back).
3. Find the deployment in Railway and read its logs ([3. How to read logs in Railway](#3-how-to-read-logs-in-railway)).
4. Fill in the [incident template](#9-incident-template).

After the game day, fix every step that was unclear and fill in this table:

| Date | App / environment | Time taken | Steps that were unclear | Fixes made |
| ---- | ----------------- | ---------- | ----------------------- | ---------- |
| —    | —                 | —          | Game day not done yet.  | —          |
