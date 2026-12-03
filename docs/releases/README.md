# Release preparation

This guide defines the release gates for the SPA, API, and CD repositories. It
does not authorize a deployment, rollback, image publication, or Git tag.

## Versioning policy

The SPA and API are independently versioned deployables. Use Semantic Versioning
2.0.0 for each component:

- **MAJOR** for incompatible public API, behavior, or data-contract changes.
- **MINOR** for backward-compatible functionality.
- **PATCH** for backward-compatible fixes.

For each application release, the following values must identify the same
artifact:

- `package.json`: `X.Y.Z`
- application Git tag: `vX.Y.Z`
- Docker image tag: `X.Y.Z` (without the `v` prefix)
- CD `image` field: the same repository and `X.Y.Z` Docker tag

The API already uses `release-it`. Before an authorized release, run
`npm run release -- --dry-run` on the intended clean integration branch and
confirm the proposed version. Do not run a real release as part of this
checklist preparation.

The CD repository has no application `package.json`; its own Git tag versions
CD changes, not either application's Docker image. A coordinated product
release may contain different SPA and API versions. Do not force their
component versions to match merely to create a shared release number.

The X-010 request for `v1.0.0` tags in all three repositories needs an explicit
maintainer decision: it is not clear whether this is a shared product milestone
or a component version. Until that is decided and the release gates below pass,
do not create or move tags.

Use prerelease versions such as `X.Y.Z-rc.N` only for pre-production
validation. Production must use a stable SemVer version and a verified image.

## Release checklist

Leave each item unchecked until its evidence is recorded. A green workflow or
an issue status alone is not evidence that a deployment, migration, smoke test,
or rollback succeeded.

| Requirement                                                                                 | Status | Evidence required                                                                                                                                          |
| ------------------------------------------------------------------------------------------- | ------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| All P0 tickets for the release are complete.                                                | [ ]    | Link to the release-cutoff issue/project query showing each P0 ticket closed, or documented acceptance of its remaining risk.                              |
| All P1 tickets for the release are complete.                                                | [ ]    | Link to the release-cutoff issue/project query showing each P1 ticket closed, or documented acceptance of its remaining risk. Include the security review. |
| CI is green for the exact release commits in SPA, API, and CD.                              | [ ]    | Workflow run URLs and commit SHAs for every required check.                                                                                                |
| Database migrations have been tested against an approved, isolated copy of production data. | [ ]    | Sanitization/approval record, migration command and version, run output, and verification results. Do not attach production data or secrets.               |
| Smoke tests passed in PPD for the exact release candidate.                                  | [ ]    | Smoke-test run URL/report, target image tag and digest, and PPD deployment/config commit.                                                                  |
| A rollback drill completed successfully in PPD.                                             | [ ]    | Rollback workflow run URL, before/after image and digest, resulting config commit, service health evidence, and smoke-test results after rollback.         |
| Component versions, Git tags, Docker tags, and CD image references are consistent.          | [ ]    | Package versions, tag commit SHAs, Docker Hub tag/digest details, and CD config commit. Verify application `commitSha` against the application repository. |
| Release notes were published and the release was approved.                                  | [ ]    | Published release-notes URL and recorded maintainer approval.                                                                                              |

### Initial X-010 assessment

This snapshot is informational and must be rechecked at release time:

- X-010 [#375](https://github.com/Ditmar/leetcode-spa/issues/375) is open.
- X-009 [#374](https://github.com/Ditmar/leetcode-spa/issues/374) is open.
- CD-013 [#34](https://github.com/Ditmar/leetcode-cd/issues/34) is open; its
  [PR #59](https://github.com/Ditmar/leetcode-cd/pull/59) is also open.
- CD-014 [#35](https://github.com/Ditmar/leetcode-cd/issues/35) is open.
- The API deployment JSON still contains `commitSha: "pending"`.
- The SPA deployment JSON's `commitSha` values (`c2adcc6` and `e950268`) exist
  in the CD repository but were not found in the SPA repository, so they do not
  currently prove which SPA commits are running.
- At the time of review, the API release is `0.1.0` and the SPA release is
  `0.13.0`; these are independent component versions, not a shared `1.0.0`.
- No `v1.0.0` tag was found in the three repositories, and no `v1.0.0` release
  notes have been published.
- No PPD rollback drill was run for X-010.

The checklist remains pending until evidence is attached. In particular,
CD-013's image/application metadata and CD-014's PPD smoke-test gate must be
resolved or have an explicit, recorded risk acceptance before relying on them.

## PPD rollback drill plan

The rollback workflow changes the PPD deployment and commits its state directly
to CD `master`. A successful workflow run alone does not prove that the service
recovered. Do not run this drill without explicit approval from the PPD owner
and a scheduled window.

1. Agree on the application, PPD window, test image, known-good rollback image,
   expected impact, and rollback operator. Do not use production or an
   unverified/nonexistent image tag.
2. Confirm the known-good image exists and is the intended recovery target.
   Record the current PPD image, deployment status, application commit, and
   image digest where available. Confirm that the drill needs no destructive
   migration or production data.
3. Use a reviewed change to deploy the approved test candidate to PPD. In CD,
   changing `apps/<app>/ppd.json` and merging to `master` triggers deployment;
   this is a real deployment, not a dry run.
4. Record the deployment workflow and Railway result. Confirm the candidate
   exhibits the pre-agreed failure signal without affecting production.
5. In GitHub Actions, dispatch
   [Rollback Environment](../../.github/workflows/rollback.yml) from the CD
   `master` branch with `environment=ppd`, the selected app, and a concise
   audit reason. Prefer `manual-tag` only after verifying the exact known-good
   SemVer tag; provide it as `target_tag`. The `git-history` strategy must not
   be used unless its selected image has been inspected and confirmed to differ
   from the current image.
6. Verify that the rollback workflow completed, the PPD config records the
   restored image, and Railway is actually serving that image. Check the
   service health endpoint and run the approved smoke tests against PPD.
7. Save the workflow URLs, before/after image references and digests, config
   commit, timestamps, operator, health result, and post-rollback smoke-test
   result in the release evidence. Mark the checklist item only after all
   checks pass.

If any verification fails, keep the release blocked and coordinate with the
PPD owner. Do not promote to production as part of this drill.
