CREATE RESTRICTED SESSION SCOPE IF NOT EXISTS PIPELINE_REPAIR_DB.AGENT.REPAIR_SCOPE AS $$
extend: [SNOWFLAKE$DATA_READ_WITH_AI]
privilege_scopes:
  allowed_privileges:
    - privileges: [data read, object discovery]
      schemas: [DEMO_PIPELINE_DB.PROD]
    - privileges: [data read, data write, object management, program usage]
      schemas: [DEMO_PIPELINE_DB.TEST, PIPELINE_REPAIR_DB.AGENT]
role_scopes:
  blocked_roles: [ACCOUNTADMIN, SYSADMIN, SECURITYADMIN, ORGADMIN]
  allow_role_switching: false
$$;
