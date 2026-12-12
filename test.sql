-- =====================================================================
-- ABAC column masks and row filters: table -> view -> metric view -> Power BI
-- Azure Databricks, Unity Catalog. Run on 2026-12-12.
-- Compute: serverless SQL warehouse (PRO, 2X-Small, CURRENT channel), DBSQL 2026.48.
--
-- Two identities:
--   PRIVILEGED = a workspace admin user who is a member of the account group pii_readers
--   RESTRICTED = a service principal (OAuth M2M), member of `account users`, not of pii_readers
-- Every statement says which identity runs it. Results seen in the test are in comments.
--
-- Placeholders:
--   <restricted_sp>     the service principal's application ID, in backticks
--   <managed_location>  a storage path covered by an external location you can use
--   <warehouse_id>      the SQL warehouse used for the test (section 10 only)
-- All data is synthetic. The personnummer values are generated and not real.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 0. Setup (PRIVILEGED)
-- ---------------------------------------------------------------------
-- Account level, done with the CLI, not SQL:
--   * account group pii_readers, with the privileged user as the only member
--   * service principal sp-abac-pbi-restricted, assigned to the workspace as USER,
--     entitlement databricks-sql-access only, OAuth secret for M2M
--   * CAN USE on the SQL warehouse for the service principal

SELECT current_version().dbsql_version;          -- 2026.48

-- Plain CREATE CATALOG failed: the metastore has no storage root.
-- Error: INVALID_STATE.UC_METASTORE_STORAGE_ROOT_URL_NOT_FOUND_WITH_DEFAULT_STORAGE
-- "Default Storage is enabled in your account. You can use the UI to create a new
--  catalog using Default Storage, or please provide a storage location for the catalog."
CREATE CATALOG IF NOT EXISTS abac_pbi_test
  MANAGED LOCATION '<managed_location>/abac_pbi_test'
  COMMENT 'ABAC to Power BI governance test (synthetic data only)';

CREATE SCHEMA IF NOT EXISTS abac_pbi_test.crm
  COMMENT 'Synthetic CRM data for the ABAC to Power BI test';


-- ---------------------------------------------------------------------
-- 1. Data (PRIVILEGED): 200 synthetic customers, deterministic
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE abac_pbi_test.crm.customers (
  customer_id  INT           COMMENT 'Synthetic id',
  personnummer STRING        COMMENT 'FAKE Swedish-style personal id (synthetic, not real)',
  full_name    STRING        COMMENT 'Synthetic name',
  region       STRING        COMMENT 'Stockholm, Göteborg, Malmö or Uppsala',
  signup_date  DATE,
  revenue_sek  DECIMAL(12,2)
) COMMENT 'Synthetic customers for the ABAC test. All values are generated.';

INSERT INTO abac_pbi_test.crm.customers
SELECT
  CAST(id AS INT) AS customer_id,
  concat(date_format(date_add(DATE'1950-01-01', CAST((id * 7919) % 20000 AS INT)), 'yyyyMMdd'),
         '-', lpad(CAST((id * 37) % 10000 AS STRING), 4, '0'))                       AS personnummer,
  concat(element_at(array('Anna','Erik','Maria','Lars','Karin','Johan','Sara','Anders','Emma','Nils'), CAST(id % 10 AS INT) + 1), ' ',
         element_at(array('Andersson','Johansson','Karlsson','Nilsson','Eriksson','Larsson','Olsson','Persson','Svensson','Gustafsson'),
                    CAST((id * 7) % 10 AS INT) + 1))                                  AS full_name,
  CASE WHEN id % 10 < 4 THEN 'Stockholm' WHEN id % 10 < 7 THEN 'Göteborg'
       WHEN id % 10 < 9 THEN 'Malmö' ELSE 'Uppsala' END                               AS region,
  date_add(DATE'2022-01-01', CAST((id * 53) % 1460 AS INT))                           AS signup_date,
  CAST(500 + ((id * 7919) % 50000) + (id % 100) / 100.0 AS DECIMAL(12,2))             AS revenue_sek
FROM range(1, 201) AS t(id);

-- Baseline (no policies yet), same result for both identities:
-- Göteborg 60 rows 1 594 030.00 | Malmö 40 937 921.00 | Stockholm 80 2 058 517.20 | Uppsala 20 481 530.80
SELECT region, count(*) AS n, sum(revenue_sek) AS revenue_sek, count(DISTINCT personnummer) AS distinct_pnr
FROM abac_pbi_test.crm.customers GROUP BY ALL ORDER BY region;

-- View: simple select plus derived signup year
CREATE VIEW IF NOT EXISTS abac_pbi_test.crm.v_customers
COMMENT 'Simple reporting view over customers' AS
SELECT customer_id, personnummer, full_name, region, signup_date,
       year(signup_date) AS signup_year, revenue_sek
FROM abac_pbi_test.crm.customers;

-- Grants for the restricted identity
GRANT USE CATALOG ON CATALOG abac_pbi_test        TO <restricted_sp>;
GRANT USE SCHEMA  ON SCHEMA  abac_pbi_test.crm    TO <restricted_sp>;
GRANT SELECT ON TABLE abac_pbi_test.crm.customers   TO <restricted_sp>;
GRANT SELECT ON TABLE abac_pbi_test.crm.v_customers TO <restricted_sp>;

-- Sanity check, run as each identity:
--   PRIVILEGED: in_pii_readers = true,  in_account_users = true
--   RESTRICTED: in_pii_readers = false, in_account_users = true
SELECT current_user(), is_account_group_member('pii_readers') AS in_pii_readers,
       is_account_group_member('account users') AS in_account_users;


-- ---------------------------------------------------------------------
-- 2. Governance (PRIVILEGED): governed tags, UDFs, ABAC policies
-- ---------------------------------------------------------------------
CREATE GOVERNED TAG pii DESCRIPTION 'Personal data (GDPR). Values say which kind.'
  VALUES ('personnummer', 'name', 'financial');
CREATE GOVERNED TAG geo DESCRIPTION 'Geographic columns used for row-level scoping'
  VALUES ('region');

ALTER TABLE abac_pbi_test.crm.customers ALTER COLUMN personnummer SET TAGS ('pii' = 'personnummer');
ALTER TABLE abac_pbi_test.crm.customers ALTER COLUMN full_name    SET TAGS ('pii' = 'name');
ALTER TABLE abac_pbi_test.crm.customers ALTER COLUMN region       SET TAGS ('geo' = 'region');

CREATE OR REPLACE FUNCTION abac_pbi_test.crm.mask_personnummer(v STRING) RETURNS STRING
  COMMENT 'Full mask for personnummer' RETURN '********-****';
CREATE OR REPLACE FUNCTION abac_pbi_test.crm.mask_name_partial(v STRING) RETURNS STRING
  COMMENT 'Keeps the first letter of each name part'
  RETURN concat_ws(' ', transform(split(v, ' '), w -> concat(left(w, 1), repeat('*', length(w) - 1))));
CREATE OR REPLACE FUNCTION abac_pbi_test.crm.only_stockholm(region STRING) RETURNS BOOLEAN
  COMMENT 'Row filter: keep Stockholm rows only' RETURN region = 'Stockholm';

CREATE POLICY mask_personnummer ON CATALOG abac_pbi_test
  COMMENT 'Fully mask personnummer unless in pii_readers'
  COLUMN MASK abac_pbi_test.crm.mask_personnummer
  TO `account users` EXCEPT `pii_readers`
  FOR TABLES
  MATCH COLUMNS has_tag_value('pii', 'personnummer') AS pnr
  ON COLUMN pnr;

CREATE POLICY mask_full_name ON CATALOG abac_pbi_test
  COMMENT 'Partially mask names unless in pii_readers'
  COLUMN MASK abac_pbi_test.crm.mask_name_partial
  TO `account users` EXCEPT `pii_readers`
  FOR TABLES
  MATCH COLUMNS has_tag_value('pii', 'name') AS nm
  ON COLUMN nm;

CREATE POLICY stockholm_only ON CATALOG abac_pbi_test
  COMMENT 'Only Stockholm rows unless in pii_readers'
  ROW FILTER abac_pbi_test.crm.only_stockholm
  TO `account users` EXCEPT `pii_readers`
  FOR TABLES
  MATCH COLUMNS has_tag_value('geo', 'region') AS r
  USING COLUMNS (r);

SHOW POLICIES ON CATALOG abac_pbi_test;           -- 3 policies (4 after section 6)


-- ---------------------------------------------------------------------
-- 3. Table, as both identities
-- ---------------------------------------------------------------------
-- PRIVILEGED: 4 regions, 200 rows, 5 071 999.00 SEK, distinct_pnr = row count per region
-- RESTRICTED: Stockholm | 80 | 2 058 517.20 | distinct_pnr = 1   (mask applied before aggregation)
SELECT region, count(*) AS n, sum(revenue_sek) AS revenue_sek, count(DISTINCT personnummer) AS distinct_pnr
FROM abac_pbi_test.crm.customers GROUP BY ALL ORDER BY region;

-- PRIVILEGED: 1 | 19710907-0037 | Erik Persson | Stockholm ...
-- RESTRICTED: 1 | ********-**** | E*** P****** | Stockholm  (only Stockholm ids: 1,2,3,10,11)
SELECT customer_id, personnummer, full_name, region
FROM abac_pbi_test.crm.customers ORDER BY customer_id LIMIT 5;


-- ---------------------------------------------------------------------
-- 4. View, as both identities (policies live on the base table)
-- ---------------------------------------------------------------------
-- PRIVILEGED: 16 rows (4 regions x 4 years). RESTRICTED: 4 rows, Stockholm only, distinct_pnr = 1
SELECT region, signup_year, count(*) AS n, sum(revenue_sek) AS revenue_sek,
       count(DISTINCT personnummer) AS distinct_pnr
FROM abac_pbi_test.crm.v_customers GROUP BY ALL ORDER BY region, signup_year;

SELECT customer_id, personnummer, full_name, region, signup_year
FROM abac_pbi_test.crm.v_customers ORDER BY customer_id LIMIT 5;


-- ---------------------------------------------------------------------
-- 5. Metric views (PRIVILEGED creates, both identities query)
-- ---------------------------------------------------------------------
-- Both sources were accepted: a table and a view.
-- Raw columns used by measures are declared as fields because the Power BI
-- publish drops measures that read undeclared columns.
CREATE VIEW abac_pbi_test.crm.mv_customer_revenue
WITH METRICS
LANGUAGE YAML
COMMENT 'Customer revenue KPIs, source is the customers table'
AS $$
version: 1.1
comment: "Customer revenue KPIs, source is the customers table"
source: abac_pbi_test.crm.customers
fields:
  - name: region
    expr: region
  - name: signup_year
    expr: year(signup_date)
  - name: customer_id
    expr: customer_id
  - name: revenue_sek
    expr: revenue_sek
  - name: personnummer
    expr: personnummer
measures:
  - name: total_revenue_sek
    expr: SUM(revenue_sek)
  - name: customer_count
    expr: COUNT(customer_id)
  - name: distinct_personnummer
    expr: COUNT(DISTINCT personnummer)
  - name: max_personnummer
    expr: MAX(personnummer)
  - name: born_1990s
    expr: COUNT_IF(personnummer LIKE '199%')
$$;

CREATE VIEW abac_pbi_test.crm.mv_customer_revenue_from_view
WITH METRICS
LANGUAGE YAML
COMMENT 'Customer revenue KPIs, source is the v_customers view'
AS $$
version: 1.1
comment: "Customer revenue KPIs, source is the v_customers view"
source: abac_pbi_test.crm.v_customers
fields:
  - name: region
    expr: region
  - name: signup_year
    expr: signup_year
  - name: customer_id
    expr: customer_id
  - name: revenue_sek
    expr: revenue_sek
  - name: personnummer
    expr: personnummer
measures:
  - name: total_revenue_sek
    expr: SUM(revenue_sek)
  - name: customer_count
    expr: COUNT(customer_id)
  - name: distinct_personnummer
    expr: COUNT(DISTINCT personnummer)
  - name: max_personnummer
    expr: MAX(personnummer)
  - name: born_1990s
    expr: COUNT_IF(personnummer LIKE '199%')
$$;

GRANT SELECT ON TABLE abac_pbi_test.crm.mv_customer_revenue           TO <restricted_sp>;
GRANT SELECT ON TABLE abac_pbi_test.crm.mv_customer_revenue_from_view TO <restricted_sp>;

-- Same result from both metric views:
-- PRIVILEGED: 4 regions, e.g. Stockholm | 2 058 517.20 | 80 | 80 | 20040406-3737 | 16
-- RESTRICTED: Stockholm | 2 058 517.20 | 80 | 1 | ********-**** | 0
SELECT region,
       MEASURE(total_revenue_sek)     AS total_revenue_sek,
       MEASURE(customer_count)        AS customer_count,
       MEASURE(distinct_personnummer) AS distinct_personnummer,
       MEASURE(max_personnummer)      AS max_personnummer,
       MEASURE(born_1990s)            AS born_1990s
FROM abac_pbi_test.crm.mv_customer_revenue      -- or mv_customer_revenue_from_view
GROUP BY ALL ORDER BY region;

-- Grand total. PRIVILEGED: 5 071 999.00 | 200. RESTRICTED: 2 058 517.20 | 80
SELECT MEASURE(total_revenue_sek) AS total_revenue_sek, MEASURE(customer_count) AS customer_count
FROM abac_pbi_test.crm.mv_customer_revenue;


-- ---------------------------------------------------------------------
-- 6. ABAC directly on a metric view, and ABAC on a view (GA 2026-12-08)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION abac_pbi_test.crm.mask_financial_band(v DECIMAL(12,2)) RETURNS DECIMAL(12,2)
  COMMENT 'Bands money to the nearest 10 000 SEK' RETURN CAST(round(v, -4) AS DECIMAL(12,2));

-- 6a. Policy attached to a metric view: refused.
-- Error: INVALID_PARAMETER_VALUE.UC_ABAC_UNSUPPORTED_TABLE_TYPE
--        "ABAC policies are not supported for table type METRIC_VIEW."
CREATE POLICY mv_direct_mask ON TABLE abac_pbi_test.crm.mv_customer_revenue
  COMMENT 'Attempt: policy attached directly to a metric view'
  COLUMN MASK abac_pbi_test.crm.mask_financial_band
  TO `account users` EXCEPT `pii_readers`
  FOR TABLES
  MATCH COLUMNS has_tag_value('pii', 'financial') AS f
  ON COLUMN f;

-- 6b. Catalog policy + a governed tag on a metric view FIELD: tagging is allowed,
--     and then the metric view fails closed for everyone the policy targets,
--     even for queries that do not touch the tagged field.
SET TAG ON COLUMN abac_pbi_test.crm.mv_customer_revenue.revenue_sek pii = financial;

CREATE POLICY mask_financial ON CATALOG abac_pbi_test
  COMMENT 'Band money to nearest 10 000 SEK unless in pii_readers'
  COLUMN MASK abac_pbi_test.crm.mask_financial_band
  TO `account users` EXCEPT `pii_readers`
  FOR TABLES
  MATCH COLUMNS has_tag_value('pii', 'financial') AS f
  ON COLUMN f;

-- PRIVILEGED: works (exempt). RESTRICTED: fails with
-- [COLUMN_MASKS_FEATURE_NOT_SUPPORTED.VIEWS] Column mask policies for
-- `abac_pbi_test`.`crm`.`mv_customer_revenue` are not supported: Effective column mask
-- policies for views. The policies must be removed to proceed. SQLSTATE: 0A000
SELECT region, MEASURE(total_revenue_sek) AS total_revenue_sek
FROM abac_pbi_test.crm.mv_customer_revenue GROUP BY ALL;

-- Recovery: remove the tag from the metric view field. RESTRICTED works again (Stockholm 2 058 517.20).
UNSET TAG ON COLUMN abac_pbi_test.crm.mv_customer_revenue.revenue_sek pii;

-- 6c. ABAC on a normal view: tag a VIEW column (the base table column is not tagged).
CREATE VIEW IF NOT EXISTS abac_pbi_test.crm.v_customer_finance
COMMENT 'View whose revenue column is tagged pii=financial (view-level ABAC test)' AS
SELECT customer_id, region, year(signup_date) AS signup_year, revenue_sek
FROM abac_pbi_test.crm.customers;
SET TAG ON COLUMN abac_pbi_test.crm.v_customer_finance.revenue_sek pii = financial;
GRANT SELECT ON TABLE abac_pbi_test.crm.v_customer_finance TO <restricted_sp>;

-- PRIVILEGED: 8419.01, 16338.02, ... RESTRICTED: 10000.00, 20000.00, ... (Stockholm only)
SELECT customer_id, region, revenue_sek FROM abac_pbi_test.crm.v_customer_finance
ORDER BY customer_id LIMIT 5;

-- 6d. Metric view on that view: the view-level mask flows into the measures.
CREATE VIEW abac_pbi_test.crm.mv_customer_finance
WITH METRICS
LANGUAGE YAML
COMMENT 'Metric view on a view that has a view-level ABAC mask'
AS $$
version: 1.1
comment: "Metric view on v_customer_finance (view-level ABAC mask on revenue_sek)"
source: abac_pbi_test.crm.v_customer_finance
fields:
  - name: region
    expr: region
  - name: signup_year
    expr: signup_year
  - name: revenue_sek
    expr: revenue_sek
measures:
  - name: total_revenue_sek
    expr: SUM(revenue_sek)
  - name: customer_count
    expr: COUNT(1)
$$;
GRANT SELECT ON TABLE abac_pbi_test.crm.mv_customer_finance TO <restricted_sp>;

-- PRIVILEGED: Stockholm 2 058 517.20 (plus the other 3 regions)
-- RESTRICTED: Stockholm 2 050 000.00 | 80   (sum of banded values)
SELECT region, MEASURE(total_revenue_sek) AS total_revenue_sek, MEASURE(customer_count) AS customer_count
FROM abac_pbi_test.crm.mv_customer_finance GROUP BY ALL ORDER BY region;


-- ---------------------------------------------------------------------
-- 7. Edge cases (RESTRICTED unless noted)
-- ---------------------------------------------------------------------
-- [METRIC_VIEW_MISSING_MEASURE_FUNCTION] The usage of measure column [...] of a metric view
-- requires a MEASURE() (or AGG()) function to produce results.
SELECT * FROM abac_pbi_test.crm.mv_customer_revenue;

-- Filter on a real personnummer: 0 rows (the filter sees the masked value)
SELECT personnummer, MEASURE(customer_count) AS n
FROM abac_pbi_test.crm.mv_customer_revenue WHERE personnummer = '19710907-0037' GROUP BY ALL;

-- Group by the masked column: one bucket, ********-**** | 80 | 2 058 517.20
SELECT personnummer, MEASURE(customer_count) AS n, MEASURE(total_revenue_sek) AS rev
FROM abac_pbi_test.crm.mv_customer_revenue GROUP BY ALL;

-- Ask for another region: 0 rows
SELECT region, MEASURE(customer_count) AS n
FROM abac_pbi_test.crm.mv_customer_revenue WHERE region = 'Malmö' GROUP BY ALL;

-- Time travel fails closed:
-- [ROW_LEVEL_SECURITY_COLUMN_MASK_FEATURE_NOT_SUPPORTED.TIME_TRAVEL] Row level security policies
-- and column mask policies for `abac_pbi_test`.`crm`.`customers` are not supported: Time travel
-- for table with row level security policy and column mask policies SQLSTATE: 0A000
SELECT count(*) AS n, min(personnummer) AS pnr FROM abac_pbi_test.crm.customers VERSION AS OF 1;

-- Owner's rights vs caller's policies (PRIVILEGED revokes table access):
REVOKE SELECT ON TABLE abac_pbi_test.crm.customers FROM <restricted_sp>;
-- [INSUFFICIENT_PERMISSIONS] ... does not have SELECT on Table 'abac_pbi_test.crm.customers'.
SELECT count(*) FROM abac_pbi_test.crm.customers;
-- Still works through the view and the metric view, still filtered and masked:
-- Stockholm | 80 | ********-****   and   Stockholm | 2 058 517.20 | 1
SELECT region, count(*) AS n, min(personnummer) AS pnr FROM abac_pbi_test.crm.v_customers GROUP BY ALL;
SELECT region, MEASURE(total_revenue_sek) AS rev, MEASURE(distinct_personnummer) AS d
FROM abac_pbi_test.crm.mv_customer_revenue GROUP BY ALL;
GRANT SELECT ON TABLE abac_pbi_test.crm.customers TO <restricted_sp>;   -- PRIVILEGED, restore


-- ---------------------------------------------------------------------
-- 8. What metadata shows (PRIVILEGED unless noted)
-- ---------------------------------------------------------------------
-- Lists all 4 catalog policies for every object, metric views included,
-- whether or not a tagged column matches. RESTRICTED gets:
-- PERMISSION_DENIED: ... does not have READ METADATA on Table '...mv_customer_revenue'.
SHOW EFFECTIVE POLICIES ON TABLE abac_pbi_test.crm.mv_customer_revenue;
SHOW EFFECTIVE POLICIES ON TABLE abac_pbi_test.crm.v_customers;
DESCRIBE POLICY mask_personnummer ON CATALOG abac_pbi_test;
-- Both empty: ABAC policies do not appear here (only table-level masks/filters do)
SELECT * FROM abac_pbi_test.information_schema.column_masks;
SELECT * FROM abac_pbi_test.information_schema.row_filters;
-- No policy information in DESCRIBE output for table, view or metric view
DESCRIBE TABLE EXTENDED abac_pbi_test.crm.customers;
DESCRIBE TABLE EXTENDED abac_pbi_test.crm.mv_customer_revenue;


-- ---------------------------------------------------------------------
-- 9. Power BI (UI steps, recorded as comments; no SQL to run)
-- ---------------------------------------------------------------------
-- Publish: Catalog Explorer > mv_customer_revenue > Use with BI tools > Publish to Power BI.
--   SQL warehouse: the test warehouse (must be RUNNING, else "Please ensure that the selected
--   compute is running."). Connect to Microsoft Entra ID, then: workspace on a Fabric F2
--   capacity, "Publish new semantic model", storage mode DirectQuery, authentication OAuth.
--   Auth choices offered: OAuth, PAT. Storage choices: DirectQuery, Import.
--   Result: "Successfully published semantic model." Data source credentials were not set:
--   "Failed to test the connection to your data source. Please retry your credentials."
--
-- The generated DAX (read in the TMDL view of the semantic model):
--   total_revenue_sek     = SUM('mv_customer_revenue'[revenue_sek])
--   customer_count        = COUNT('mv_customer_revenue'[customer_id]) + 0
--   distinct_personnummer = DISTINCTCOUNTNOBLANK('mv_customer_revenue'[personnummer]) + 0
--   max_personnummer      = MAX('mv_customer_revenue'[personnummer])
--   born_1990s            = CALCULATE(COUNTROWS('mv_customer_revenue'),
--                             KEEPFILTERS(NOT(ISBLANK('mv_customer_revenue'[personnummer]))
--                             && EXACT(LEFT('mv_customer_revenue'[personnummer], 3), "199"))) + 0
--   All five fields are visible model columns, personnummer included.
--
-- DAX used for every round (Power BI REST API executeQueries, and the same fields in a table visual):
--   EVALUATE SUMMARIZECOLUMNS('mv_customer_revenue'[region],
--     "total_revenue_sek", [total_revenue_sek], "customer_count", [customer_count],
--     "distinct_personnummer", [distinct_personnummer], "max_personnummer", [max_personnummer],
--     "born_1990s", [born_1990s])
--
-- What Power BI sends to Databricks (query history, client application = PowerBI).
-- It never uses MEASURE(); it reads the metric view fields and aggregates itself:
SELECT `region`, count(`customer_id`) AS `C1`, sum(`revenue_sek`) AS `C2`,
       max(`personnummer`) AS `C3`, count(distinct(`personnummer`)) AS `C4`
FROM `abac_pbi_test`.`crm`.`mv_customer_revenue`
GROUP BY `region` LIMIT 1000001;
-- For born_1990s it first fetches the personnummer values, then filters on them:
SELECT `personnummer` FROM `abac_pbi_test`.`crm`.`mv_customer_revenue`
WHERE NOT `personnummer` IS NULL GROUP BY `personnummer` LIMIT 1000001;
--
-- Round 1: data source credential = OAuth2 as the PRIVILEGED user, SSO off.
--   Databricks runs the queries as PRIVILEGED. All 4 regions, real personnummer, total 5 071 999.00.
-- Round 2: data source credential = Basic (user name = service principal application ID,
--   password = its OAuth secret), SSO off. Report viewer is still the PRIVILEGED user.
--   Databricks runs the queries as RESTRICTED. Stockholm | 2 058 517.20 | 80 | 1 | ********-**** | 0
-- Round 3a: OAuth2 + "Report viewers can only access this data source with their own Power BI
--   identities using DirectQuery" (SSO) on. Viewer = PRIVILEGED (in pii_readers).
--   Databricks runs the queries as the viewer. All 4 regions, real personnummer.
-- Round 3b: same SSO setting, viewer removed from pii_readers (account group change).
--   See results.md for the outcome and the group-membership cache delay.


-- ---------------------------------------------------------------------
-- 10. System tables (PRIVILEGED), re-checked about 4 hours after the run
-- ---------------------------------------------------------------------
-- Lineage: customers -> mv_customer_revenue shows as TABLE -> METRIC_VIEW; view hops too.
SELECT source_table_full_name, target_table_full_name, source_type, target_type, count(*) AS n
FROM system.access.table_lineage
WHERE event_date >= current_date() - 1
  AND (source_table_full_name LIKE 'abac_pbi_test.%' OR target_table_full_name LIKE 'abac_pbi_test.%')
GROUP BY ALL ORDER BY n DESC;

-- Audit: createPolicy events, including the refused metric view attempt
-- (status 400, "INVALID_PARAMETER_VALUE: ABAC policies are not supported for table type METRIC_VIEW.")
SELECT event_time, action_name, response.status_code, response.error_message
FROM system.access.audit
WHERE event_date >= current_date() - 1 AND action_name IN ('createPolicy', 'deletePolicy', 'updatePolicy')
ORDER BY event_time;

-- Query history: which identity and client ran what on the test warehouse
SELECT executed_by, client_application, execution_status, count(*) AS n
FROM system.query.history
WHERE start_time > current_timestamp() - INTERVAL 6 HOURS AND compute.warehouse_id = '<warehouse_id>'
GROUP BY ALL ORDER BY n DESC;
