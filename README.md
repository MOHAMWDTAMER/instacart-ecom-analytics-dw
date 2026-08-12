[README.md](https://github.com/user-attachments/files/30975169/README.md)
# Instacart Data Warehouse & Analytics

![SQL Server](https://img.shields.io/badge/SQL%20Server-CC2927?style=flat&logo=microsoftsqlserver&logoColor=white)
![SSIS](https://img.shields.io/badge/SSIS-ETL-blue?style=flat)
![Power BI](https://img.shields.io/badge/Power%20BI-F2C811?style=flat&logo=powerbi&logoColor=black)
![DAX](https://img.shields.io/badge/DAX-Measures-orange?style=flat)

An end-to-end data warehouse and analytics project built on the [Instacart Market Basket Analysis](https://www.kaggle.com/c/instacart-market-basket-analysis) dataset (~3.4M orders, ~32M order-product line items). The pipeline follows the Medallion architecture (Bronze → Silver → Gold) in SQL Server, loaded via SSIS, with a 4-page Power BI report on top.

## Table of contents
- [Why this project](#why-this-project)
- [Architecture](#architecture)
- [Bronze layer](#1-bronze-layer)
- [Silver layer](#2-silver-layer)
- [Gold layer — star schema](#3-gold-layer--star-schema)
- [Design decisions and trade-offs](#design-decisions-and-trade-offs)
- [Power BI report](#power-bi-report)
- [Key DAX measures](#key-dax-measures)
- [Repository structure](#repository-structure)
- [Setup](#setup)

## Why this project

This project was built to practice the full path a raw dataset takes before it becomes a decision-ready report: landing messy source data, cleaning it, modeling it into a star schema, and exposing it through a BI layer with a proper semantic model (measures, not raw columns, driving every visual). The Instacart Market Basket Analysis dataset was chosen because it's large enough (32M+ rows) that performance decisions (indexing, grain, denormalization) actually matter, and because it's transactional retail data — a domain where reorder behavior, basket size, and product affinity are the kind of questions a real analytics team would be asked.

## Architecture

```
CSV files ──(SSIS)──> Bronze (raw) ──(T-SQL)──> Silver (cleaned) ──(T-SQL)──> Gold (star schema) ──> Power BI
```

Three layers, each with a single responsibility:

| Layer | Responsibility | What changes |
|---|---|---|
| **Bronze** | Land the source CSVs exactly as they arrive | Nothing — no transformations, no filtering. This is the audit trail. |
| **Silver** | Make the data trustworthy | Deduplication, NULL handling, referential integrity against parent tables. |
| **Gold** | Make the data queryable | Denormalized dimensional model (star schema), one fact table at a single, explicit grain. |

## 1) Bronze layer

Five tables were created in SQL Server (`bronze.aisles`, `bronze.departments`, `bronze.products`, `bronze.orders`, `bronze.order_products_prior`, `bronze.order_products_train`) and populated via an SSIS package, column-mapped directly from the source CSVs. No transformations happen here on purpose — if something looks wrong later, Bronze is the layer to check against, since it's an unmodified copy of the source.

## 2) Silver layer

Each Bronze table is cleaned into its Silver counterpart, in dependency order (independent tables first, so downstream foreign-key checks have something to validate against):

1. `departments`, `aisles` — dedup on their real ID, trim whitespace from text.
2. `products` — dedup, then filtered to only rows whose `aisle_id`/`department_id` exist in the cleaned Silver dimension tables above.
3. `orders` — dedup, NULLs in `days_since_prior_order` replaced with a `-1` sentinel (see the data-quality note below for why this column turned out not to be usable).
4. `order_products` — the `train` and `prior` splits are unioned first, then deduped on the `(order_id, product_id)` pair, then filtered to only rows whose `order_id`/`product_id` exist in the cleaned Silver `orders`/`products`.

A validation query compares Bronze vs. Silver row counts per table at the end of this layer — this is what surfaced the first real issue (below).

## 3) Gold layer — star schema

| Table | Role | Notes |
|---|---|---|
| `gold.fact_orders_products` | Fact | Grain: **one row = one product in one order.** `order_id` is kept in the fact table as a degenerate dimension (no separate `Dim_Orders`) so basket-level analysis — which products co-occur in the same order — stays possible without an extra join. |
| `gold.dim_products` | Dimension | Denormalized on purpose: product, aisle, and department are flattened into one table so Power BI only needs a single join to get full product context. |
| `gold.dim_time` | Dimension | Built from the distinct `(order_dow, order_hour_of_day)` combinations in Silver, with a surrogate `time_id`, and enriched with `day_name`, `is_weekend`, and `time_of_day_bucket` so slicers and axis labels don't need DAX to be readable. |
| `gold.dim_customers` | Dimension | One row per customer, with `total_orders` pre-aggregated. |

The fact table uses a **Clustered Columnstore Index** instead of a traditional B-Tree clustered index — the standard choice for a 32M+ row fact table, since it compresses heavily and speeds up the aggregation queries (`SUM`, `COUNT`, `AVG`) that a BI report runs constantly. Because a table can't have both a clustered B-Tree index and a Columnstore index, the primary key on the fact table was defined as `NONCLUSTERED` specifically to leave room for the Columnstore index to take the clustered slot.

## Data quality: two issues found and how they were handled

Retail source data is rarely clean, and this dataset was no exception. Two issues surfaced during the build, and both changed a design decision rather than getting silently patched over:

### Issue 1 — Bronze had roughly double the true row count

The Silver-layer validation query (Bronze count vs. Silver count, per table) showed Silver counts that were roughly **half** of Bronze for `orders`, `products`, and `order_products` — and Silver's numbers matched the dataset's publicly documented true counts exactly (e.g. 3,421,083 orders, 49,688 products). That match was the signal that Bronze itself, not the cleaning logic, was the source of the discrepancy: the SSIS package had been re-run against Bronze without a truncate step first, so each additional run appended a full duplicate copy on top of the previous load.

**Fix:** the Silver dedup logic uses `ROW_NUMBER() OVER (PARTITION BY <true primary key> ...)` — `product_id` for products, `order_id` for orders, the `(order_id, product_id)` pair for order-products — deliberately *not* `product_name` or any other non-key column, since a duplicate SSIS load produces exact duplicate rows on the real key, and deduping on the wrong column would have quietly dropped legitimately different rows instead.

### Issue 2 — `days_since_prior_order` turned out to be unusable

While building a "days between orders" customer-loyalty metric, the underlying column was `-1` (the Silver NULL sentinel) for effectively the entire `orders` table. Checking Bronze directly confirmed the same values were already `-1` at the source — the CSV import itself, not any transformation in this pipeline, is why the column is unreliable. Bronze is deliberately left untouched (no transformations, by design — see above), so this wasn't something that could be "fixed" further upstream without re-importing the source file.

**Decision:** rather than compute an average, a distribution, or any chart from a column known to be broken, `avg_days_between_orders` was dropped entirely from the Gold layer and from the Power BI report, and replaced with a metric that *is* trustworthy — order frequency and reorder rate, built from `order_number` and `total_orders`, which are populated correctly. The alternative (shipping a "days between orders" chart that would always show the same wrong number) would have looked fine on the surface and been wrong on every data point.

## Design decisions and trade-offs

A few choices worth explaining, since each one was a deliberate trade rather than a default:

- **SQL end-to-end, no Python** — the whole pipeline (cleaning, deduping, dimensional modeling) is T-SQL running inside SQL Server, rather than pulling data out into Python/pandas and back in. For a batch workload this size (32M+ rows) on a single SQL Server instance, doing the work where the data already lives avoids the round-trip cost of moving data out and back in, and keeps the stack consistent end to end.
- **Denormalized `dim_products`** — a textbook star schema might keep aisle and department as separate dimension tables with their own foreign keys. They were flattened into `dim_products` instead, because in this model they're always queried together with the product (no report ever needs "all products in an aisle" independent of a specific product context), so the extra joins would have added complexity without adding query flexibility.
- **`order_id` as a degenerate dimension** — rather than a separate `Dim_Orders` table holding just an ID, `order_id` lives directly in the fact table. It has no descriptive attributes of its own (those are already in `dim_time` and `dim_customers`), so a dimension table for it would only exist to hold a key — the definition of a degenerate dimension.
- **Grouped categories for reporting (`Department Group`, `Customer Segment`, `Order Bucket`)** — the raw `department` column has more categories than are useful to look at side-by-side on a chart, and `total_orders` is a continuous number, not a category. Rather than clutter every department-level chart with a dozen thin bars, or leave customer volume as raw numbers, these were bucketed into a small number of business-readable groups (e.g. `Department Group`: Dairy & Eggs / Produce / Snacks / Others) using `SWITCH(TRUE(), ...)` DAX logic — a standard pattern for turning a high-cardinality or continuous column into something a stakeholder can actually read on a chart legend.
- **Base measures + ratio measures, kept separate** — every DAX percentage or average (`Reorder Rate`, `First To Cart Rate`, `Avg Basket Size`, `Avg Orders per Customer`) is built as a `DIVIDE()` of two simpler counting measures (`Total Units Sold`, `Total Reordered Units`, `Total Orders`, `Total Customers`), rather than one large nested expression. This means each base measure can be reused directly elsewhere in the report without re-deriving it, and each ratio has a single, auditable source for its numerator and denominator.

## Power BI report

Four pages, connected to the Gold layer in Import mode, sharing a left sidebar navigator and synced slicers so filters carry across pages.

### 1. Executive Summary
The "10-second version" of the whole project — five top-line KPIs (orders, units sold, customers, basket size, reorder rate), order volume by day of week, sales split by department, and a side-by-side comparison of reorder rate vs. first-to-cart rate per department group. Built to answer "what's the state of the business" without needing to open any other page.

![Executive Summary](docs/dashboard-01-executive-summary.png)

### 2. Sales & Operations
An operational view: peak order hour, busiest day, the full hourly order-flow curve, product volume by time-of-day bucket, and the aisles generating the most demand. This is the page an ops or staffing decision would come from — e.g. when order volume actually peaks in a day.

![Sales & Operations](docs/dashboard-02-sales-operations.png)

### 3. Product Analytics
Product-level performance: active product count, total reordered units, first-to-cart volume, and average add-to-cart position, plus which products are most often the *first* item added to a cart ("anchor products" — a proxy for what triggers a shopping trip), a scatter of sales volume against reorder rate to spot high-performing products at a glance, and a ranked product table with in-cell reorder-rate data bars.

![Product Analytics](docs/dashboard-03-product-analytics.png)

### 4. Customer Analytics
Customer-level behavior: total shoppers, average orders per customer, and the loyal-customer share, a New/Regular/Loyal/VIP segmentation donut, reorder loyalty broken down by department group, and the distribution of customers across order-frequency buckets — the direct replacement for the days-based metric that had to be dropped (see the data-quality section above).

![Customer Analytics](docs/dashboard-04-customer-analytics.png)

## Key DAX measures

```DAX
-- Base measures
Total Units Sold        = COUNTROWS(fact_orders_products)
Total Reordered Units   = CALCULATE(COUNTROWS(fact_orders_products), fact_orders_products[reordered] = 1)
First To Cart Count     = CALCULATE(COUNTROWS(fact_orders_products), fact_orders_products[add_to_cart_order] = 1)
Total Orders            = DISTINCTCOUNT(fact_orders_products[order_id])
Total Customers         = DISTINCTCOUNT(dim_customers[user_id])

-- Ratios, built on the base measures above
Reorder Rate            = DIVIDE([Total Reordered Units], [Total Units Sold], 0)
First To Cart Rate      = DIVIDE([First To Cart Count], [Total Units Sold], 0)
Avg Orders per Customer = DIVIDE([Total Orders], [Total Customers], 0)
Avg Basket Size         = DIVIDE([Total Units Sold], [Total Orders], 0)
```

## Repository structure

```
instacart-data-warehouse/
├── README.md
├── .gitignore
├── sql/
│   └── instacart.sql              -- full Bronze → Silver → Gold build script
├── ssis/
│   ├── Instacart.slnx             -- SSIS solution
│   └── Instacart/                 -- SSIS project (.dtproj + packages)
├── power-bi/
│   └── Instacart_report.pbix
└── docs/
    ├── dashboard-01-executive-summary.png
    ├── dashboard-02-sales-operations.png
    ├── dashboard-03-product-analytics.png
    └── dashboard-04-customer-analytics.png
```

## Tech stack

SQL Server · T-SQL · SSIS · Power BI · DAX

## Setup

1. Run `sql/instacart.sql` against a fresh SQL Server instance — it creates the `InstacartDW` database and the `bronze` / `silver` / `gold` schemas, then builds all layers in order.
2. Import the source CSVs into the `bronze` tables (via the SSIS project in `ssis/`, or any bulk-insert method).
3. Re-run the Silver and Gold sections of the script (or the whole file — it's idempotent).
4. Open `power-bi/Instacart_report.pbix`, point the SQL Server connection at your instance, and refresh.

## Data source

[Instacart Market Basket Analysis](https://www.kaggle.com/c/instacart-market-basket-analysis) (Kaggle) — "The Instacart Online Grocery Shopping Dataset 2017", used here for portfolio purposes.
