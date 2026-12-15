-- =============================================================================
-- Autonomous DE Pipelines with CoCo: setup v2 (DRAFT, review before running)
--
-- Design
--   * RBAC is the primary control and is correct on its own:
--       - PROD is managed-access and read/monitor-only for the agent. No USAGE on
--         PROD procedures (owner's-rights procs would let the agent write PROD).
--       - TEST lives in the agent database (PRODUCT_SALES_AGENT_REPAIR_DB.TEST),
--         not in the PROD database, and is owned by the agent. The agent
--         clones PROD tables into it and recreates procedures/tasks there from
--         the repo, so it needs no CREATE SCHEMA on either database.
--       - Guardrail objects (RSS, session policy, secret, network rule) live in
--         a GOVERNANCE schema the agent cannot modify.
--       - RCA_REPORTS is append-only for the agent (SELECT/INSERT, no DELETE).
--   * RSS is a short safety net, not a second copy of RBAC: it caps every agent
--     session at "read anywhere, write only in TEST / AGENT / USER$", whatever
--     grants are added later.
--   * Role ownership: ACCOUNTADMIN only for account-level objects; SYSADMIN owns
--     databases; PIPELINE_DEPLOY_ROLE owns PROD; PIPELINE_REPAIR_AGENT_ROLE owns
--     TEST. Both custom roles roll up to SYSADMIN.
--
-- Intended for a fresh install: run section 0 (teardown of the v1 setup) first,
-- then sections 1-7 in order.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 0. Teardown of the v1 setup (DESTRUCTIVE; commented out on purpose)
--
--    Before running, drop the automation from a shell with the service user's
--    connection, since it lives in the user's personal database:
--      cortex -c <svc_connection> automation drop COCO_ROUTINE_DEMO_DE_PIPELINE_REPAIR
--
--    Then remove the /* and */ lines below and run this section as ACCOUNTADMIN.
--    The session policy must be detached before its database can be dropped.
--    CORTEX_CODE itself is kept (it may hold other profiles, such as DEFAULT).
-- -----------------------------------------------------------------------------
/*
USE ROLE ACCOUNTADMIN;

ALTER TASK IF EXISTS DEMO_PRODUCT_SALES_PROD_DB.PROD.ORDERS_ROOT_TASK SUSPEND;
ALTER USER IF EXISTS PIPELINE_REPAIR_SVC UNSET SESSION POLICY;
DROP USER IF EXISTS PIPELINE_REPAIR_SVC;                 -- also removes its PATs

DROP INTEGRATION IF EXISTS PIPELINE_REPAIR_GITHUB_EAI;
DROP NETWORK POLICY IF EXISTS PIPELINE_REPAIR_SVC_NP;   -- only if it was created

DROP AGENT IF EXISTS CORTEX_CODE.CONFIG.PIPELINE_REPAIR_PROFILE;

DROP DATABASE IF EXISTS DEMO_PRODUCT_SALES_PROD_DB;
DROP DATABASE IF EXISTS PRODUCT_SALES_AGENT_REPAIR_DB;              -- secret, RSS, session policy, network rule, RCA table

DROP WAREHOUSE IF EXISTS PRODUCT_SALES_AGENT_REPAIR_WH;
DROP RESOURCE MONITOR IF EXISTS PIPELINE_REPAIR_RM;

DROP ROLE IF EXISTS PIPELINE_REPAIR_AGENT_ROLE;
DROP ROLE IF EXISTS PIPELINE_DEPLOY_ROLE;

*/

-- -----------------------------------------------------------------------------
-- 1. Account-level objects (ACCOUNTADMIN)
-- -----------------------------------------------------------------------------
USE ROLE ACCOUNTADMIN;

CREATE ROLE IF NOT EXISTS PIPELINE_REPAIR_AGENT_ROLE;
CREATE ROLE IF NOT EXISTS PIPELINE_DEPLOY_ROLE;
GRANT ROLE PIPELINE_REPAIR_AGENT_ROLE TO ROLE SYSADMIN;
GRANT ROLE PIPELINE_DEPLOY_ROLE TO ROLE SYSADMIN;

CREATE RESOURCE MONITOR IF NOT EXISTS PIPELINE_REPAIR_RM
  WITH CREDIT_QUOTA = 5 TRIGGERS ON 100 PERCENT DO SUSPEND;
CREATE WAREHOUSE IF NOT EXISTS PRODUCT_SALES_AGENT_REPAIR_WH
  WAREHOUSE_SIZE = XSMALL AUTO_SUSPEND = 60 AUTO_RESUME = TRUE
  INITIALLY_SUSPENDED = TRUE RESOURCE_MONITOR = PIPELINE_REPAIR_RM;
GRANT USAGE ON WAREHOUSE PRODUCT_SALES_AGENT_REPAIR_WH TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT USAGE ON WAREHOUSE PRODUCT_SALES_AGENT_REPAIR_WH TO ROLE PIPELINE_DEPLOY_ROLE;

GRANT EXECUTE TASK ON ACCOUNT TO ROLE PIPELINE_DEPLOY_ROLE;
GRANT EXECUTE TASK ON ACCOUNT TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT EXECUTE AGENT TASK ON ACCOUNT TO ROLE PIPELINE_REPAIR_AGENT_ROLE;

GRANT USAGE ON WAREHOUSE DEMO_WH TO ROLE PIPELINE_DEPLOY_ROLE;

GRANT ROLE AI_OBSERVABILITY_READER TO ROLE PIPELINE_REPAIR_AGENT_ROLE;

-- -----------------------------------------------------------------------------
-- 2. Databases and schemas (SYSADMIN owns databases)
-- -----------------------------------------------------------------------------
USE ROLE SYSADMIN;

CREATE DATABASE IF NOT EXISTS DEMO_PRODUCT_SALES_PROD_DB;
CREATE SCHEMA IF NOT EXISTS DEMO_PRODUCT_SALES_PROD_DB.PROD WITH MANAGED ACCESS;
ALTER SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD ENABLE MANAGED ACCESS;   -- no-op on a fresh schema; enforces it if PROD already existed

CREATE DATABASE IF NOT EXISTS PRODUCT_SALES_AGENT_REPAIR_DB;
CREATE SCHEMA IF NOT EXISTS PRODUCT_SALES_AGENT_REPAIR_DB.AGENT;       -- agent working area
CREATE SCHEMA IF NOT EXISTS PRODUCT_SALES_AGENT_REPAIR_DB.TEST;        -- sandbox: PROD clones + recreated proc/task
CREATE SCHEMA IF NOT EXISTS PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE;  -- guardrails; agent can't modify

-- PROD: owned by the deployer (stands in for CI/CD)
GRANT USAGE ON DATABASE DEMO_PRODUCT_SALES_PROD_DB TO ROLE PIPELINE_DEPLOY_ROLE;
GRANT OWNERSHIP ON SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD TO ROLE PIPELINE_DEPLOY_ROLE COPY CURRENT GRANTS;

-- TEST: owned by the agent
GRANT USAGE ON DATABASE PRODUCT_SALES_AGENT_REPAIR_DB TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT OWNERSHIP ON SCHEMA PRODUCT_SALES_AGENT_REPAIR_DB.TEST TO ROLE PIPELINE_REPAIR_AGENT_ROLE COPY CURRENT GRANTS;

-- AGENT schema: agent can create working objects, but doesn't own the schema
GRANT USAGE, CREATE TABLE, CREATE VIEW, CREATE STAGE, CREATE PROCEDURE, CREATE FUNCTION
  ON SCHEMA PRODUCT_SALES_AGENT_REPAIR_DB.AGENT TO ROLE PIPELINE_REPAIR_AGENT_ROLE;

-- RCA audit table: append-only for the agent
CREATE TABLE IF NOT EXISTS PRODUCT_SALES_AGENT_REPAIR_DB.AGENT.RCA_REPORTS (
  run_ts TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  object_name STRING, error_code STRING, error_message STRING,
  probable_cause STRING, proposed_fix STRING, test_result STRING,
  iterations NUMBER, branch STRING, pr_url STRING, summary STRING
);
GRANT SELECT, INSERT ON TABLE PRODUCT_SALES_AGENT_REPAIR_DB.AGENT.RCA_REPORTS TO ROLE PIPELINE_REPAIR_AGENT_ROLE;


-- -----------------------------------------------------------------------------
-- 3. Demo PROD pipeline (PIPELINE_DEPLOY_ROLE). Seeded bug: `cutoff` without ':'.
-- -----------------------------------------------------------------------------
USE ROLE PIPELINE_DEPLOY_ROLE;
USE WAREHOUSE DEMO_WH;
USE SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD;

CREATE OR REPLACE TABLE RAW_ORDERS (order_id NUMBER, order_date DATE, amount NUMBER(10,2));
CREATE OR REPLACE TABLE DAILY_ORDER_TOTALS (order_date DATE, total_amount NUMBER(12,2));
INSERT INTO RAW_ORDERS
  SELECT 1, CURRENT_DATE(), 10.5 UNION ALL SELECT 2, DATEADD('day', -1, CURRENT_DATE()), 20;

CREATE OR REPLACE PROCEDURE LOAD_ORDERS_SP()
RETURNS STRING
LANGUAGE SQL
AS
$$
DECLARE
  cutoff DATE;
BEGIN
  cutoff := DATEADD('day', -1, CURRENT_DATE());
  
  INSERT INTO DAILY_ORDER_TOTALS (order_date, total_amount)
    SELECT order_date, SUM(amount)
    FROM RAW_ORDERS
    WHERE order_date >= cutoff
    GROUP BY order_date;
  RETURN 'ok';
  
END;
$$;

CREATE OR REPLACE TASK ORDERS_ROOT_TASK
  WAREHOUSE = DEMO_WH
  SCHEDULE = '60 MINUTE'
AS
  CALL LOAD_ORDERS_SP();
ALTER TASK ORDERS_ROOT_TASK RESUME;

EXECUTE TASK ORDERS_ROOT_TASK;

-- Agent access to PROD: read and monitor only. In a managed-access schema the
-- schema owner (this role) grants on contained objects. Deliberately NO USAGE on
-- procedures: owner's-rights procs would let the agent write PROD. The agent
-- reads procedure source from the Git repo (the source of truth for its PRs).
GRANT USAGE ON DATABASE DEMO_PRODUCT_SALES_PROD_DB TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT USAGE ON SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT SELECT ON ALL TABLES IN SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT SELECT ON FUTURE TABLES IN SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT SELECT ON ALL VIEWS IN SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT SELECT ON FUTURE VIEWS IN SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD TO ROLE PIPELINE_REPAIR_AGENT_ROLE;

-- GRANT MONITOR ON ALL TASKS IN SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT MONITOR ON TASK DEMO_PRODUCT_SALES_PROD_DB.PROD.ORDERS_ROOT_TASK TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT MONITOR ON FUTURE TASKS IN SCHEMA DEMO_PRODUCT_SALES_PROD_DB.PROD TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
-- The agent rebuilds TEST with:
--   CREATE OR REPLACE TABLE PRODUCT_SALES_AGENT_REPAIR_DB.TEST.<t> CLONE DEMO_PRODUCT_SALES_PROD_DB.PROD.<t>;
-- Procedures and tasks are recreated in TEST from the repo, not cloned (no USAGE on PROD procs).


-- -----------------------------------------------------------------------------
-- 4. CoCo agent profile (ACCOUNTADMIN; CORTEX_CODE.CONFIG is the fixed location)
-- -----------------------------------------------------------------------------
USE ROLE ACCOUNTADMIN;

CREATE DATABASE IF NOT EXISTS CORTEX_CODE;
CREATE SCHEMA IF NOT EXISTS CORTEX_CODE.CONFIG;

CREATE AGENT IF NOT EXISTS CORTEX_CODE.CONFIG.PIPELINE_REPAIR_PROFILE
  PROFILE = '{"display_name": "Pipeline Repair Agent"}'
  FROM SPECIFICATION
  $$
models:
  orchestration: auto
instructions:
  response: 'Produce an RCA: error, probable cause, fix, test result, PR link. Never merge a PR. Never write to PROD. Stop after the configured max iterations.'
  $$;

GRANT USAGE ON DATABASE CORTEX_CODE TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT USAGE ON SCHEMA CORTEX_CODE.CONFIG TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT USAGE ON AGENT CORTEX_CODE.CONFIG.PIPELINE_REPAIR_PROFILE TO ROLE PIPELINE_REPAIR_AGENT_ROLE;

GRANT SELECT ON TABLE CORTEX_CODE.CONFIG.PROFILE_REGISTRY TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
-- -----------------------------------------------------------------------------
-- 6. Restricted Session Scope: short safety net
--    Read anywhere (predefined scope); write/manage only in TEST, AGENT, USER$.
--    Admin roles stay blocked; role switching is left at its default.
-- -----------------------------------------------------------------------------
CREATE OR ALTER RESTRICTED SESSION SCOPE PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.REPAIR_SCOPE AS
$$
extend: [SNOWFLAKE$DATA_READ_WITH_AI]
privilege_scopes:
  allowed_privileges:
    - privileges: [compute usage, execute task, execute agent task]
      account: [all]
    - privileges: [monitor]
      object_types: [task]
      schemas: [DEMO_PRODUCT_SALES_PROD_DB.PROD, PRODUCT_SALES_AGENT_REPAIR_DB.TEST]
    - privileges: [data write, object management, program usage]
      schemas: [PRODUCT_SALES_AGENT_REPAIR_DB.TEST, PRODUCT_SALES_AGENT_REPAIR_DB.AGENT]
    # New: let the agent recreate the proc/task and clone tables in TEST only
    - privileges: [create table]
      named_objects:
        - type: schema
          names: [PRODUCT_SALES_AGENT_REPAIR_DB.TEST]
    - privileges: [ownership, operate, monitor]
      object_types: [task]
      schemas: [PRODUCT_SALES_AGENT_REPAIR_DB.TEST]
    - privileges: [ownership, usage]
      object_types: [procedure]
      schemas: [PRODUCT_SALES_AGENT_REPAIR_DB.TEST]
    - privileges: [data write, object management, program usage]
      databases: [USER$]
    - privileges: [write]
      object_types: [workspace]
      databases: [USER$]
role_scopes:
  blocked_roles: [ACCOUNTADMIN, SYSADMIN, SECURITYADMIN, ORGADMIN]
  allow_role_switching: true
$$;
GRANT USAGE ON RESTRICTED SESSION SCOPE PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.REPAIR_SCOPE
  TO ROLE PIPELINE_REPAIR_AGENT_ROLE;

-- CREATE OR ALTER SESSION POLICY PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.REPAIR_SESSION_POLICY
--   AGENT_RESTRICTED_SESSION_SCOPE = 'PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.REPAIR_SCOPE';

-- ALTER USER PIPELINE_REPAIR_SVC UNSET SESSION POLICY;

-- -----------------------------------------------------------------------------
-- 7. Service agent user (agent-active sessions, PAT login, scope attached)
-- -----------------------------------------------------------------------------
CREATE USER IF NOT EXISTS PIPELINE_REPAIR_SVC
  TYPE = SERVICE_AGENT
  DEFAULT_ROLE = PIPELINE_REPAIR_AGENT_ROLE
  DEFAULT_WAREHOUSE = PRODUCT_SALES_AGENT_REPAIR_WH;
ALTER USER PIPELINE_REPAIR_SVC SET DEFAULT_SECONDARY_ROLES = ();
GRANT ROLE PIPELINE_REPAIR_AGENT_ROLE TO USER PIPELINE_REPAIR_SVC;
ALTER USER PIPELINE_REPAIR_SVC SET SESSION POLICY PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.REPAIR_SESSION_POLICY;

-- token_secret is shown only once in this command's output; store it securely.
ALTER USER PIPELINE_REPAIR_SVC ADD PROGRAMMATIC ACCESS TOKEN IF NOT EXISTS PIPELINE_REPAIR_SVC_PAT
  ROLE_RESTRICTION = 'PIPELINE_REPAIR_AGENT_ROLE'
  DAYS_TO_EXPIRY = 30
  COMMENT = 'PAT for pipeline repair agent service user';


-- -----------------------------------------------------------------------------
-- 5. GitHub access (GOVERNANCE schema; agent only READs the secret)
-- -----------------------------------------------------------------------------
-- Replace placeholders before running; don't save the real token in this file.
CREATE SECRET IF NOT EXISTS PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.GITHUB_PAT
  TYPE = PASSWORD
  USERNAME = 'chinmayee.lakkad@snowflake.com'
  PASSWORD = ''
  COMMENT = 'GitHub PAT for pipeline repair agent';

CREATE NETWORK RULE IF NOT EXISTS PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.GITHUB_EGRESS
  MODE = EGRESS
  TYPE = HOST_PORT
  VALUE_LIST = ('github.com', 'api.github.com', 'codeload.github.com');

CREATE EXTERNAL ACCESS INTEGRATION IF NOT EXISTS PIPELINE_REPAIR_GITHUB_EAI
  ALLOWED_NETWORK_RULES = (PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.GITHUB_EGRESS)
  ALLOWED_AUTHENTICATION_SECRETS = (PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.GITHUB_PAT)
  ENABLED = TRUE;

GRANT USAGE ON SCHEMA PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT READ ON SECRET PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.GITHUB_PAT TO ROLE PIPELINE_REPAIR_AGENT_ROLE;
GRANT USAGE ON INTEGRATION PIPELINE_REPAIR_GITHUB_EAI TO ROLE PIPELINE_REPAIR_AGENT_ROLE;

ALTER USER PIPELINE_REPAIR_SVC SET DEFAULT_ROLE = PIPELINE_REPAIR_AGENT_ROLE;

-- -----------------------------------------------------------------------------
-- 8. After setup (outside SQL)
--
--  1. Put the token_secret from section 7 into the service user's CLI connection.
--  2. Check the session is agent-active and scoped (as PIPELINE_REPAIR_SVC):
--       SELECT SYS_CONTEXT('SNOWFLAKE$CURRENT', 'IS_AGENT_ACTIVATED');   -- expect TRUE
--  3. Recreate the automation paused, with the EAI attached, and test once:
--       cortex -c <svc_connection> automation create --suspended \
--         --name DEMO_DE_PIPELINE_REPAIR --prompt-file <file> --schedule "<schedule>" \
--         --eai PIPELINE_REPAIR_GITHUB_EAI
--       cortex -c <svc_connection> automation execute DEMO_DE_PIPELINE_REPAIR --wait
--  4. Agent prompt changes required by this design:
--       - Read PROD procedure/task source from the Git repo, not GET_DDL
--         (the agent has no USAGE on PROD procedures).
--       - Rebuild TEST per table: CREATE OR REPLACE TABLE PRODUCT_SALES_AGENT_REPAIR_DB.TEST.<t>
--         CLONE DEMO_PRODUCT_SALES_PROD_DB.PROD.<t>; recreate procedures/tasks in TEST from the repo.
--       - Create TEST tasks suspended on PRODUCT_SALES_AGENT_REPAIR_WH and run them with
--         EXECUTE TASK; never resume them.
--       - Detect failures from SHOW TASKS too: state = suspended with
--         last_suspended_reason = SUSPENDED_DUE_TO_ERRORS counts as a failure, and look
--         back at least 24h in TASK_HISTORY (an auto-suspended task has no recent runs).
--       - Write RCA rows with INSERT only (RCA_REPORTS is append-only).
--  5. If the test fire fails on a privilege, check REPAIR_SCOPE first: the
--     account-level execute task / execute agent task entry and the reliance on
--     SNOWFLAKE$DATA_READ_WITH_AI for PROD reads are the least-verified parts.
-- -----------------------------------------------------------------------------
