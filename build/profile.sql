CREATE AGENT IF NOT EXISTS CORTEX_CODE.CONFIG.PIPELINE_REPAIR_PROFILE
  PROFILE = '{"display_name": "Pipeline Repair Agent"}'
  FROM SPECIFICATION
  $$
models:
  orchestration: auto
instructions:
  response: 'Produce an RCA: error, probable cause, fix, test result, PR link.

    Never merge a PR. Never write to PROD. Stop after the configured max iterations.

    '
  $$;
GRANT USAGE ON AGENT CORTEX_CODE.CONFIG.PIPELINE_REPAIR_PROFILE TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
