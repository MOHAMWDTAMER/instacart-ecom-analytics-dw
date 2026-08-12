
-- ==========================================
-- 1. Database & Schema Initialization
-- ==========================================
IF NOT EXISTS(SELECT 1 FROM sys.databases WHERE name='InstacartDW')
BEGIN
    CREATE DATABASE InstacartDW;
END
GO

USE InstacartDW;
GO

IF NOT EXISTS(SELECT 1 FROM sys.schemas WHERE name='bronze') EXEC('CREATE SCHEMA bronze');
GO
IF NOT EXISTS(SELECT 1 FROM sys.schemas WHERE name='silver') EXEC('CREATE SCHEMA silver');
GO
IF NOT EXISTS(SELECT 1 FROM sys.schemas WHERE name='gold')   EXEC('CREATE SCHEMA gold');
GO

-- ==========================================
-- 2. Bronze Layer Definition
-- ==========================================
DROP TABLE IF EXISTS bronze.aisles;
CREATE TABLE bronze.aisles(
    aisle_id INT,
    aisle NVARCHAR(100)
);
GO 

DROP TABLE IF EXISTS bronze.departments;
CREATE TABLE bronze.departments(
    department_id INT,
    department NVARCHAR(100)
);
GO 

DROP TABLE IF EXISTS bronze.products;
CREATE TABLE bronze.products(
    product_id INT,
    product_name NVARCHAR(1000),
    aisle_id INT,
    department_id INT
);
GO

DROP TABLE IF EXISTS bronze.orders;
CREATE TABLE bronze.orders(
    order_id INT,
    user_id INT,
    eval_set NVARCHAR(20),
    order_number INT,
    order_dow INT,
    order_hour_of_day INT,
    days_since_prior_order FLOAT
);
GO

DROP TABLE IF EXISTS bronze.order_products_prior;
CREATE TABLE bronze.order_products_prior(
    order_id INT,
    product_id INT,
    add_to_cart_order INT,
    reordered INT
);
GO

DROP TABLE IF EXISTS bronze.order_products_train;
CREATE TABLE bronze.order_products_train(
    order_id INT,
    product_id INT,
    add_to_cart_order INT,
    reordered INT
);
GO

-- ==========================================
-- 3. Silver Layer Processing
-- ==========================================

-- Silver Departments
IF OBJECT_ID('silver.departments','U') IS NOT NULL DROP TABLE silver.departments;
SELECT DISTINCT
    department_id,
    LTRIM(RTRIM(department)) AS department
INTO silver.departments
FROM bronze.departments
WHERE department_id IS NOT NULL;

ALTER TABLE silver.departments ALTER COLUMN department_id INT NOT NULL;
ALTER TABLE silver.departments ADD CONSTRAINT PK_silver_departments PRIMARY KEY (department_id);
GO

-- Silver Aisles
IF OBJECT_ID('silver.aisles','U') IS NOT NULL DROP TABLE silver.aisles;
SELECT DISTINCT 
    aisle_id,
    LTRIM(RTRIM(aisle)) AS aisle 
INTO silver.aisles
FROM bronze.aisles
WHERE aisle_id IS NOT NULL;

ALTER TABLE silver.aisles ALTER COLUMN aisle_id INT NOT NULL;
ALTER TABLE silver.aisles ADD CONSTRAINT PK_silver_aisles PRIMARY KEY (aisle_id);
GO

-- Silver Products
IF OBJECT_ID('silver.products','U') IS NOT NULL DROP TABLE silver.products;
WITH DEDUPED AS (
    SELECT *, ROW_NUMBER() OVER(PARTITION BY product_id ORDER BY product_id) AS RN
    FROM bronze.products
    WHERE product_id IS NOT NULL
)
SELECT 
    product_id,
    LTRIM(RTRIM(product_name)) AS product_name,
    aisle_id,
    department_id
INTO silver.products
FROM DEDUPED
WHERE RN = 1	
  AND aisle_id IN (SELECT aisle_id FROM silver.aisles)
  AND department_id IN (SELECT department_id FROM silver.departments);

ALTER TABLE silver.products ALTER COLUMN product_id INT NOT NULL;
ALTER TABLE silver.products ADD CONSTRAINT PK_silver_products PRIMARY KEY (product_id);
ALTER TABLE silver.products ADD CONSTRAINT FK_products_aisle FOREIGN KEY(aisle_id) REFERENCES silver.aisles(aisle_id);
ALTER TABLE silver.products ADD CONSTRAINT FK_products_department FOREIGN KEY(department_id) REFERENCES silver.departments(department_id);
GO

-- Silver Orders (Fixed Column Name Bug)
IF OBJECT_ID('silver.orders','U') IS NOT NULL DROP TABLE silver.orders;
WITH DEDUPD AS (
    SELECT *, ROW_NUMBER() OVER(PARTITION BY order_id ORDER BY order_id) AS RN
    FROM bronze.orders 
    WHERE order_id IS NOT NULL AND user_id IS NOT NULL
)
SELECT
    order_id,
    user_id,
    eval_set,
    order_number,
    order_dow,
    order_hour_of_day,
    ISNULL(days_since_prior_order, -1) AS days_since_prior_order
INTO silver.orders
FROM DEDUPD
WHERE RN = 1;

ALTER TABLE silver.orders ALTER COLUMN order_id INT NOT NULL;
ALTER TABLE silver.orders ADD CONSTRAINT PK_silver_orders PRIMARY KEY(order_id);
GO

-- Silver Order Products (Combines Train & Prior if needed)
IF OBJECT_ID('silver.order_products','U') IS NOT NULL DROP TABLE silver.order_products;

WITH COMBINED_ORDERS AS (
    SELECT * FROM bronze.order_products_train
    UNION ALL
    SELECT * FROM bronze.order_products_prior
),
DEDUPD AS (
    SELECT *, ROW_NUMBER() OVER(PARTITION BY order_id, product_id ORDER BY order_id) AS RN
    FROM COMBINED_ORDERS
    WHERE order_id IS NOT NULL AND product_id IS NOT NULL
)
SELECT 
    order_id,
    product_id,
    add_to_cart_order,
    reordered
INTO silver.order_products
FROM DEDUPD
WHERE RN = 1 
  AND order_id IN (SELECT order_id FROM silver.orders)
  AND product_id IN (SELECT product_id FROM silver.products);

ALTER TABLE silver.order_products ALTER COLUMN order_id INT NOT NULL; 
ALTER TABLE silver.order_products ALTER COLUMN product_id INT NOT NULL;
ALTER TABLE silver.order_products ADD CONSTRAINT PK_silver_orderproducts PRIMARY KEY(order_id, product_id);
ALTER TABLE silver.order_products ADD CONSTRAINT FK_orderproducts_order FOREIGN KEY(order_id) REFERENCES silver.orders(order_id);
ALTER TABLE silver.order_products ADD CONSTRAINT FK_orderproducts_product FOREIGN KEY(product_id) REFERENCES silver.products(product_id);
GO

-- Silver Data Quality Validation Audit
SELECT 'departments' AS table_name, (SELECT COUNT(*) FROM bronze.departments) AS bronze_counts, (SELECT COUNT(*) FROM silver.departments) AS silver_counts
UNION ALL
SELECT 'aisles', (SELECT COUNT(*) FROM bronze.aisles), (SELECT COUNT(*) FROM silver.aisles)
UNION ALL
SELECT 'order_products', (SELECT COUNT(*) FROM bronze.order_products_train) + (SELECT COUNT(*) FROM bronze.order_products_prior), (SELECT COUNT(*) FROM silver.order_products)
UNION ALL
SELECT 'orders', (SELECT COUNT(*) FROM bronze.orders), (SELECT COUNT(*) FROM silver.orders)
UNION ALL
SELECT 'products', (SELECT COUNT(*) FROM bronze.products), (SELECT COUNT(*) FROM silver.products);
GO

-- ==========================================
-- 4. Gold Layer (Dimensional Modeling)
-- ==========================================

-- Dim Products
IF OBJECT_ID('gold.dim_products','U') IS NOT NULL DROP TABLE gold.dim_products;
SELECT 
    p.product_id,
    p.product_name,
    a.aisle,
    d.department
INTO gold.dim_products
FROM silver.products p
JOIN silver.aisles a ON p.aisle_id = a.aisle_id
JOIN silver.departments d ON p.department_id = d.department_id;

ALTER TABLE gold.dim_products ALTER COLUMN product_id INT NOT NULL;
ALTER TABLE gold.dim_products ADD CONSTRAINT PK_dim_products PRIMARY KEY(product_id);
GO

-- Dim Time
IF OBJECT_ID('gold.dim_time','U') IS NOT NULL DROP TABLE gold.dim_time;

SELECT DISTINCT order_dow, order_hour_of_day
INTO #DISTINCTTIME
FROM silver.orders;

SELECT
    CAST(ROW_NUMBER() OVER(ORDER BY order_dow, order_hour_of_day) AS INT) AS time_id,
    order_dow,
    order_hour_of_day,
    CASE order_dow
        WHEN 0 THEN 'Sunday'
        WHEN 1 THEN 'Monday'
        WHEN 2 THEN 'Tuesday'
        WHEN 3 THEN 'Wednesday'
        WHEN 4 THEN 'Thursday'
        WHEN 5 THEN 'Friday'
        WHEN 6 THEN 'Saturday'
    END AS day_name,
    CASE WHEN order_dow IN (0,6) THEN 1 ELSE 0 END AS is_weekend,
    CASE 
        WHEN order_hour_of_day BETWEEN 6 AND 11 THEN 'Morning'
        WHEN order_hour_of_day BETWEEN 12 AND 16 THEN 'Afternoon'
        WHEN order_hour_of_day BETWEEN 17 AND 21 THEN 'Evening'
        ELSE 'Night' 
    END AS time_of_day_bucket
INTO gold.dim_time
FROM #DISTINCTTIME;

ALTER TABLE gold.dim_time ALTER COLUMN time_id INT NOT NULL;
ALTER TABLE gold.dim_time ADD CONSTRAINT PK_dim_time PRIMARY KEY(time_id);
DROP TABLE #DISTINCTTIME;
GO

-- Dim Customers
IF OBJECT_ID('gold.dim_customers','U') IS NOT NULL DROP TABLE gold.dim_customers;
SELECT
    user_id,
    COUNT(*) AS total_orders
INTO gold.dim_customers
FROM silver.orders
WHERE user_id IS NOT NULL
GROUP BY user_id;

ALTER TABLE gold.dim_customers ALTER COLUMN user_id INT NOT NULL;
ALTER TABLE gold.dim_customers ADD CONSTRAINT PK_dim_customers PRIMARY KEY (user_id);
GO

-- Fact Orders Products
IF OBJECT_ID('gold.fact_orders_products','U') IS NOT NULL DROP TABLE gold.fact_orders_products;
SELECT 
    op.order_id,
    op.product_id,
    o.user_id,
    t.time_id,
    op.add_to_cart_order,
    op.reordered,
    o.order_number,
    o.days_since_prior_order
INTO gold.fact_orders_products
FROM silver.order_products op
JOIN silver.orders o ON op.order_id = o.order_id
JOIN gold.dim_time t ON o.order_dow = t.order_dow AND o.order_hour_of_day = t.order_hour_of_day;

ALTER TABLE gold.fact_orders_products ALTER COLUMN order_id INT NOT NULL;
ALTER TABLE gold.fact_orders_products ALTER COLUMN product_id INT NOT NULL;
ALTER TABLE gold.fact_orders_products ALTER COLUMN user_id INT NOT NULL;
ALTER TABLE gold.fact_orders_products ALTER COLUMN time_id INT NOT NULL;

ALTER TABLE gold.fact_orders_products ADD CONSTRAINT PK_fact_orders_products PRIMARY KEY NONCLUSTERED (order_id, product_id);
ALTER TABLE gold.fact_orders_products ADD CONSTRAINT FK_Fact_Product  FOREIGN KEY (product_id) REFERENCES gold.dim_products(product_id);
ALTER TABLE gold.fact_orders_products ADD CONSTRAINT FK_Fact_Customer FOREIGN KEY (user_id)    REFERENCES gold.dim_customers(user_id);
ALTER TABLE gold.fact_orders_products ADD CONSTRAINT FK_Fact_Time     FOREIGN KEY (time_id)    REFERENCES gold.dim_time(time_id);
GO

-- Columnstore Index Optimization
CREATE CLUSTERED COLUMNSTORE INDEX CCI_fact_orders_products ON gold.fact_orders_products;
GO

-- Gold Layer Final Validation Audit
SELECT 'dim_products' AS table_name, COUNT(*) AS row_count FROM gold.dim_products
UNION ALL
SELECT 'dim_time', COUNT(*) FROM gold.dim_time
UNION ALL
SELECT 'dim_customers', COUNT(*) FROM gold.dim_customers
UNION ALL
SELECT 'fact_orders_products', COUNT(*) FROM gold.fact_orders_products;