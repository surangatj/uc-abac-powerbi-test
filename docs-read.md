# Doc notes (read 2026-12-12, before writing any SQL)

Working notes. Facts below are from the live Azure Databricks docs on 2026-12-12. Each line has its source.

## Release notes, December 2026
Source: https://learn.microsoft.com/en-us/azure/databricks/release-notes/product/2026/december
- 2026-12-08: "ABAC on views is generally available". Row filters and column masks from ABAC policies apply to views. Needs Databricks Runtime 19 or above. On by default for most workspaces, otherwise a workspace admin enables the "ABAC on Views" preview.
- 2026-12-08: "Publishing metric views to Power BI is generally available". Published as a semantic model; eligible measures become DAX calculated measures.

## ABAC policies
- Syntax: https://learn.microsoft.com/en-us/azure/databricks/sql/language-manual/sql-ref-syntax-ddl-create-policy
  - `CREATE [OR REPLACE] POLICY name ON {CATALOG|SCHEMA|TABLE} x [COMMENT ...] COLUMN MASK fn TO p [EXCEPT p] FOR TABLES [WHEN cond] MATCH COLUMNS has_tag_value('k','v') AS a ON COLUMN a [USING COLUMNS (...)]`
  - `... ROW FILTER fn TO p [EXCEPT p] FOR TABLES [WHEN cond] [MATCH COLUMNS ... AS a] USING COLUMNS (a)`
- Policies page: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/abac/policies
  - FOR TABLES includes views. No separate FOR VIEWS syntax.
  - Need MANAGE or ownership on the securable, plus EXECUTE on the UDF. UDF must be in Unity Catalog.
  - SHOW [EFFECTIVE] POLICIES ON ..., DESCRIBE POLICY ..., DROP POLICY name ON ...
- Requirements and limitations: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/abac/requirements
  - Compute: serverless, or standard/dedicated on DBR 16.4+. Views need DBR 19+.
  - "You can't apply ABAC policies to metric views."
  - Max 5 policies layered in one query (base table + views above it).
  - CREATE OR REPLACE VIEW clears governed tags and policies on the view unless the "CREATE OR REPLACE VIEW preserves grants, tags and comments" preview is on.
- Policy evaluation: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/abac/policy-evaluation
  - Through a view, "including a metric view": underlying access is checked as the view owner, policies are evaluated as the querying user.
  - Only one distinct row filter per table per user and one distinct mask per column per user. Two different ones = error, not precedence.
  - Older runtimes (below 16.4) fail closed.
- ABAC vs table-level filters/masks: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/abac/abac-vs-rls-cm

## Governed tags
- https://learn.microsoft.com/en-us/azure/databricks/admin/governed-tags/manage-governed-tags
  - Needs account-level CREATE on governed tags. Account admins and workspace admins have it by default.
  - SQL: `CREATE GOVERNED TAG pii DESCRIPTION '...' VALUES ('ssn', ...)`; `DROP GOVERNED TAG pii`.
- Applying tags: https://learn.microsoft.com/en-us/azure/databricks/database-objects/tags
  - `ALTER TABLE t ALTER COLUMN c SET TAGS ('pii' = 'personnummer')`. One column per statement. Needs ASSIGN on the governed tag.
  - `UNSET TAG ON COLUMN cat.sch.tbl.col pii` before dropping a tagged column.

## Table-level row filters and column masks (fallback)
- https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/filters-and-masks/
- https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/filters-and-masks/manually-apply
  - `ALTER TABLE t SET ROW FILTER f ON (col)`; `ALTER TABLE t ALTER COLUMN c SET MASK m`.
  - "You cannot apply row-level security or column masks to a view." (table-level feature)
  - Functions that check user context (session_user, is_account_group_member) run as the invoker.

## Metric views
- Create: https://learn.microsoft.com/en-us/azure/databricks/uc-semantics/metric-views/create (YAML `version: 1.1`, `fields` preferred over `dimensions`)
- YAML reference: https://learn.microsoft.com/en-us/azure/databricks/uc-semantics/metric-views/yaml-reference (source can be any table-like asset incl. a view, or a SQL query)
- Query: https://learn.microsoft.com/en-us/azure/databricks/uc-semantics/metric-views/query (`SELECT dim, MEASURE(m) ... GROUP BY ALL`; `SELECT *` not supported)
- Manage / governance: https://learn.microsoft.com/en-us/azure/databricks/uc-semantics/metric-views/manage
  - "You can't apply ABAC policies to a metric view itself." Error `UC_ABAC_UNSUPPORTED_TABLE_TYPE`.
  - Querying user needs only SELECT on the metric view. Source access is checked as the metric view owner. Row filters, masks and ABAC are evaluated as the querying user.
  - Cannot materialize a metric view whose source uses row filters, masks or ABAC.
- Feature availability: https://learn.microsoft.com/en-us/azure/databricks/uc-semantics/metric-views/feature-availability

## Power BI
- Publish metric views: https://learn.microsoft.com/en-us/azure/databricks/partners/bi/power-bi/publish-metric-views
  - Catalog Explorer one-time publish, or a Power BI task in a job (Public Preview).
  - DirectQuery (default): "Unity Catalog access controls and security policies apply."
  - Import: policies do not apply to the imported data.
  - Measures convert to DAX if eligible (SUM, COUNT, COUNT(DISTINCT), AVG, ...). Others are dropped.
- Publish to Power BI service: https://learn.microsoft.com/en-us/azure/databricks/partners/bi/power-bi/service
  - Needs Power BI Premium / PPU / Fabric capacity, XMLA endpoint Read Write, consent for the Entra app "Databricks Dataset Publishing Integration" (Content.Create, Dataset.ReadWrite.All, Workspace.Read.All), home tenant only.
  - Authentication: OAuth (recommended) or PAT. A PAT is created for the publisher.
  - SSO: for DirectQuery, the data source can be set so report viewers use their own Entra identity. Without it, only the publisher's identity reaches Databricks.
  - M2M service principal credentials can be set on the data source afterwards.
- Power BI job task: https://learn.microsoft.com/en-us/azure/databricks/jobs/tasks/powerbi

## Community
- 2026-04-29, "ABAC Policies Not Working on Metric Views" (Partner, unanswered): https://community.databricks.com/t5/data-engineering/abac-policies-not-working-on-metric-views/m-p/155791
- Late Nov / early Dec 2026 (relative date only), "Databricks Genie Agent Best Practices: Data, Metric Views, Security": snippet says ABAC for views is Beta on DBR 19+ with metric views excluded: https://community.databricks.com/t5/genie-hub/databricks-genie-agent-best-practices-data-metric-views-security/m-p/178744
- At GA (docs, 2026-12-08/11): still true that a policy cannot be attached to a metric view. Docs say base-table policies are evaluated as the querying user through a metric view. To verify in the test.
