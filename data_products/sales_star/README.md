# Sales Star — data product

`SALES_DW.ANALYTICS` — a transaction-grain sales fact with customer, product and date dimensions.

Owner: **data-platform** · Contact: **data-platform@example.com** · Domain: **sales**

## What it is for

Answering revenue questions without writing joins against raw data: revenue by category, by
country, by month; customer ranking; product mix; period-over-period trend. If your question is
"how much did we sell, sliced by something", this is the right table.

If your question is about *records that failed to load*, use `DATA_QUALITY_REJECTS` instead — it is
part of this product and it is where the missing rows went.

## Who uses it

| Consumer | How |
|---|---|
| Analysts | Direct SQL against `ANALYTICS` |
| BI dashboards | Same tables; the declared PK/FK metadata lets tools infer the star automatically |
| Downstream models | `ref('fact_sales')` in dbt |
| Data quality monitoring | `DATA_QUALITY_REJECTS`, and `dbt source freshness` on the raw layer |

## What is in it

| Table | Grain | Rows | Sensitivity |
|---|---|---|---|
| `FACT_SALES` | One sales transaction | 2,823 | confidential |
| `DIM_CUSTOMERS` | One customer (current state) | 92 | **pii** — `email` |
| `DIM_PRODUCTS` | One product | 109 | internal |
| `DIM_DATES` | One calendar day, 2000→2034 | 12,784 | public |
| `SCD2_CUSTOMERS` | One customer *version* | 92 | **pii** |
| `DATA_QUALITY_REJECTS` | One refused source record | 8 | internal |

`FACT_SALES` totals **$10,032,628.85**, which matches the published total for the source dataset.
If that number moves and nobody announced a change, something is wrong.

## Where the data comes from

A public educational sales dataset, split into `customers.csv`, `products.csv` and `sales.csv`, and
landed in `SALES_DW.RAW` untransformed. In the migrated design (Section 3) those files arrive in
`gs://dataviz-506201-sales-landing/sales/` and are loaded through an external stage.

The flow is `RAW → STAGING → ANALYTICS`, all of it dbt:

- **`RAW`** — every column VARCHAR, nothing rejected, plus `_filename` / `_row_number` /
  `_loaded_at` lineage. Immutable.
- **`STAGING`** — views. `TRY_CAST` to real types, trimming, ISO 3166 country resolution, and a
  `reject_reason` column. Nothing is dropped here.
- **`ANALYTICS`** — this product. Valid rows only; everything else in `DATA_QUALITY_REJECTS`.

## Refresh

Daily. The Snowflake task DAG in `orchestration/tasks.sql` runs `COPY INTO`, then builds and tests
the whole project against a zero-copy clone, and only publishes to `ANALYTICS` if every test passed
there. A full run takes about 40 seconds at current volume — the audit build is most of it.

What that buys you as a consumer: a failing data-quality test can no longer leave bad rows in these
tables. Either the run publishes a build that passed all 23 tests, or it publishes nothing and
`ANALYTICS` keeps the previous good build. A stale table is possible; a silently wrong one is not.

Freshness expectation on the raw layer: **warn at 24h, error at 48h**, checked by
`dbt source freshness` against `_loaded_at`.

The steady-state DAG (`orchestration/tasks_upsert.sql`) MERGEs each run: the marts are incremental
models keyed on their primary key, so tables are updated in place and keep their grants, comments
and Time Travel window. The bootstrap DAG (`orchestration/tasks.sql`) is the exception — it
truncates `RAW` and passes `--full-refresh`, which replaces the marts, and is correct exactly once.
`SCD2_CUSTOMERS` accumulates under both.

## Dependencies

- **Upstream:** the three source CSVs; the GCS bucket and storage integration; `COMPUTE_WH`.
- **Internal:** `stg_*` views; the `ISO_ALPHA3` UDF in `ANALYTICS`.
- **Downstream:** anything reading `ANALYTICS`. There is no consumer registry, so assume there are
  more consumers than you know about and treat the column list as a contract.

## Known limitations

Read these before trusting a number.

- **Dimensions are Type 1.** A customer that changes country restates every prior period.
  `SCD2_CUSTOMERS` has the history if you need point-in-time correctness.
- **`DIM_PRODUCTS.price` is the current list price.** It cannot reconstruct historical revenue.
  Use `FACT_SALES.AMOUNT`, which is what was actually charged.
- **Single currency assumed.** No currency column, no FX. `amount` is USD by assertion, not by
  evidence.
- **The data is historical** — 2003-01-06 to 2005-05-31. Anything anchored to `current_date()`
  returns zero rows. Anchor to `max(date_key)` for demonstrations, and say so when you do.
- **Amounts must be positive.** Refunds and cancellations are not modelled; they would need
  negatives and a transaction-type column.
- **Rejects are quarantined, not reprocessed.** Someone has to read `DATA_QUALITY_REJECTS` and fix
  the source. There is no automatic retry.
- **Eight source rows are missing on purpose**, and reconcile exactly: 95 + 111 + 2,826 raw rows
  minus 8 rejects = 92 + 109 + 2,823 in the marts.
- **Small enough that performance tuning is meaningless.** `FACT_SALES` is one micro-partition of
  22 KB. The clustering key is correct for the shape the table grows into and does nothing today.

## Example queries

Revenue by category:

```sql
select p.category, count(*) as transactions, sum(f.amount) as revenue
from fact_sales f
join dim_products p on p.product_id = f.product_id
group by p.category
order by revenue desc;
```

Top 5 customers — aggregate before joining, so the dimension is probed 5 times rather than 2,823:

```sql
with customer_totals as (
    select customer_id, count(*) as transactions, sum(amount) as total_purchase
    from fact_sales
    group by customer_id
    order by total_purchase desc
    limit 5
)
select t.customer_id, c.name, c.country, t.transactions, t.total_purchase
from customer_totals t
join dim_customers c on c.customer_id = t.customer_id
order by t.total_purchase desc;
```

Monthly trend. Keep the reporting anchor in a CTE so it can be swapped without touching the query
body — and remember `current_date()` returns nothing against this data:

```sql
with params as (
    select (select max(date_key) from fact_sales) as as_of_date   -- or current_date()
)
select d.year, d.month, count(*) as transactions, sum(f.amount) as revenue
from fact_sales f
join dim_dates d on d.date_key = f.date_key
cross join params
where f.date_key >  dateadd(month, -12, params.as_of_date)
  and f.date_key <= params.as_of_date
group by d.year, d.month
order by d.year, d.month;
```

What failed to load, and why:

```sql
select source_file, _row_number, record_key, reject_reason
from data_quality_rejects
order by source_file, _row_number;
```

## Changing this safely

The guardrails do most of the work, so the process is short.

1. **Edit the model** in `dbt_sales/models/marts/`. Never write to `ANALYTICS` directly — the next
   build overwrites it and your change disappears with no trace.
2. **Update `marts.yml` in the same commit.** The contract is `enforced: true`, so if you change a
   column's type or drop a column without updating the YAML, the build fails immediately. That is
   the guardrail working, not an obstacle.
3. **Test against a clone**, not production:
   ```
   create database SALES_DW_DEV clone SALES_DW;   -- seconds, no storage cost
   ```
   Point `SNOWFLAKE_DATABASE` at it and run `dbt build`. Drop it when done.
4. **`dbt build` must be `ERROR=0`.** 23 tests. If one fails, it found something — do not
   `--exclude` it to get green.
5. **Deploy** a new version of the Snowflake `DBT PROJECT` object:
   ```
   snow dbt deploy SALES_DW.ANALYTICS.DBT_SALES --source dbt_sales ...
   ```
   Versions are retained, so rollback is redeploying `VERSION$n`.
6. **If something got through anyway**, Time Travel is 90 days on `ANALYTICS`:
   ```sql
   select * from fact_sales before(statement => '<the bad statement>');
   create or replace table fact_sales clone fact_sales before(statement => '<id>');
   ```

**Breaking changes** — renaming or removing a column, or changing its meaning — need announcing
before they ship. The contract protects the pipeline; it does not protect a dashboard someone built
last quarter against a column you are about to rename.
