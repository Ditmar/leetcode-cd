# Execution Infrastructure Runbook

## 1. Scope

This runbook covers the planned CD-018 infrastructure:

- API LeetCode on Railway
- RabbitMQ on Railway
- Submission Worker on Railway
- Piston on a dedicated Linux VM

Environments: ppd and prod.

This document describes proposed operational procedures.
Production recovery actions require authorization.

## 2. General Incident Procedure

Before changing infrastructure:

1. Identify the affected environment.
2. Record the incident start time.
3. Review recent deployment changes.
4. Collect relevant logs and metrics.
5. Determine whether the failure is isolated or widespread.
6. Avoid destructive operations.
7. Escalate if the cause is unknown.

Do not restart all services simultaneously.

## 3. Piston Unavailable

### Symptoms

- Worker logs report Piston connection failures.
- Execution requests fail or remain pending.
- The runtimes endpoint is unavailable.

### Diagnosis

Connect to the authorized Piston VM.

From the directory containing the Piston configuration:

docker compose --env-file .env -f docker-compose.yml ps

docker compose --env-file .env -f docker-compose.yml logs --tail=100 piston

curl --fail --silent --show-error \
  http://127.0.0.1:2000/api/v2/runtimes

### Recovery

1. Verify VM availability, CPU, memory and disk usage.
2. Inspect container logs.
3. Confirm the required language runtimes are installed.
4. Verify the secure Worker-to-Piston connection.
5. If necessary, request authorization to restart Piston.
6. Perform a controlled execution test after recovery.

Never expose port 2000 publicly to troubleshoot connectivity.

## 4. RabbitMQ Unavailable

### Symptoms

- Worker cannot connect to RabbitMQ.
- Messages stop being consumed.
- Queue depth increases unexpectedly.

### Diagnosis

In Railway:

1. Select the correct environment.
2. Open the RabbitMQ service.
3. Review deployment status and logs.
4. Check CPU, memory, storage and restart history.
5. Verify persistent volume availability.
6. Inspect queue and consumer metrics through an authorized
   management or monitoring interface.

Important queue metrics:

- messages_ready
- messages_unacknowledged
- consumers
- publish and delivery rates
- dead-lettered messages

### Recovery

1. Confirm credentials and private networking.
2. Verify the broker is running.
3. Check for resource exhaustion or storage problems.
4. Investigate whether the Worker is disconnected.
5. Escalate before restarting or restoring the broker.
6. Verify queue processing after recovery.

Never purge queues, delete volumes or recreate the broker
as a first recovery action.

## 5. Worker Unavailable

### Symptoms

- The Worker process exits or repeatedly restarts.
- RabbitMQ has pending messages without progress.
- Submissions remain pending.

### Diagnosis

In Railway:

1. Open the Worker service in the correct environment.
2. Review recent deployments and process logs.
3. Confirm the configured start command.
4. Check required environment variables.
5. Verify access to PostgreSQL, RabbitMQ and Piston.
6. Examine queue consumption and job completion.

Expected Worker start command from the current
API-043 development branch:

node dist/submissions/worker/main.js

This command is provisional until the upstream
implementation and production image are approved.

### Recovery

1. Identify the failing dependency.
2. Verify the deployed image contains the Worker entry point.
3. Confirm that Worker activation is enabled.
4. Inspect the broker reconnect behavior.
5. Check database job leases and pending work.
6. Restart only after reviewing the effect on active jobs.
7. Verify that submissions resume processing correctly.

Do not manually modify submission states or replay
messages without an approved recovery procedure.

## 6. Data Durability

RabbitMQ persistent storage alone does not guarantee
end-to-end job durability.

The complete workflow must verify:

- Durable queue configuration.
- Persistent message publication.
- Publisher confirmations.
- Consumer acknowledgements.
- Database outbox recovery.
- Idempotent job processing.
- Recovery of jobs interrupted by Worker failure.

These behaviors depend on API-031 and API-043.

## 7. Monitoring

Monitor:

- Worker process availability.
- Worker processing progress.
- RabbitMQ consumer count.
- Ready and unacknowledged messages.
- Dead-letter queue growth.
- Piston availability and execution failures.
- CPU, memory and disk usage.
- Submission failure rate.

Alert thresholds must be established after
observing real workload behavior.

Do not consider a running process equivalent
to a healthy execution pipeline.

## 8. Backups and Recovery

RabbitMQ must have persistent storage configured.

Before production use:

1. Define a backup policy for the Railway volume.
2. Document backup retention and access.
3. Test a restore in an isolated environment.
4. Verify queue and application consistency.
5. Confirm database recovery and replay behavior.

Do not restore production data directly over
a running broker without an approved procedure.

## 9. Incident Closure

An incident can be closed when:

- The affected services are reachable.
- The Worker is successfully processing jobs.
- Pending messages are progressing.
- No unexplained loss or duplication is observed.
- A controlled end-to-end execution test succeeds.
- The cause and corrective action are documented.

## 10. Pending Deployment Requirements

- Approval and merge of upstream dependencies.
- Approved container image versions and digests.
- Dedicated Piston VM.
- Secure Railway-to-Piston communication.
- Verified Worker process startup and health strategy.
- RabbitMQ monitoring and alerts.
- Backup and recovery tests.
- Resource exhaustion and abuse tests.
- Infrastructure cost approval.
