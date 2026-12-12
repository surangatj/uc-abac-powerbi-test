# Does a Unity Catalog ABAC mask survive the trip to Power BI?

Test files for my article [The mask made it to Power BI. The viewer didn't.](ARTICLE.md)

Read it on [Medium](https://medium.com/@suranga4/the-mask-made-it-to-power-bi-the-viewer-didnt-73de59a7ee94), [LinkedIn](https://www.linkedin.com/pulse/mask-made-power-bi-viewer-didnt-suranga-nanayakkara-rt9yf/) or the [Databricks Community](https://community.databricks.com/t5/community-articles/the-mask-made-it-to-power-bi-the-viewer-didn-t/m-p/179966).

On 8 December 2026 Databricks made ABAC on views and Publish to Power BI for metric views generally available. I wanted to know if a personnummer mask set on a table still holds when someone opens a Power BI report built on a metric view on top of it. So I tested it in my own lab workspace, as a privileged user and as a restricted service principal:

```
table  ->  view  ->  metric view  ->  Power BI semantic model (DirectQuery)
```

Short version: the mask held on every layer. But Power BI queries Databricks as the data source credential, not as the viewer, unless you turn on SSO. And Power BI copies the metric view's measures into DAX instead of calling `MEASURE()`.

![The same Power BI visual across four credential setups](screenshots/18-pbi-four-rounds-compared.png)

## What's in here

| File | What it is |
|---|---|
| [`ARTICLE.md`](ARTICLE.md) | The full write-up |
| [`test.sql`](test.sql) | Every statement in run order. Each one says which identity runs it and what I got. |
| [`results.md`](results.md) | Results per layer and identity, the exact errors, and what I cleaned up afterwards |
| [`docs-read.md`](docs-read.md) | The docs and Community posts I read before writing any SQL |
| [`screenshots/`](screenshots) | Databricks and Power BI screenshots. Hostnames and IDs are redacted. |
| [`evidence/`](evidence) | The run log of every statement, the DAX Power BI generated, and the SQL it sent to Databricks |

## Before you start

You need:

- A Unity Catalog workspace with a serverless SQL warehouse (I used DBSQL 2026.48 in Sweden Central).
- Rights to create governed tags and ABAC policies. Account admins and workspace admins have them by default.
- An account group called `pii_readers` with you in it, and a service principal that isn't in it.
- A Power BI workspace on Premium, Premium Per User or Fabric capacity. A small F2 was enough.

Two things that cost me time:

- My metastore had no storage root, so `CREATE CATALOG` needed a `MANAGED LOCATION`. It's a placeholder in `test.sql`.
- The publish form refuses a stopped warehouse. Start it first.

## Run it

1. Replace the placeholders in `test.sql` (`<restricted_sp>`, `<managed_location>`, `<warehouse_id>`) and run it from the top.
2. In Catalog Explorer, open `mv_customer_revenue` and choose *Use with BI tools > Publish to Power BI*. Pick DirectQuery and OAuth.
3. In Power BI, set the data source credentials, then build a table visual with `region` and the five measures.
4. Switch the credential to the service principal (Basic: application ID and OAuth secret), then to OAuth2 with SSO on. Refresh after each change and compare with Query History in Databricks.

`evidence/runsql.py` is the small helper I used to run each statement as a given CLI profile and log the result.

## Clean up

```sql
DROP POLICY mask_personnummer ON CATALOG abac_pbi_test;
DROP POLICY mask_full_name     ON CATALOG abac_pbi_test;
DROP POLICY stockholm_only     ON CATALOG abac_pbi_test;
DROP POLICY mask_financial     ON CATALOG abac_pbi_test;
DROP CATALOG abac_pbi_test CASCADE;
DROP GOVERNED TAG pii;
DROP GOVERNED TAG geo;
```

Then delete the warehouse, the service principal, the group and the Power BI workspace. Power BI also leaves a personal cloud connection to the warehouse behind, so check *Manage connections and gateways* too.

All data is synthetic. The personnummer values are generated and not real.
