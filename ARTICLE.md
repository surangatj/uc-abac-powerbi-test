# The mask made it to Power BI. The viewer didn't.

I tested whether a Unity Catalog ABAC mask survives a view, a metric view and a Power BI semantic model. It does. But Power BI decides whose rules apply, and it doesn't use your metric view the way you'd think.

A week ago I wrote that Publish to Power BI for metric views was still in Private Preview. Two days later, on 8 December, Databricks made it generally available. ABAC on views went GA the same day.

Put those two together and you get a question that matters a lot here in the Nordics. If I mask the personnummer in Unity Catalog, is it still masked when someone opens a Power BI report built on a metric view on top of that table?

So I tried it. 200 fake Swedish customers, three ABAC policies, a view, a metric view and a Power BI semantic model in DirectQuery. Everything ran in my own lab workspace on Azure, in Sweden Central.

What I found, in short:

1. The mask held all the way: table, view, metric view and Power BI. Databricks applies it on every single query.
2. Power BI asks Databricks as the data source credential, not as the person looking at the report. Only SSO changes that.
3. Power BI doesn't call `MEASURE()`. The publish copies your measures into DAX and reads the raw fields, so `personnummer` shows up as a normal column in the model. Masked, but there.
4. You can't put an ABAC policy on a metric view. And one stray tag on a metric view field can break it for everyone outside the exempt group.

## The setup

Each customer has a fake personnummer, a name, a region (Stockholm, Göteborg, Malmö or Uppsala) and a revenue figure. None of it is real.

I tagged the columns with governed tags and wrote three policies on the catalog. One masks the personnummer completely, one masks the name partly, and one keeps only the Stockholm rows. All three apply to everyone except a group called `pii_readers`. This is the personnummer one:

```sql
CREATE POLICY mask_personnummer ON CATALOG abac_pbi_test
  COMMENT 'Fully mask personnummer unless in pii_readers'
  COLUMN MASK abac_pbi_test.crm.mask_personnummer
  TO `account users` EXCEPT `pii_readers`
  FOR TABLES
  MATCH COLUMNS has_tag_value('pii', 'personnummer') AS pnr
  ON COLUMN pnr;
```

On top of the table I built a plain view and a metric view with five measures: total revenue, customer count, distinct personnummer, max personnummer, and a count of people born in the 1990s. The last two are a bit silly on purpose. They only give a sensible answer on raw personnummer values, so they show whether the mask is applied before the maths or after.

![The test catalog in Catalog Explorer](screenshots/01b-catalog-explorer-metric-view-crop.png)
*One table, two views, three metric views, and the four functions the policies use.*

Then I played two people:

- **Me.** Workspace admin and member of `pii_readers`, so the policies skip me.
- **A service principal.** A plain member of `account users`, so it gets all three.

## What happens in Databricks

As the service principal, the table gave me 80 Stockholm rows instead of 200. Every personnummer came back as `********-****` and the names looked like `E*** P******`.

One detail matters later: `COUNT(DISTINCT personnummer)` returned 1, not 80. The mask runs before the aggregation, so you can't count your way back to the real values.

The view gave the same result, and so did the metric view:

```sql
SELECT region,
       MEASURE(total_revenue_sek)     AS total_revenue_sek,
       MEASURE(customer_count)        AS customer_count,
       MEASURE(distinct_personnummer) AS distinct_personnummer,
       MEASURE(max_personnummer)      AS max_personnummer,
       MEASURE(born_1990s)            AS born_1990s
FROM abac_pbi_test.crm.mv_customer_revenue
GROUP BY ALL;

-- Me:                    4 regions, 5,071,999.00 SEK, real personnummer values
-- The service principal: Stockholm | 2,058,517.20 | 80 | 1 | ********-**** | 0
```

That's what the docs promise. The metric view reads its source with the owner's rights, but the policies are checked against whoever runs the query. I tested that part too. I took away the service principal's `SELECT` on the table, and the table query failed with `INSUFFICIENT_PERMISSIONS`. The view and the metric view kept working, still filtered and still masked.

ABAC on views also just worked, with nothing to switch on. I tagged a column on a *view*, not on the table, and a policy rounded the revenue to the nearest 10,000 SEK for the service principal. A metric view on that view summed the rounded numbers: 2,050,000.00 instead of 2,058,517.20.

### Two things I didn't expect

**You can't put a policy on a metric view.** Databricks says no straight away:

![CREATE POLICY on a metric view fails with UC_ABAC_UNSUPPORTED_TABLE_TYPE](screenshots/17-dbx-policy-on-metric-view-refused.png)
*"ABAC policies are not supported for table type METRIC_VIEW." The failed attempt shows up in the audit log too.*

A Community post said metric views were left out of ABAC during the Beta. At GA that's still true, but it matters less than I thought, because policies on the source table or view do apply through the metric view.

**You can tag a metric view field, and then it breaks.** Databricks lets you put a governed tag on a metric view field. But once a catalog policy matched that tag, every query from the service principal failed, even queries that never touched the field:

```
[COLUMN_MASKS_FEATURE_NOT_SUPPORTED.VIEWS] Column mask policies for
`abac_pbi_test`.`crm`.`mv_customer_revenue` are not supported: Effective column mask
policies for views. The policies must be removed to proceed. SQLSTATE: 0A000
```

It fails closed, so nothing leaks. But one tag in the wrong place can take a dashboard down for everyone outside the exempt group. Removing the tag fixed it.

## Publishing to Power BI

The publish starts in Catalog Explorer, under *Use with BI tools*:

![The Publish to Power BI menu item on the metric view](screenshots/02-publish-to-power-bi-menu.png)

You sign in with Microsoft Entra ID and pick a workspace, a storage mode and an authentication method. The workspace needs Premium, Premium Per User or Fabric capacity. I used a small F2. I chose DirectQuery, because Import copies the data into Power BI, and the docs say Unity Catalog policies don't apply to imported data.

![The publish form: workspace, new semantic model, DirectQuery, OAuth](screenshots/04-publish-dialog-directquery-oauth.png)
*Storage mode is DirectQuery or Import. Authentication is OAuth or a personal access token.*

It took less than half a minute:

![Successfully published semantic model](screenshots/05-publish-success.png)

Look at that second message, though. The model was there, but it couldn't query anything yet. Power BI said "Failed to test the connection to your data source" until I set the data source credentials in the model settings. That small step turned out to be the most important setting in the whole test.

## Power BI doesn't use your measures. It copies them.

I expected Power BI to send `MEASURE(total_revenue_sek)` to Databricks. It doesn't.

The publish turns each measure into ordinary DAX inside the semantic model. You can see it in the TMDL view:

![The generated DAX measures in the semantic model's TMDL view](screenshots/09-pbi-tmdl-measures-as-dax.png)
*`total_revenue_sek` became `SUM(revenue_sek)`, and `born_1990s` became a `LEFT(personnummer, 3) = "199"` filter. Each measure keeps a note pointing back to the metric view.*

After that, Power BI treats the metric view as a flat table. It reads the raw fields and does the maths itself. This is what reached Databricks, straight from Query History:

```sql
select `region`, count(`customer_id`) as `C1`, sum(`revenue_sek`) as `C2`,
       max(`personnummer`) as `C3`, count(distinct(`personnummer`)) as `C4`
from `abac_pbi_test`.`crm`.`mv_customer_revenue`
group by `region`
```

For `born_1990s` it went one step further. It first fetched the list of personnummer values, then sent the matching ones back in a long `where personnummer in (...)`. With my credential, that list had 37 real personnummer values in it.

The fields behind the measures also become ordinary, visible columns in the model, `personnummer` included:

![The semantic model with personnummer as a visible column](screenshots/08-pbi-model-fields-and-measures.png)

Does that break the masking? No. Databricks masks the values before Power BI ever sees them. With the restricted credential, the same list came back as a single masked value, and `born_1990s` returned 0.

It does change what a metric view means, though. In Databricks, a metric view only answers in aggregates. In Power BI, any report author can drag `personnummer` into a table. If your rule is "people only see totals", the metric view won't enforce that for you in Power BI.

## Whose rules does Power BI follow?

This was the part I cared about most. I built one table visual with the region and all five measures. Then I changed only the data source credential, ran four rounds, and stayed logged in to Power BI as myself the whole time.

![The same Power BI visual across four credential setups](screenshots/18-pbi-four-rounds-compared.png)
*Same visual, same viewer, four different results. Only the credential and my group membership changed.*

**Round 1: the publisher's OAuth credential.** That's the default after publishing. I saw everything, which is right for me. But Databricks saw my identity on every query, not "whoever opens the report". Without SSO, everyone who opens this report gets the publisher's view.

**Round 2: a restricted service principal.** This is the classic shared technical account. I set it up as Basic, with the service principal's application ID as the user name and its OAuth secret as the password.

![Data source credentials set to Basic for the service principal](screenshots/11-pbi-basic-sp-credentials.png)

I was still the viewer, and I'm still in `pii_readers`. I got Stockholm only, with masked personnummer. Query History shows why: every Power BI query ran as the service principal.

![Databricks Query History: Power BI queries running as the service principal](screenshots/16-dbx-query-history-powerbi-as-sp.png)
*Source: PowerBI. User: the service principal. My own rights played no part.*

**Rounds 3a and 3b: OAuth with SSO.** SSO is the checkbox at the bottom of the credentials dialog: "Report viewers can only access this data source with their own Power BI identities using DirectQuery."

![OAuth2 credentials with the SSO checkbox ticked](screenshots/13-pbi-oauth2-sso-on.png)

With SSO on, Databricks saw me again and I got everything. Then I removed myself from `pii_readers` and refreshed. Same report, same viewer, and now Stockholm only with masked values. The result followed the person, which is exactly what you want for personal data.

The catch: it wasn't instant. I removed myself at 17:13:01. Databricks still counted me as a member at 17:17:07 and caught up at 17:17:39. So for about four and a half minutes, a person you've just removed is still a member as far as the policies are concerned.

I counted every Power BI query on the test warehouse afterwards: 40 ran as me, 8 as the service principal. None came in without a named identity.

## GDPR: what this gives you, and what it doesn't

What I can say after this test:

- A mask and a row filter, defined once on the table, held all the way into a Power BI visual in DirectQuery.
- Every query was logged with the identity that ran it. That helps with data minimisation, and with answering "who saw what".

What it doesn't give you on its own:

- **Per-person masking needs SSO.** Without it, everyone gets the stored credential's view. If that credential is a broad publisher account, people can see far more than they should.
- **Import mode is a different story.** The docs say Unity Catalog policies don't apply to imported data. I didn't test Import.
- **The metric view doesn't keep Power BI to aggregates.** Raw fields become visible columns. If that matters, handle it in the semantic model or with Power BI's own security as well.
- **Removing access takes minutes.** About four and a half in my test.
- **The metadata is thin.** `information_schema.column_masks` and `row_filters` were empty for ABAC policies, `DESCRIBE TABLE EXTENDED` said nothing, and `SHOW EFFECTIVE POLICIES` listed every catalog policy on every object, matching or not. The audit log and query history did have the details, including my failed policy on the metric view. They just weren't there when I first looked, and they were there about four hours later.

I'm not a lawyer, so check with yours. This is what the platform did on one day, in one region.

## How I'd set it up for real

- Put policies on tables, or on views now that that's GA. Not on metric views, and keep policy tags off metric view fields.
- Publish anything with personal data in DirectQuery, and tick the SSO box on the data source.
- If you need a shared credential, make it a restricted service principal, never the publisher's own account.
- Decide which raw fields report authors should see in the semantic model. The metric view won't decide that for you.
- Use Query History (`executed_by`, client application `PowerBI`) to check which identity a report really uses.

## Try it

All the SQL, the results and the screenshots are on GitHub: https://github.com/surangatj/uc-abac-powerbi-test

`test.sql` runs top to bottom, and every statement says which identity runs it and what I got. You need a Unity Catalog workspace with serverless SQL, rights to create governed tags and policies, a group like `pii_readers`, a service principal that isn't in it, and a Power BI workspace on Premium, PPU or Fabric capacity. Then:

1. Run `test.sql`.
2. Publish the metric view from Catalog Explorer with DirectQuery and OAuth. Make sure the warehouse is running first.
3. Set the data source credentials in Power BI and build a table visual with `region` and the five measures.
4. Switch the credential to the service principal, then to OAuth with SSO. Refresh after each change and compare with Query History.

When you're done, drop the catalog and the warehouse. I'm saying that to myself too.

*Tested on 12 December 2026 on Azure Databricks, Sweden Central, serverless SQL (DBSQL 2026.48), with Power BI on a Fabric F2 capacity. All data is synthetic.*
