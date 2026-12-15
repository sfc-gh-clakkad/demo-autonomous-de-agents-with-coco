#!/usr/bin/env sh
set -eu

# Connection in ~/.snowflake/connections.toml that logs in as PIPELINE_REPAIR_SVC.
# The automation runs as this user, on its DEFAULT_ROLE (PIPELINE_REPAIR_AGENT_ROLE).
CONN="pipeline_repair_svc_uib27272"
NAME="PRODUCT_SALES_AGENT_REPAIR_AUTOMATION"

cortex -c "$CONN" automation create --suspended \
  --name "$NAME" \
  --prompt-file build/prompt.md \
  --schedule "every 60 minutes" \
  --timezone UTC \
  --with-restricted-session-scope PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.REPAIR_SCOPE \
  --eai PIPELINE_REPAIR_GITHUB_EAI \
  --github PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.GITHUB_PAT \
  --no-email

  # --with-restricted-session-scope PRODUCT_SALES_AGENT_REPAIR_DB.GOVERNANCE.REPAIR_SCOPE \

# One real test run while suspended; inspect the transcript, RCA row and PR before resuming.
cortex -c "$CONN" automation execute "$NAME" --wait

printf 'Test run finished. Review it, then run: cortex -c %s automation resume %s\n' "$CONN" "$NAME"
