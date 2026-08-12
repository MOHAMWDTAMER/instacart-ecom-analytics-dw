# Instacart Data Warehouse & Analytics

![SQL Server](https://img.shields.io/badge/SQL%20Server-CC2927?style=flat&logo=microsoftsqlserver&logoColor=white)
![SSIS](https://img.shields.io/badge/SSIS-ETL-blue?style=flat)
![Power BI](https://img.shields.io/badge/Power%20BI-F2C811?style=flat&logo=powerbi&logoColor=black)
![DAX](https://img.shields.io/badge/DAX-Measures-orange?style=flat)

An end-to-end data warehouse built on the [Instacart Market Basket Analysis](https://www.kaggle.com/c/instacart-market-basket-analysis) dataset (~32M order-product rows), following the Medallion architecture (Bronze → Silver → Gold), with a 4-page Power BI report on top.

## Architecture

```
CSV files ──(SSIS)──> Bronze (raw) ──(T-SQL)──> Silver (cleaned) ──(T-SQL)──> Gold (star schema) ──> Power BI
```

- **Bronze** — raw data loaded as-is from the source CSVs via SSIS, no transformations.
- **Silver** — deduplicated, NULL-handled, referential integrity enforced against parent tables.
- **Gold** — dimensional star schema (one fact table, three dimensions), ready for reporting.

## Star schema (Gold layer)

| Table | Role | Notes |
|---|---|---|
| `gold.fact_orders_products` | Fact | Grain: one row per product per order. `order_id` kept as a degenerate dimension for basket analysis. Uses a **Clustered Columnstore Index** instead of a B-Tree index, sized for 32M+ rows. |
| `gold.dim_products` | Dimension | Denormalized: product + aisle + department in one table. |
| `gold.dim_time` | Dimension | Derived from `(order_dow, order_hour_of_day)`, enriched with `day_name`, `is_weekend`, `time_of_day_bucket`. |
| `gold.dim_customers` | Dimension | One row per customer, with `total_orders`. |

## Data quality notes

Two real issues were found and fixed during the build — worth calling out because they shaped several design decisions:

1. **Bronze duplication** — `bronze.orders`, `bronze.products`, and `bronze.order_products` contained roughly double the true row count (an SSIS re-run without a truncate step). The Silver layer's `ROW_NUMBER()` dedup on the true primary key (`product_id`, `order_id`, or the `(order_id, product_id)` pair — not `product_name`) resolved this; post-Silver row counts match the published dataset exactly.
2. **`days_since_prior_order` is unreliable** — this column came back as `-1` (the Silver-layer NULL sentinel) for effectively the whole table, traced to the source data rather than the pipeline. Any metric that depended on it (e.g. "average days between orders", a days-based purchase-cycle chart) was dropped rather than shipped with silently wrong numbers, and replaced with a valid alternative built from `order_number` / `total_orders` instead.

## Power BI report

Four pages, connected to the Gold layer in Import mode, with synced slicers and a shared sidebar navigator.

### 1. Executive Summary
Top-line KPIs (orders, units sold, customers, basket size, reorder rate), order volume by day of week, sales by department, and reorder rate vs. first-to-cart rate by department.

![Executive Summary](docs/dashboard-01-executive-summary.png)

### 2. Sales & Operations
Peak order hour, busiest day, hourly order flow, products sold by time of day, and top-demand aisles.

![Sales & Operations](docs/dashboard-02-sales-operations.png)

### 3. Product Analytics
Active products, reordered units, first-to-cart volume, average cart position, anchor ("first-to-cart") products, a product retention vs. sales volume scatter, and a top-products table with in-cell reorder-rate data bars.

![Product Analytics](docs/dashboard-03-product-analytics.png)

### 4. Customer Analytics
Total customers, average orders per customer, loyal-customer share, customer segmentation (New / Regular / Loyal / VIP), reorder loyalty by department, and order-frequency distribution.

![Customer Analytics](docs/dashboard-04-customer-analytics.png)

## Key DAX measures

Base measures + ratios built on top of them:

```DAX
Total Units Sold        = COUNTROWS(fact_orders_products)
Total Reordered Units   = CALCULATE(COUNTROWS(fact_orders_products), fact_orders_products[reordered] = 1)
First To Cart Count     = CALCULATE(COUNTROWS(fact_orders_products), fact_orders_products[add_to_cart_order] = 1)
Total Orders            = DISTINCTCOUNT(fact_orders_products[order_id])
Total Customers         = DISTINCTCOUNT(dim_customers[user_id])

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
