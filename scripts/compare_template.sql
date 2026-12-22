-- Compare your dev table to prod to understand impact.
-- Paste into the BigQuery console, edit the defaults below and run it as one script.
-- Cost: the row counts read table metadata, but the differences query reads every
-- column of both tables. Set "Maximum bytes billed" in the query settings to cap it.
DECLARE dev_project STRING DEFAULT 'my-dev-project';
DECLARE dev_dataset STRING DEFAULT 'analytics_yourname';
DECLARE prod_project STRING DEFAULT 'my-prod-project';
DECLARE prod_dataset STRING DEFAULT 'analytics';
DECLARE table_name STRING DEFAULT 'fct_example';

-- Variables can't name a table directly, so the queries below are built as strings.
DECLARE dev_table STRING DEFAULT FORMAT('`%s.%s.%s`', dev_project, dev_dataset, table_name);
DECLARE prod_table STRING DEFAULT FORMAT('`%s.%s.%s`', prod_project, prod_dataset, table_name);

-- Row count comparison
EXECUTE IMMEDIATE FORMAT("""
SELECT
  (SELECT COUNT(*) FROM %s) AS prod_count,
  (SELECT COUNT(*) FROM %s) AS dev_count
""", prod_table, dev_table);

-- Differences (EXCEPT DISTINCT)
EXECUTE IMMEDIATE FORMAT("""
WITH prod AS (
  SELECT * FROM %s
),
dev AS (
  SELECT * FROM %s
)
-- BigQuery needs the parentheses to mix EXCEPT and UNION ALL.
(SELECT 'in_dev_not_in_prod' AS diff_type, * FROM dev
 EXCEPT DISTINCT
 SELECT 'in_dev_not_in_prod' AS diff_type, * FROM prod)
UNION ALL
(SELECT 'in_prod_not_in_dev' AS diff_type, * FROM prod
 EXCEPT DISTINCT
 SELECT 'in_prod_not_in_dev' AS diff_type, * FROM dev)
""", prod_table, dev_table);
