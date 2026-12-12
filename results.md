# ABAC masks and row filters: table → view → metric view → Power BI

**Test date:** 2026-12-12
**Region:** Azure Sweden Central
**Compute:** serverless SQL warehouse (PRO, 2X-Small, CURRENT channel), DBSQL 2026.48
**Power BI:** Power BI service, workspace on a Fabric F2 capacity, semantic model published from Catalog Explorer
**Data:** 200 synthetic customers. The personnummer values are generated and not real.

## Verdict

Yes, with three caveats. An ABAC mask or row filter defined on the base table holds on every layer I tested: the table, a view, a metric view on the table, a metric view on the view, and a Power BI DirectQuery semantic model published from that metric view. Databricks evaluates the policy as the identity that runs each query, and every Power BI query reaches Databricks as a real identity.

Caveat 1: the identity Power BI uses is the data source credential, not the report viewer, unless SSO is turned on. By default that credential is the publisher. In my test a viewer who is allowed to see personal data got the masked, Stockholm-only result, because the credential was a restricted service principal.

Caveat 2: you cannot put a policy on the metric view itself. It is refused with `UC_ABAC_UNSUPPORTED_TABLE_TYPE`. And if a catalog policy matches a tag on a metric view field, the metric view fails closed for everyone the policy targets.

Caveat 3: Power BI does not use the metric view's `MEASURE()` semantics. The publish turns each measure into ordinary DAX over the raw fields and exposes those fields, `personnummer` included, as normal model columns. The masks still hold because Databricks masks the values before Power BI sees them. But "people only ever see the governed aggregates" is not something the metric view guarantees once it is in Power BI.

## Results by layer and identity

Privileged = a workspace admin user in the account group `pii_readers` (exempt from all policies).
Restricted = a service principal in `account users`, not in `pii_readers`.
✅ = behaved as the policy intends. ❌ = refused or failed. ⚠️ = works, but with a catch you need to know.

| Layer | Privileged | Restricted | Notes |
|---|---|---|---|
| Table `customers` (catalog policies matched by governed tags) | ✅ 4 regions, 200 rows, 5 071 999.00 SEK, real values | ✅ Stockholm only, 80 rows, 2 058 517.20 SEK, `********-****`, `E*** P******` | Mask applies before aggregation: `COUNT(DISTINCT personnummer)` = 1 |
| View `v_customers` (policies on base table only) | ✅ full data | ✅ Stockholm only, masked | Same numbers as the table |
| Metric view on the table | ✅ full data | ✅ Stockholm 2 058 517.20, 80 customers, distinct personnummer 1, max `********-****`, born in the 1990s 0 | Policies flow through, evaluated as the caller |
| Metric view on the view | ✅ | ✅ | Identical results to the metric view on the table |
| Policy attached directly to a metric view | ❌ refused | n/a | `INVALID_PARAMETER_VALUE.UC_ABAC_UNSUPPORTED_TABLE_TYPE` |
| Governed tag on a metric view field + matching catalog mask | ✅ (exempt) | ❌ every query fails, even ones not using the field | `COLUMN_MASKS_FEATURE_NOT_SUPPORTED.VIEWS`. Fixed by `UNSET TAG` |
| View-level ABAC (GA 2026-12-08): tag on a view column | ✅ real revenue | ✅ revenue banded to nearest 10 000 | Worked out of the box; I enabled nothing |
| Metric view on that view | ✅ Stockholm 2 058 517.20 | ✅ Stockholm 2 050 000.00 (sum of banded values) | View-level mask flows into the measures |
| Restricted identity with SELECT on the table revoked | n/a | ⚠️ table: `INSUFFICIENT_PERMISSIONS`; view and metric view still work, still filtered and masked | Access is checked as the owner, policies as the caller. As documented |
| Power BI DirectQuery, credential = publisher OAuth (default), SSO off | ✅ all regions, real values | n/a | Databricks ran every query as the publisher |
| Power BI DirectQuery, credential = restricted service principal, SSO off, viewer is privileged | ⚠️ viewer gets the restricted result | ✅ Stockholm only, masked | The viewer's own rights do not matter without SSO |
| Power BI DirectQuery, OAuth with SSO on, viewer in `pii_readers` | ✅ all regions, real values | n/a | Databricks ran the queries as the viewer |
| Power BI DirectQuery, OAuth with SSO on, same viewer removed from `pii_readers` | ✅ now Stockholm only, masked | n/a | Databricks still ran the queries as the viewer; the group change took about 4.5 minutes to apply |
| Power BI Import mode | not tested | not tested | Docs say policies do not apply to imported data |

### Power BI details

Generated DAX for the five metric view measures (from the semantic model's TMDL view):

```
total_revenue_sek     = SUM('mv_customer_revenue'[revenue_sek])
customer_count        = COUNT('mv_customer_revenue'[customer_id]) + 0
distinct_personnummer = DISTINCTCOUNTNOBLANK('mv_customer_revenue'[personnummer]) + 0
max_personnummer      = MAX('mv_customer_revenue'[personnummer])
born_1990s            = CALCULATE(COUNTROWS('mv_customer_revenue'),
                          KEEPFILTERS(NOT(ISBLANK('mv_customer_revenue'[personnummer]))
                          && EXACT(LEFT('mv_customer_revenue'[personnummer], 3), "199"))) + 0
```

All five measures converted. The fields `region`, `signup_year`, `customer_id`, `revenue_sek` and `personnummer` are visible model columns.

SQL that Power BI sent to Databricks (query history, client application `PowerBI`):

```sql
select `region`, count(`customer_id`) as `C1`, sum(`revenue_sek`) as `C2`,
       max(`personnummer`) as `C3`, count(distinct(`personnummer`)) as `C4`
from `abac_pbi_test`.`crm`.`mv_customer_revenue`
group by `region` limit 1000001
```

For `born_1990s` it first ran `select personnummer ... group by personnummer`, then sent the matching values back as a `where personnummer in (...)` list. With the privileged credential that list held 37 real personnummer values. With the restricted credential it got one masked value and the measure returned 0.

Identities seen by Databricks (Query History on the test warehouse, client application `PowerBI`, all FINISHED):
- 40 queries ran as the human user: rounds 1, 3a and 3b.
- 8 queries ran as the service principal: round 2.

No Power BI query reached Databricks without a named identity.

## Surprises, with exact errors

1. **A policy on a metric view is refused.**
   `INVALID_PARAMETER_VALUE.UC_ABAC_UNSUPPORTED_TABLE_TYPE` "ABAC policies are not supported for table type METRIC_VIEW."
   The refused attempt shows in `system.access.audit` as `createPolicy` with status 400 and `DatabricksServiceException: INVALID_PARAMETER_VALUE: ABAC policies are not supported for table type METRIC_VIEW.`

2. **Tagging a metric view field is allowed, and then breaks the metric view.** With a catalog mask that matches the tag, every query from a non-exempt identity fails, even a query that does not select the tagged field:
   `[COLUMN_MASKS_FEATURE_NOT_SUPPORTED.VIEWS] Column mask policies for `abac_pbi_test`.`crm`.`mv_customer_revenue` are not supported: Effective column mask policies for views. The policies must be removed to proceed. SQLSTATE: 0A000`
   It fails closed, which is safe, but one stray tag can take a dashboard down for everyone outside the exempt group.

3. **Power BI bypasses `MEASURE()`.** The semantic model holds DAX copies of the measures and reads raw fields from the metric view. The masks protect the values, but the metric view's "aggregates only" shape does not survive into Power BI.

4. **The Power BI credential decides who you are.** With a shared service principal credential and SSO off, a viewer who is in `pii_readers` saw masked data. The reverse is the risk: a publisher credential with broad rights shows broad data to every viewer.

5. **Metadata is thin.**
   - `SHOW EFFECTIVE POLICIES` lists all 4 catalog policies on every object, metric views included, whether or not a tagged column matches.
   - The restricted identity gets `PERMISSION_DENIED ... does not have READ METADATA`.
   - `information_schema.column_masks` and `row_filters` are empty for ABAC policies.
   - `DESCRIBE TABLE EXTENDED` shows nothing about policies.

6. **Time travel fails closed.**
   `[ROW_LEVEL_SECURITY_COLUMN_MASK_FEATURE_NOT_SUPPORTED.TIME_TRAVEL] Row level security policies and column mask policies for `abac_pbi_test`.`crm`.`customers` are not supported: Time travel for table with row level security policy and column mask policies SQLSTATE: 0A000`

7. **`SELECT *` on a metric view** gives `[METRIC_VIEW_MISSING_MEASURE_FUNCTION]`. That is by design, not a security control. Power BI does not hit it because it reads fields, not measures.

8. **Group membership changes are not instant.** I removed the viewer from `pii_readers` at 17:13:01 CET. `is_account_group_member('pii_readers')` still returned true at 17:17:07 and first returned false at 17:17:39. That is about 4.5 minutes in which a removed person still sees unmasked data. I added the viewer back at 17:18:42.

9. **Publish friction.**
   - The first Entra sign-in returned `user_cancelled: User cancelled the flow`. The retry worked.
   - The publish form refuses a stopped warehouse: `Please ensure that the selected compute is running.`
   - After publishing, the credentials still had to be set: "Failed to test the connection to your data source. Please retry your credentials."

## Release notes and the Community post

- **"ABAC on views" GA, 2026-12-08:** confirmed. A tag on a view column plus a catalog policy masked the view for the restricted identity, with nothing to enable.
- **"Publish metric views to Power BI" GA, 2026-12-08:** confirmed. The publish worked from Catalog Explorer, and all five measures converted to DAX.
- **Community post saying metric views were excluded from ABAC during Beta:** still true at GA, in the sense that a policy cannot target a metric view. Policies on the sources (table or view) do apply through it.

## System tables

Re-checked about 4 hours after the run:
- `system.access.table_lineage` shows `customers → mv_customer_revenue` as TABLE → METRIC_VIEW, and the view hops. It does not show policies.
- `system.access.audit` shows `createPolicy` (4 × 200, 1 × 400), `createTagPolicy`, `UpdateTagSubentityAssignments` and `listPolicies`.
- `system.query.history` shows `executed_by` and `client_application` per query. That is how I proved which identity Power BI used.

## Docs read (2026-12-12)

- Release notes, December 2026: https://learn.microsoft.com/en-us/azure/databricks/release-notes/product/2026/december
- CREATE POLICY: https://learn.microsoft.com/en-us/azure/databricks/sql/language-manual/sql-ref-syntax-ddl-create-policy
- ABAC overview: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/abac/
- ABAC policies: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/abac/policies
- ABAC requirements and limitations: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/abac/requirements
- ABAC policy evaluation: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/abac/policy-evaluation
- ABAC vs table-level filters and masks: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/abac/abac-vs-rls-cm
- Governed tags: https://learn.microsoft.com/en-us/azure/databricks/admin/governed-tags/manage-governed-tags
- Tags: https://learn.microsoft.com/en-us/azure/databricks/database-objects/tags
- Row filters and column masks: https://learn.microsoft.com/en-us/azure/databricks/data-governance/unity-catalog/filters-and-masks/
- Metric views: https://learn.microsoft.com/en-us/azure/databricks/uc-semantics/metric-views/ (create, yaml-reference, query, manage, feature-availability)
- Publish metric views to Power BI: https://learn.microsoft.com/en-us/azure/databricks/partners/bi/power-bi/publish-metric-views
- Publish to Power BI service: https://learn.microsoft.com/en-us/azure/databricks/partners/bi/power-bi/service
- Power BI job task: https://learn.microsoft.com/en-us/azure/databricks/jobs/tasks/powerbi
- Community, "ABAC Policies Not Working on Metric Views" (2026-04-29): https://community.databricks.com/t5/data-engineering/abac-policies-not-working-on-metric-views/m-p/155791
- Community, "Databricks Genie Agent Best Practices: Data, Metric Views, Security": https://community.databricks.com/t5/genie-hub/databricks-genie-agent-best-practices-data-metric-views-security/m-p/178744

## Evidence

- `test.sql`: every statement in run order, with the results seen.
- `evidence/run-log.jsonl`: every statement run, with identity, state, exact error and rows.
- `evidence/pbi-round*-*.json`: Power BI query results and the SQL Power BI generated.
- `screenshots/`: UI screenshots, 2x resolution. Hostnames, the app ID and request IDs are redacted.
  - 01–05: Catalog Explorer and the Databricks publish flow
  - 06–07: Power BI data source credentials, missing then OAuth2
  - 08–09: the semantic model fields and the generated DAX (TMDL view)
  - 10: round 1 table visual
  - 11–12: Basic credential for the service principal, round 2 visual
  - 13–15: OAuth2 with SSO, round 3a and 3b visuals
  - 16: Databricks Query History, with round 2 queries shown as the service principal
  - 17: the refused policy on a metric view in the SQL editor
- `evidence/unredacted/`: the original dialog shots before redaction. Do not publish.

## Cleanup (2026-12-12, after the test)

Removed and verified as gone:
- Power BI workspace `abac-pbi-test` and its semantic model, plus the Personal Cloud connection to the test warehouse that the publish created.
- Policies `mask_personnummer`, `mask_full_name`, `stockholm_only` and `mask_financial`; catalog `abac_pbi_test` (CASCADE); governed tags `pii` and `geo`.
- SQL warehouse `wh-abac-pbi-test`, service principal `sp-abac-pbi-restricted`, account group `pii_readers`, and the service principal's local CLI profile.
- The autosaved SQL editor query, moved to trash.
- The unused second workspace and its resource group, deleted earlier in the day.

Not touched: the managed storage folder for the catalog, under the lab's existing external location. Unity Catalog removes dropped managed table files itself.
