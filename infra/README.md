# Execution Infrastructure

## Overview

CD-018 introduces the infrastructure required to execute user-submitted code through Piston, RabbitMQ, and a dedicated execution worker.

## Planned Architecture

- **API:** Railway service that publishes execution jobs.
- **RabbitMQ:** Railway service providing durable message queuing.
- **Worker:** Railway service that consumes execution jobs.
- **Piston:** Self-hosted execution engine running on a dedicated virtual machine.

The API, RabbitMQ, and Worker must operate within the same Railway project and environment to use private networking.

Piston must remain isolated from the public internet.

## Environments

The deployment environments are `ppd` and `prod`.

Each environment must have separate RabbitMQ configuration and worker deployment settings.

Production deployments must follow the existing promotion workflow.

## RabbitMQ

RabbitMQ is planned to run as a persistent Railway service.

Requirements:

- Private AMQP connectivity.
- Strong credentials stored in Railway.
- Persistent storage.
- Restricted management access.
- Durable queues and persistent messages, coordinated with API-043.
- Monitoring of queue depth and worker activity.

The Docker Compose configuration in `infra/rabbitmq/` provides an alternative self-hosted deployment configuration.

## Execution Worker

The Worker will use the API Docker image with the dedicated start command:

`node dist/submissions/worker/main.js`

The executable and queue integration depend on API-043.

Worker deployments must use the same image version as the corresponding API deployment.

Worker health monitoring must be implemented before production deployment.

## Piston

Piston will run on a dedicated Linux VM using the configuration under `infra/piston/`.

The initial supported languages are JavaScript and Python.

The Piston execution port must not be publicly accessible.

Connectivity between Railway and the VM requires an authenticated, restricted communication channel.

## Security

- Never commit production credentials.
- Never expose RabbitMQ management publicly.
- Never expose the Piston execution API directly.
- Keep execution infrastructure separate from sensitive application services.
- Apply resource limits to code execution.
- Verify firewall and network isolation before deployment.

## Deployment Status

The infrastructure configuration is under development.

No production deployment is authorized by this document.

The following remain pending:

- VM provider and cost approval.
- Approved Docker image digests.
- Docker Compose validation.
- RabbitMQ Railway service provisioning.
- Worker implementation from API-043.
- Worker health checks and queue alerts.
- Secure Railway-to-Piston connectivity.
- End-to-end execution and abuse tests.

## Worker Deployment Requirements

The execution worker is planned as a persistent Railway service.

### Container Image

The worker must use the exact same Docker image version
as the API service in the corresponding environment.

### Start Command

The intended worker start command is:

`node dist/submissions/worker/main.js`

This command must not be enabled until API-043 provides
the compiled entry point in the production Docker image.

### Runtime Configuration

The worker requires:

- RabbitMQ connectivity through Railway private networking.
- Secure connectivity to the external Piston VM.
- Explicit execution concurrency and resource limits.
- Persistent queue processing and message acknowledgements.

### Health Monitoring

The current deployment workflow requires an HTTP health URL.

A background worker does not automatically expose an HTTP
endpoint. Before deploying, the team must implement a
compatible health mechanism or extend the deployment
verification strategy for background workers.

A successful Railway deployment alone does not prove
that the worker is consuming jobs.

### Deployment Status

Worker provisioning and deployment remain blocked by
API-043 and the required Railway service configuration.

No placeholder Railway IDs or fake health URLs may be
used in deployment configuration files.

## Integration Dependencies

### API-043 — Pull Request #175

Status: Open, changes requested.

The worker implementation currently uses:
- `node dist/submissions/worker/main.js`
- `CODE_EXECUTION_WORKER_ENABLED`
- `RABBITMQ_URL`
- `SUBMISSION_QUEUE_NAME`
- `SUBMISSION_WORKER_CONCURRENCY`

The final worker image, health monitoring strategy,
and deployment behavior must be verified after approval.

API-043 also depends on API-031.

### X-004 — Pull Request #423

Status: Open, awaiting repository and workflow corrections.

The selection of self-hosted Piston is documented,
but the decision has not yet been integrated.

### Deployment Gate

Do not deploy CD-018 to production until:
- The upstream implementation is approved and merged.
- The worker image and entry point are verified.
- Worker health monitoring is implemented.
- Secure connectivity to Piston is demonstrated.
- The required end-to-end tests have passed.

## Security Review — CD-018

### Piston Isolation

Piston requires privileged container execution according
to its official deployment configuration.

For this reason:

- Piston must run on a dedicated VM.
- The VM must not contain the API, database or RabbitMQ.
- Port 2000 must not be publicly exposed.
- Access from the Railway worker must use a restricted,
  authenticated communication channel.
- Docker, Linux kernel and Piston must receive
  controlled security updates.
- Resource limits and execution isolation must be
  verified through real tests before deployment.

### RabbitMQ Security

- Keep AMQP and management ports private.
- Store real credentials only in the deployment platform.
- Configure persistent storage in Railway.
- Separate ppd and production credentials and data.
- Monitor queue depth, connection health and failures.
- Verify durable messaging with API-043.

### Outstanding Security Gates

- Approve the immutable Piston image digest.
- Validate isolation on a dedicated VM.
- Confirm the secure Railway-to-Piston connection.
- Perform abuse and resource-exhaustion tests.
- Verify backups and recovery procedures.
- Obtain authorization before provisioning or deployment.

## Operations and Recovery

See [RUNBOOK.md](./RUNBOOK.md) for incident diagnosis,
service recovery, monitoring and backup requirements.

## Execution Feature Flags

Code execution remains disabled until deployment validation
and upstream integration are completed.

API service:
- CODE_EXECUTION_QUEUE_ENABLED=false

Worker service:
- CODE_EXECUTION_WORKER_ENABLED=false
- SUBMISSION_QUEUE_NAME=leetcode.submissions.v1
- SUBMISSION_WORKER_CONCURRENCY=2

Both feature flags must be enabled explicitly in their
respective Railway services after authorization.

These variable names reflect the current API-043 branch
and must be reconfirmed after its merge.
