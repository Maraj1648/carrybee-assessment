-- =====================================================================
-- CarryBee Express Ltd. | Data Analyst Technical Assessment | Task 1
-- Dialect: PostgreSQL   (tables: orders, order_logs, delivery_men, customers)
--
-- ASSUMPTIONS
-- 1. Data quality was checked: no duplicate order_id / log id, no NULLs, every
--    customer_id and delivery_man_id exists in its master table.
-- 2. order_status values: 'Delivery' = successfully delivered, 'Return', 'Lost'.
-- 3. order_delivery_date = timestamp of the FINAL status (delivered / returned / lost).
-- 4. Order aging (hours) = order_delivery_date - order_pickup_date.
-- 5. SLA limit: 24 h if pickup_city = delivery_city, else 48 h. Breach = aging > limit.
--    SLA is applied to ALL orders (Delivery, Return and Lost) because every order
--    has a pickup and a final timestamp.
-- 6. orders.delivery_city already holds the FINAL city (after any City Change),
--    so it is used for same-city / different-city SLA and for city-wise ranking.
-- 7. "Latest seven days" = the 7 calendar days ending on the date of
--    MAX(order_delivery_date), i.e. 2026-04-15 .. 2026-04-21 inclusive.
-- 8. Tenure (days) = calendar days between joining_date and MAX(order_delivery_date).
-- =====================================================================


-- ---------------------------------------------------------------------
-- Q1. DELIVERY PERFORMANCE ANALYSIS
-- ---------------------------------------------------------------------
WITH base AS (
    SELECT o.*,
           EXTRACT(EPOCH FROM (order_delivery_date - order_pickup_date)) / 3600.0 AS aging_hours,
           CASE WHEN pickup_city = delivery_city THEN 24 ELSE 48 END              AS sla_hours
    FROM orders o
),
daily AS (                                   -- return ratio for each delivery date
    SELECT order_delivery_date::date AS delivery_date,
           SUM(CASE WHEN order_status = 'Return' THEN 1 ELSE 0 END)::numeric / COUNT(*) AS daily_return_ratio
    FROM orders
    GROUP BY order_delivery_date::date
)
SELECT
    ROUND(100.0 * SUM(CASE WHEN b.order_status = 'Delivery' THEN 1 ELSE 0 END) / COUNT(*), 2) AS delivery_success_rate_pct,
    (SELECT ROUND(100 * AVG(daily_return_ratio), 2) FROM daily)                              AS avg_daily_return_ratio_pct,
    SUM(CASE WHEN b.aging_hours > b.sla_hours THEN 1 ELSE 0 END)                             AS orders_exceeding_sla,
    COUNT(*)                                                                                 AS total_orders
FROM base b;


-- ---------------------------------------------------------------------
-- Q2. REPEAT CUSTOMER ANALYSIS (latest 7 days)
-- ---------------------------------------------------------------------
WITH ref AS (
    SELECT MAX(order_delivery_date)::date AS ref_date FROM orders
),
last7 AS (
    SELECT o.customer_id, COUNT(*) AS order_count
    FROM orders o, ref
    WHERE o.order_delivery_date::date BETWEEN ref.ref_date - 6 AND ref.ref_date
    GROUP BY o.customer_id
    HAVING COUNT(*) > 1
)
-- (a) the customers and their order counts, with the total number of such customers
SELECT customer_id,
       order_count,
       COUNT(*) OVER () AS distinct_repeat_customers
FROM last7
ORDER BY order_count DESC, customer_id;


-- ---------------------------------------------------------------------
-- Q3. CUSTOMER LOCATION MISMATCH
-- Registered city = last comma-separated part of "Area, Zone, City".
-- One row per customer (a customer with several mismatching delivery cities
-- shows them in one cell, so every customer is counted only once).
-- ---------------------------------------------------------------------
SELECT c.id                                              AS customer_id,
       TRIM(SPLIT_PART(c.address, ',', 3))               AS registered_city,
       STRING_AGG(DISTINCT o.delivery_city, ', ' ORDER BY o.delivery_city) AS delivery_city
FROM customers c
JOIN orders o ON o.customer_id = c.id
WHERE o.delivery_city <> TRIM(SPLIT_PART(c.address, ',', 3))
GROUP BY c.id, c.address
ORDER BY c.id;

-- Count of such customers
SELECT COUNT(DISTINCT c.id) AS mismatched_customers
FROM customers c
JOIN orders o ON o.customer_id = c.id
WHERE o.delivery_city <> TRIM(SPLIT_PART(c.address, ',', 3));


-- ---------------------------------------------------------------------
-- Q4. TOP 3 DELIVERY MEN IN EACH DELIVERY CITY (ties at 3rd place included)
-- ---------------------------------------------------------------------
WITH delivered AS (
    SELECT o.delivery_city,
           o.delivery_man_id,
           COUNT(*) AS delivered_orders
    FROM orders o
    WHERE o.order_status = 'Delivery'
    GROUP BY o.delivery_city, o.delivery_man_id
),
ranked AS (
    SELECT d.*,
           RANK() OVER (PARTITION BY d.delivery_city ORDER BY d.delivered_orders DESC) AS rnk
    FROM delivered d
)
SELECT r.delivery_city,
       r.delivery_man_id,
       dm.name AS delivery_man_name,
       r.delivered_orders
FROM ranked r
JOIN delivery_men dm ON dm.id = r.delivery_man_id
WHERE r.rnk <= 3
ORDER BY r.delivery_city, r.delivered_orders DESC, r.delivery_man_id;


-- ---------------------------------------------------------------------
-- Q5. DELIVERY MAN PERFORMANCE (tenure > 30 days AND return ratio > 20%)
-- ---------------------------------------------------------------------
WITH ref AS (
    SELECT MAX(order_delivery_date)::date AS ref_date FROM orders
),
perf AS (
    SELECT delivery_man_id,
           COUNT(*)                                                  AS total_orders,
           SUM(CASE WHEN order_status = 'Return' THEN 1 ELSE 0 END)  AS returned_orders
    FROM orders
    GROUP BY delivery_man_id
)
SELECT dm.id                                              AS delivery_man_id,
       dm.name                                            AS delivery_man_name,
       dm.working_area,
       (ref.ref_date - dm.joining_date::date)             AS tenure_days,
       p.total_orders,
       p.returned_orders,
       ROUND(100.0 * p.returned_orders / p.total_orders, 2) AS return_ratio_pct
FROM delivery_men dm
JOIN perf p  ON p.delivery_man_id = dm.id
CROSS JOIN ref
WHERE (ref.ref_date - dm.joining_date::date) > 30
  AND 100.0 * p.returned_orders / p.total_orders > 20
ORDER BY return_ratio_pct DESC, dm.id;


-- ---------------------------------------------------------------------
-- Q6. CITY CHANGE AND SLA ANALYSIS
-- City Change event = log row whose description contains 'City Change'.
-- Reason is the text after 'Reason: ' in that description.
-- ---------------------------------------------------------------------
WITH city_change AS (
    SELECT DISTINCT ON (order_id)
           order_id,
           TRIM(SUBSTRING(description FROM 'Reason:\s*(.*)$')) AS city_change_reason
    FROM order_logs
    WHERE description ILIKE '%City Change%'
    ORDER BY order_id, log_creation_time
),
detail AS (
    SELECT o.order_id,
           cc.city_change_reason,
           o.order_status                                                          AS final_order_status,
           ROUND((EXTRACT(EPOCH FROM (o.order_delivery_date - o.order_pickup_date)) / 3600.0)::numeric, 2) AS order_aging_hours,
           CASE WHEN EXTRACT(EPOCH FROM (o.order_delivery_date - o.order_pickup_date)) / 3600.0
                     > CASE WHEN o.pickup_city = o.delivery_city THEN 24 ELSE 48 END
                THEN 'Yes' ELSE 'No' END                                           AS sla_breached
    FROM orders o
    JOIN city_change cc ON cc.order_id = o.order_id
)
SELECT * FROM detail ORDER BY order_id;

-- Q6 (final part): how many City Change orders were returned
WITH city_change AS (
    SELECT DISTINCT order_id FROM order_logs WHERE description ILIKE '%City Change%'
)
SELECT COUNT(*)                                                     AS city_change_orders,
       SUM(CASE WHEN o.order_status = 'Return' THEN 1 ELSE 0 END)   AS city_change_orders_returned
FROM orders o
JOIN city_change cc ON cc.order_id = o.order_id;
