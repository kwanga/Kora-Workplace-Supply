-- =====================================================================
-- Kora 2025 | Project 1: Sales demand and cancellations
-- PostgreSQL. Data: CadencePlus Solutions Kora free starter (synthetic, NGN).
-- Snapshot date: 31 Dec 2025.
--
-- The decision: where should the Commercial Manager put account
-- management attention next quarter? How much demand survives
-- cancellation, and where are discounts highest?
--
-- Running this file in pgAdmin:
--   1. Connect to the kora_starter database.
--   2. Highlight one section and press F5. With nothing highlighted,
--      F5 runs the whole file.
-- =====================================================================

SET search_path TO kora, public;


-- =====================================================================
-- SECTION 1: DATA QUALITY CHECKS
-- These checks show that the data loaded completely and agrees with
-- itself before any analysis starts. Every row should read OK. Rows
-- marked INFO are background facts for the methodology page.
-- =====================================================================

SELECT check_name,
       result,
       expected,
       CASE WHEN expected = 'info' THEN 'INFO'
            WHEN result = expected THEN 'OK'
            ELSE 'CHECK' END AS status
FROM (
    -- Row counts against the control totals in the project guide
    SELECT 1 AS n, 'Row count: regions' AS check_name, (SELECT COUNT(*) FROM kora.regions)::text AS result, '6' AS expected
    UNION ALL SELECT 2,  'Row count: branches',    (SELECT COUNT(*) FROM kora.branches)::text,    '6'
    UNION ALL SELECT 3,  'Row count: customers',   (SELECT COUNT(*) FROM kora.customers)::text,   '1100'
    UNION ALL SELECT 4,  'Row count: products',    (SELECT COUNT(*) FROM kora.products)::text,    '54'
    UNION ALL SELECT 5,  'Row count: orders',      (SELECT COUNT(*) FROM kora.orders)::text,      '6001'
    UNION ALL SELECT 6,  'Row count: order_lines', (SELECT COUNT(*) FROM kora.order_lines)::text, '15491'
    UNION ALL SELECT 7,  'Row count: deliveries',  (SELECT COUNT(*) FROM kora.deliveries)::text,  '6408'
    -- Control total: net value of all orders, cancelled ones included
    UNION ALL SELECT 8,  'All-order net value (NGN)', (SELECT SUM(net_order_value_ngn) FROM kora.order_lines)::text, '17713266033.00'
    -- The money columns agree with each other
    UNION ALL SELECT 9,  'Lines where gross - discount <> net',
        (SELECT COUNT(*) FROM kora.order_lines
          WHERE ROUND(gross_order_value_ngn - discount_value_ngn, 2) <> net_order_value_ngn)::text, '0'
    UNION ALL SELECT 10, 'Lines where quantity x list price <> gross',
        (SELECT COUNT(*) FROM kora.order_lines
          WHERE ROUND(ordered_quantity * list_unit_price_ngn, 2) <> gross_order_value_ngn)::text, '0'
    UNION ALL SELECT 11, 'Lines with zero/negative quantity or net value',
        (SELECT COUNT(*) FROM kora.order_lines
          WHERE ordered_quantity <= 0 OR net_order_value_ngn <= 0)::text, '0'
    -- Dates make sense
    UNION ALL SELECT 12, 'Orders placed outside 2025',
        (SELECT COUNT(*) FROM kora.orders
          WHERE order_date NOT BETWEEN '2025-01-01' AND '2025-12-31')::text, '0'
    UNION ALL SELECT 13, 'Orders promised before they were placed',
        (SELECT COUNT(*) FROM kora.orders WHERE promised_delivery_date < order_date)::text, '0'
    -- A cancellation reason appears only on cancelled orders
    UNION ALL SELECT 14, 'Cancelled orders with no reason',
        (SELECT COUNT(*) FROM kora.orders
          WHERE status = 'Cancelled' AND cancellation_reason IS NULL)::text, '0'
    UNION ALL SELECT 15, 'Non-cancelled orders with a reason',
        (SELECT COUNT(*) FROM kora.orders
          WHERE status <> 'Cancelled' AND cancellation_reason IS NOT NULL)::text, '0'
    -- Parents with no children (background for the report, not errors)
    UNION ALL SELECT 16, 'Orders with no order lines',
        (SELECT COUNT(*) FROM kora.orders o
           LEFT JOIN kora.order_lines ol ON ol.order_id = o.order_id
          WHERE ol.order_id IS NULL)::text, '0'
    UNION ALL SELECT 17, 'Customers with no 2025 orders',
        (SELECT COUNT(*) FROM kora.customers c
           LEFT JOIN kora.orders o ON o.customer_id = c.customer_id
          WHERE o.order_id IS NULL)::text, 'info'
    UNION ALL SELECT 18, 'Orders with no delivery rows',
        (SELECT COUNT(*) FROM kora.orders o
           LEFT JOIN kora.deliveries d ON d.order_id = o.order_id
          WHERE d.order_id IS NULL)::text, 'info'
) AS checks
ORDER BY n;


-- =====================================================================
-- SECTION 2: BASE VIEW (one row per order)
-- Joining orders to order_lines repeats each order once per line, so
-- COUNT(*) after that join counts lines, not orders. This view adds up
-- the lines for each order first, giving one row per order, so later
-- queries can count orders safely. It also loads cleanly into Power BI.
-- The raw tables are not changed.
-- =====================================================================

CREATE OR REPLACE VIEW kora.v_order_summary AS
SELECT o.order_id,
       o.order_date,
       DATE_TRUNC('month', o.order_date)::date AS order_month,
       o.customer_id,
       o.branch_id,
       o.channel,
       o.status,
       (o.status = 'Cancelled')                AS is_cancelled,
       o.cancellation_reason,
       COUNT(ol.order_line_id)                 AS line_count,
       SUM(ol.ordered_quantity)                AS units_requested,
       SUM(ol.gross_order_value_ngn)           AS gross_value_ngn,
       SUM(ol.discount_value_ngn)              AS discount_value_ngn,
       SUM(ol.net_order_value_ngn)             AS net_value_ngn
FROM kora.orders o
JOIN kora.order_lines ol ON ol.order_id = o.order_id
GROUP BY o.order_id;

-- Check the view: it should return 6001 orders and 17713266033.00
SELECT COUNT(*) AS orders, SUM(net_value_ngn) AS all_order_value_ngn
FROM kora.v_order_summary;


-- =====================================================================
-- SECTION 3: THE GUIDE'S QUESTIONS
-- Measure definitions, from the project guide:
--   All order value          = SUM(net_order_value_ngn), every status
--   Non-cancelled value      = the same sum, leaving out status 'Cancelled'
--   Cancelled value          = value on orders with status 'Cancelled'
--   Cancellation rate        = cancelled orders / all orders placed
--   Weighted discount rate   = SUM(discount_value_ngn) / SUM(gross_order_value_ngn)
--   Avg non-cancelled order  = non-cancelled value / number of non-cancelled orders
-- =====================================================================

-- ---------------------------------------------------------------------
-- MEASURES: each project measure as its own script, for the whole year.
-- All of them read from v_order_summary, so each order is counted once.
-- Later questions reuse these same measures, split by month, category,
-- branch and so on.
-- ---------------------------------------------------------------------

-- MEASURE 1: Orders placed
-- Number of orders placed in 2025, any status. The view has one row per
-- order, so COUNT(*) counts orders. Counting from order_lines would
-- count lines instead (15491).
SELECT COUNT(*) AS orders_placed
FROM kora.v_order_summary;

-- Cross-check: the raw orders table should give the same number.
SELECT COUNT(*) AS orders_in_raw_table
FROM kora.orders;


-- MEASURE 2: All order value
-- Net value of every order, cancelled ones included. This is the
-- import control total from the project guide.
SELECT SUM(net_value_ngn) AS all_order_value_ngn
FROM kora.v_order_summary;


-- MEASURE 3: Cancelled order value
-- Net value on orders with status 'Cancelled' at the snapshot.
SELECT SUM(net_value_ngn) AS cancelled_order_value_ngn
FROM kora.v_order_summary
WHERE is_cancelled;


-- MEASURE 4: Non-cancelled order value
-- Demand that survived cancellation (Delivered, Partially delivered and
-- Pending). This is not invoiced sales, revenue, cash or profit.
SELECT SUM(net_value_ngn) AS non_cancelled_order_value_ngn
FROM kora.v_order_summary
WHERE NOT is_cancelled;

-- Cross-check: cancelled plus non-cancelled should equal all order value.
SELECT SUM(net_value_ngn) FILTER (WHERE is_cancelled)
     + SUM(net_value_ngn) FILTER (WHERE NOT is_cancelled)
     = SUM(net_value_ngn) AS value_adds_up
FROM kora.v_order_summary;


-- MEASURE 5: Cancellation rate
-- Cancelled orders divided by ALL orders placed. The bottom of the
-- fraction is every order, not just the non-cancelled ones.
SELECT COUNT(*) FILTER (WHERE is_cancelled)  AS cancelled_orders,
       COUNT(*)                              AS orders_placed,
       ROUND(100.0 * COUNT(*) FILTER (WHERE is_cancelled)
             / COUNT(*), 2)                  AS cancellation_rate_pct
FROM kora.v_order_summary;


-- MEASURE 6: Weighted discount rate
-- Total discount divided by total gross value, on non-cancelled orders.
-- Both sides use the same orders. Larger orders count for more, which is
-- why this differs from the average of the line discount percentages.
SELECT SUM(discount_value_ngn)  AS total_discount_ngn,
       SUM(gross_value_ngn)     AS total_gross_ngn,
       ROUND(100.0 * SUM(discount_value_ngn)
             / SUM(gross_value_ngn), 2) AS weighted_discount_rate_pct
FROM kora.v_order_summary
WHERE NOT is_cancelled;


-- MEASURE 7: Average non-cancelled order value
-- Non-cancelled value divided by the number of non-cancelled orders.
-- Divided by orders, not by lines.
SELECT COUNT(*)                          AS non_cancelled_orders,
       SUM(net_value_ngn)                AS non_cancelled_order_value_ngn,
       ROUND(SUM(net_value_ngn) / COUNT(*), 2) AS avg_non_cancelled_order_ngn
FROM kora.v_order_summary
WHERE NOT is_cancelled;


-- ---------------------------------------------------------------------
-- Q1: Orders per month, with all, cancelled and non-cancelled value
-- FILTER lets one query give several sums, each with its own condition.
-- ---------------------------------------------------------------------
SELECT order_month,
       COUNT(*)                                                AS orders_placed,
       SUM(net_value_ngn)                                      AS all_order_value_ngn,
       SUM(net_value_ngn) FILTER (WHERE is_cancelled)          AS cancelled_value_ngn,
       SUM(net_value_ngn) FILTER (WHERE NOT is_cancelled)      AS non_cancelled_value_ngn
FROM kora.v_order_summary
GROUP BY order_month
ORDER BY order_month;

-- Q1 tie-out: the twelve months should add up to the control totals.
SELECT SUM(orders_placed)        AS orders_all_months,
       SUM(all_order_value_ngn)  AS value_all_months_ngn
FROM (
    SELECT order_month,
           COUNT(*)           AS orders_placed,
           SUM(net_value_ngn) AS all_order_value_ngn
    FROM kora.v_order_summary
    GROUP BY order_month
) AS monthly;

-- ---------------------------------------------------------------------
-- Q2: Top three categories by non-cancelled value, then by units requested
-- Categories are sold in different units (Each and Pack), so unit counts
-- can't be compared directly across categories. The units_sold_in column
-- is there to show that. The query returns every category with both
-- ranks, so a change in the top three is easy to see.
-- ---------------------------------------------------------------------
WITH category_totals AS (
    SELECT p.category,
           STRING_AGG(DISTINCT p.unit_of_measure, ', ')  AS units_sold_in,
           SUM(ol.net_order_value_ngn)                   AS non_cancelled_value_ngn,
           SUM(ol.ordered_quantity)                      AS units_requested
    FROM kora.order_lines ol
    JOIN kora.v_order_summary o ON o.order_id   = ol.order_id
    JOIN kora.products p        ON p.product_id = ol.product_id
    WHERE NOT o.is_cancelled
    GROUP BY p.category
)
SELECT category,
       units_sold_in,
       non_cancelled_value_ngn,
       RANK() OVER (ORDER BY non_cancelled_value_ngn DESC) AS rank_by_value,
       units_requested,
       RANK() OVER (ORDER BY units_requested DESC)         AS rank_by_units
FROM category_totals
ORDER BY rank_by_value;


-- ---------------------------------------------------------------------
-- Q3: Branches with the highest cancellation rate
-- The cancelled count, total orders, rate and cancelled value are shown
-- together. A high rate on a small branch can mislead, and a branch with
-- the most cancellations may simply be the busiest one.
-- ---------------------------------------------------------------------
SELECT b.branch_name,
       COUNT(*)                                       AS orders_placed,
       COUNT(*) FILTER (WHERE o.is_cancelled)         AS cancelled_orders,
       ROUND(100.0 * COUNT(*) FILTER (WHERE o.is_cancelled)
             / COUNT(*), 2)                           AS cancellation_rate_pct,
       SUM(o.net_value_ngn) FILTER (WHERE o.is_cancelled) AS cancelled_value_ngn,
       RANK() OVER (ORDER BY COUNT(*) FILTER (WHERE o.is_cancelled) DESC) AS rank_by_count,
       RANK() OVER (ORDER BY COUNT(*) FILTER (WHERE o.is_cancelled)::numeric
                             / COUNT(*) DESC)         AS rank_by_rate
FROM kora.v_order_summary o
JOIN kora.branches b ON b.branch_id = o.branch_id
GROUP BY b.branch_name
ORDER BY rank_by_rate;


-- ---------------------------------------------------------------------
-- Q4: Weighted discount rate by category, non-cancelled orders only
-- The weighted rate is SUM(discount) / SUM(gross). The simple average of
-- the line discount percentages is shown next to it. The two differ
-- because larger lines carry bigger discounts, and the plain average
-- gives a small line the same say as a large one.
-- ---------------------------------------------------------------------
SELECT p.category,
       SUM(ol.discount_value_ngn)                          AS total_discount_ngn,
       SUM(ol.gross_order_value_ngn)                       AS total_gross_ngn,
       ROUND(100.0 * SUM(ol.discount_value_ngn)
             / SUM(ol.gross_order_value_ngn), 2)           AS weighted_discount_rate_pct,
       ROUND(AVG(ol.discount_percent), 2)                  AS simple_avg_discount_pct
FROM kora.order_lines ol
JOIN kora.v_order_summary o ON o.order_id   = ol.order_id
JOIN kora.products p        ON p.product_id = ol.product_id
WHERE NOT o.is_cancelled
GROUP BY p.category
ORDER BY weighted_discount_rate_pct DESC;


-- ---------------------------------------------------------------------
-- Q5: Customer region vs fulfilling branch region
-- The customer's region and the branch's region come from different
-- tables, so regions is joined twice (cr = customer region, br = branch
-- region). A region mismatch means the order was fulfilled by a branch
-- in a different region from the customer.
-- ---------------------------------------------------------------------

-- Q5a: Orders where the regions match and where they differ
SELECT CASE WHEN c.region_id = b.region_id THEN 'Same region'
            ELSE 'Different region' END                 AS customer_vs_branch_region,
       COUNT(*)                                         AS orders_placed,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 1) AS pct_of_orders,
       SUM(o.net_value_ngn) FILTER (WHERE NOT o.is_cancelled) AS non_cancelled_value_ngn,
       ROUND(100.0 * COUNT(*) FILTER (WHERE o.is_cancelled)
             / COUNT(*), 2)                             AS cancellation_rate_pct,
       ROUND(100.0 * SUM(o.discount_value_ngn) FILTER (WHERE NOT o.is_cancelled)
             / SUM(o.gross_value_ngn) FILTER (WHERE NOT o.is_cancelled), 2)
                                                        AS weighted_discount_rate_pct
FROM kora.v_order_summary o
JOIN kora.customers c ON c.customer_id = o.customer_id
JOIN kora.branches  b ON b.branch_id   = o.branch_id
GROUP BY 1
ORDER BY 1;

-- Q5b: Which customer regions are served by which branch regions
SELECT cr.region_name  AS customer_region,
       br.region_name  AS branch_region,
       COUNT(*)        AS orders_placed
FROM kora.v_order_summary o
JOIN kora.customers c  ON c.customer_id = o.customer_id
JOIN kora.branches  b  ON b.branch_id   = o.branch_id
JOIN kora.regions   cr ON cr.region_id  = c.region_id
JOIN kora.regions   br ON br.region_id  = b.region_id
GROUP BY cr.region_name, br.region_name
ORDER BY cr.region_name, orders_placed DESC;

-- Q5c: Customers with no 2025 orders, by region
-- The customer list is a snapshot, so some customers never ordered in 2025.
SELECT r.region_name,
       COUNT(*) AS customers_with_no_2025_orders
FROM kora.customers c
JOIN kora.regions r ON r.region_id = c.region_id
LEFT JOIN kora.orders o ON o.customer_id = c.customer_id
WHERE o.order_id IS NULL
GROUP BY r.region_name
ORDER BY customers_with_no_2025_orders DESC;

-- Q5c tie-out: the 14 customers with no orders, counted three ways.
-- The three counts should agree, and customers in the table less customers
-- with orders should give the same number. Joining to regions in Q5c would
-- drop any customer with no region, so the second count checks for that.
SELECT (SELECT COUNT(*) FROM kora.customers)                             AS customers_in_table,
       (SELECT COUNT(DISTINCT customer_id) FROM kora.orders)             AS customers_with_orders,
       (SELECT COUNT(*) FROM kora.customers)
         - (SELECT COUNT(DISTINCT customer_id) FROM kora.orders)         AS table_minus_with_orders,
       (SELECT COUNT(*)
          FROM kora.customers c
          LEFT JOIN kora.orders o ON o.customer_id = c.customer_id
         WHERE o.order_id IS NULL)                                       AS no_orders_without_regions_join,
       (SELECT COUNT(*)
          FROM kora.customers c
          JOIN kora.regions r ON r.region_id = c.region_id
          LEFT JOIN kora.orders o ON o.customer_id = c.customer_id
         WHERE o.order_id IS NULL)                                       AS no_orders_with_regions_join_q5c,
       (SELECT COUNT(*)
          FROM kora.customers c
         WHERE NOT EXISTS (SELECT 1 FROM kora.orders o
                            WHERE o.customer_id = c.customer_id))        AS no_orders_not_exists;


-- ---------------------------------------------------------------------
-- Q6: Recommendations, limitations and data to request
-- Written in the report, not in SQL.
-- ---------------------------------------------------------------------


-- =====================================================================
-- SECTION 4: EXTRA QUESTIONS (added for a fuller picture)
-- Extra 1: who drives the demand. Extra 2: why orders get cancelled.
-- Extra 3: whether discounting helps.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Extra 1: How concentrated is non-cancelled value across customers?
-- NTILE(10) ranks customers from biggest to smallest and splits them
-- into ten equal groups. Decile 1 is the top 10% of customers.
-- ---------------------------------------------------------------------
WITH customer_value AS (
    SELECT customer_id,
           SUM(net_value_ngn) AS non_cancelled_value
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
    GROUP BY customer_id
),
ranked AS (
    SELECT customer_id, non_cancelled_value,
           NTILE(10) OVER (ORDER BY non_cancelled_value DESC) AS decile
    FROM customer_value
)
SELECT decile,
       COUNT(*)                   AS customers,
       SUM(non_cancelled_value)   AS value_ngn,
       ROUND(100.0 * SUM(non_cancelled_value)
             / SUM(SUM(non_cancelled_value)) OVER (), 1) AS pct_of_total
FROM ranked
GROUP BY decile
ORDER BY decile;

-- ---------------------------------------------------------------------
-- Extra 2: Cancelled orders and value by cancellation reason
-- Orders and value are both shown because they can rank the reasons
-- differently.
-- ---------------------------------------------------------------------
SELECT cancellation_reason,
       COUNT(*)            AS cancelled_orders,
       SUM(net_value_ngn)  AS cancelled_value_ngn,
       ROUND(100.0 * SUM(net_value_ngn)
             / SUM(SUM(net_value_ngn)) OVER (), 1) AS pct_of_cancelled_value
FROM kora.v_order_summary
WHERE is_cancelled
GROUP BY cancellation_reason
ORDER BY cancelled_value_ngn DESC;

-- ---------------------------------------------------------------------
-- Extra 3: Cancellation rate by discount band
-- Discount is stored per line, but cancellation belongs to the whole
-- order. Each order first gets one weighted discount rate (total
-- discount / total gross), and the orders are banded on that. This
-- shows an association only. It does not show that discounts cause
-- cancellations.
-- ---------------------------------------------------------------------
SELECT CASE WHEN discount_rate < 0.05 THEN '1. Under 5%'
            WHEN discount_rate < 0.10 THEN '2. 5% to under 10%'
            WHEN discount_rate < 0.15 THEN '3. 10% to under 15%'
            ELSE '4. 15% and over' END               AS discount_band,
       COUNT(*)                                       AS orders,
       COUNT(*) FILTER (WHERE is_cancelled)           AS cancelled_orders,
       ROUND(100.0 * COUNT(*) FILTER (WHERE is_cancelled)
             / COUNT(*), 1)                           AS cancellation_rate_pct
FROM (
    SELECT is_cancelled,
           discount_value_ngn / NULLIF(gross_value_ngn, 0) AS discount_rate
    FROM kora.v_order_summary
) AS order_discount
GROUP BY 1
ORDER BY 1;


-- =====================================================================
-- SECTION 5: EXTRA 4, THE MAY STEP-UP (evidence)
-- Q1 showed order value more than doubling from May while the number of
-- orders rose only about 6%. These queries test what changed.
-- "Furniture-type" means Fit-out, Meeting rooms, Seating, Desks and
-- Storage: the five categories with a weighted discount near 19% in Q4
-- (the other categories are near 4%). This grouping is a choice made
-- from the Q4 result, not a field in the data.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Extra 4a: Average order size by month, non-cancelled orders
-- Shows whether orders got bigger because they have more lines or
-- because each line carries more units.
-- ---------------------------------------------------------------------
SELECT order_month,
       COUNT(*)                                   AS orders,
       ROUND(SUM(net_value_ngn) / COUNT(*))       AS avg_order_value_ngn,
       ROUND(AVG(line_count), 2)                  AS avg_lines_per_order,
       ROUND(AVG(units_requested), 1)             AS avg_units_per_order
FROM kora.v_order_summary
WHERE NOT is_cancelled
GROUP BY order_month
ORDER BY order_month;

-- ---------------------------------------------------------------------
-- Extra 4b: Non-cancelled value by category, April vs May (NGN millions)
-- Shows which categories the step-up came from.
-- ---------------------------------------------------------------------
SELECT p.category,
       ROUND(SUM(ol.net_order_value_ngn)
             FILTER (WHERE o.order_month = '2025-04-01') / 1000000.0, 1) AS april_ngn_m,
       ROUND(SUM(ol.net_order_value_ngn)
             FILTER (WHERE o.order_month = '2025-05-01') / 1000000.0, 1) AS may_ngn_m
FROM kora.order_lines ol
JOIN kora.v_order_summary o ON o.order_id   = ol.order_id
JOIN kora.products p        ON p.product_id = ol.product_id
WHERE NOT o.is_cancelled
GROUP BY p.category
ORDER BY may_ngn_m DESC NULLS LAST;

-- ---------------------------------------------------------------------
-- Extra 4c: Furniture-type lines by month
-- Units per line, average list price and weighted discount rate. If the
-- list price stays flat while units and discount move, the change came
-- from how much was ordered and how it was priced, not from price lists.
-- ---------------------------------------------------------------------
SELECT o.order_month,
       ROUND(AVG(ol.ordered_quantity), 2)          AS avg_units_per_line,
       ROUND(AVG(ol.list_unit_price_ngn))          AS avg_list_price_ngn,
       ROUND(100.0 * SUM(ol.discount_value_ngn)
             / SUM(ol.gross_order_value_ngn), 1)   AS weighted_discount_rate_pct
FROM kora.order_lines ol
JOIN kora.v_order_summary o ON o.order_id   = ol.order_id
JOIN kora.products p        ON p.product_id = ol.product_id
WHERE NOT o.is_cancelled
  AND p.category IN ('Fit-out', 'Meeting rooms', 'Seating', 'Desks', 'Storage')
GROUP BY o.order_month
ORDER BY o.order_month;

-- ---------------------------------------------------------------------
-- Extra 4d: Top-decile customers' value by month
-- Tests whether the May step-up came from a small group of customers.
-- The top decile is the top 10% of customers by full-year non-cancelled
-- value (the same grouping as Extra 1). Because it is ranked on the
-- whole year, it can only show where the value sits, not who changed
-- behaviour first.
-- ---------------------------------------------------------------------
WITH customer_year AS (
    SELECT customer_id,
           NTILE(10) OVER (ORDER BY SUM(net_value_ngn) DESC) AS decile
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
    GROUP BY customer_id
)
SELECT o.order_month,
       SUM(o.net_value_ngn) FILTER (WHERE cy.decile = 1)           AS top_decile_value_ngn,
       SUM(o.net_value_ngn) FILTER (WHERE cy.decile > 1)           AS other_customers_value_ngn,
       ROUND(100.0 * SUM(o.net_value_ngn) FILTER (WHERE cy.decile = 1)
             / SUM(o.net_value_ngn), 1)                            AS top_decile_share_pct,
       COUNT(DISTINCT o.customer_id) FILTER (WHERE cy.decile = 1)  AS top_decile_customers_ordering,
       COUNT(DISTINCT o.customer_id) FILTER (WHERE cy.decile > 1)  AS other_customers_ordering,
       COUNT(*) FILTER (WHERE cy.decile = 1)                       AS top_decile_orders,
       COUNT(*) FILTER (WHERE cy.decile > 1)                       AS other_orders
FROM kora.v_order_summary o
JOIN customer_year cy ON cy.customer_id = o.customer_id
WHERE NOT o.is_cancelled
GROUP BY o.order_month
ORDER BY o.order_month;

-- ---------------------------------------------------------------------
-- Extra 4e: Who are the top-decile customers? Segment, industry, region
-- Same top decile as Extra 4d. For each segment, industry and region it
-- shows how many top-decile customers belong to it, its share of all
-- customers with a non-cancelled order, and what share of its own customers made the
-- top decile. A category that holds a bigger share of the top decile
-- than of all customers is over-represented.
-- ---------------------------------------------------------------------
WITH customer_year AS (
    SELECT customer_id,
           SUM(net_value_ngn)                                AS non_cancelled_value,
           NTILE(10) OVER (ORDER BY SUM(net_value_ngn) DESC) AS decile
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
    GROUP BY customer_id
),
profile AS (
    SELECT cy.decile,
           cy.non_cancelled_value,
           c.segment,
           c.industry,
           r.region_name
    FROM customer_year cy
    JOIN kora.customers c ON c.customer_id = cy.customer_id
    JOIN kora.regions   r ON r.region_id   = c.region_id
),
stacked AS (
    SELECT 'Segment'  AS dimension, segment     AS category, decile, non_cancelled_value FROM profile
    UNION ALL
    SELECT 'Industry' AS dimension, industry    AS category, decile, non_cancelled_value FROM profile
    UNION ALL
    SELECT 'Region'   AS dimension, region_name AS category, decile, non_cancelled_value FROM profile
)
SELECT dimension,
       category,
       COUNT(*)                                                    AS customers_with_non_cancelled_orders,
       COUNT(*) FILTER (WHERE decile = 1)                          AS top_decile_customers,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (PARTITION BY dimension), 1)
                                                                   AS pct_of_all_customers,
       ROUND(100.0 * COUNT(*) FILTER (WHERE decile = 1)
             / SUM(COUNT(*) FILTER (WHERE decile = 1)) OVER (PARTITION BY dimension), 1)
                                                                   AS pct_of_top_decile,
       ROUND(100.0 * COUNT(*) FILTER (WHERE decile = 1) / COUNT(*), 1)
                                                                   AS pct_of_category_in_top_decile,
       ROUND(100.0 * SUM(non_cancelled_value) FILTER (WHERE decile = 1)
             / SUM(SUM(non_cancelled_value) FILTER (WHERE decile = 1)) OVER (PARTITION BY dimension), 1)
                                                                   AS pct_of_top_decile_value
FROM stacked
GROUP BY dimension, category
ORDER BY dimension, top_decile_customers DESC;

-- ---------------------------------------------------------------------
-- Extra 4f: Stricter test of the May step-up
-- Customers are ranked on January to April value ONLY. The top decile
-- of that ranking is then followed month by month through the year.
-- The group is chosen before May, so it cannot be picked because of what
-- it did in May or later. If its value still jumps in May, the change
-- is in how these customers behaved, not in how the group was chosen.
-- "Other customers" includes anyone with no January to April orders.
-- ---------------------------------------------------------------------

-- Size of the early top-decile group and its share of January to April value
WITH early AS (
    SELECT customer_id,
           SUM(net_value_ngn)                                AS jan_apr_value_ngn,
           NTILE(10) OVER (ORDER BY SUM(net_value_ngn) DESC) AS early_decile
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
      AND order_date < '2025-05-01'
    GROUP BY customer_id
)
SELECT COUNT(*)                                   AS customers_ranked,
       COUNT(*) FILTER (WHERE early_decile = 1)   AS early_top_decile_customers,
       ROUND(100.0 * SUM(jan_apr_value_ngn) FILTER (WHERE early_decile = 1)
             / SUM(jan_apr_value_ngn), 1)         AS pct_of_jan_apr_value
FROM early;

-- Monthly value for the early top decile versus everyone else
WITH early AS (
    SELECT customer_id,
           NTILE(10) OVER (ORDER BY SUM(net_value_ngn) DESC) AS early_decile
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
      AND order_date < '2025-05-01'
    GROUP BY customer_id
)
SELECT o.order_month,
       SUM(o.net_value_ngn) FILTER (WHERE e.early_decile = 1)                  AS early_top_value_ngn,
       SUM(o.net_value_ngn) FILTER (WHERE e.early_decile IS DISTINCT FROM 1)   AS other_value_ngn,
       ROUND(100.0 * SUM(o.net_value_ngn) FILTER (WHERE e.early_decile = 1)
             / SUM(o.net_value_ngn), 1)                                        AS early_top_share_pct,
       COUNT(DISTINCT o.customer_id) FILTER (WHERE e.early_decile = 1)         AS early_top_customers_ordering,
       COUNT(*) FILTER (WHERE e.early_decile = 1)                              AS early_top_orders,
       ROUND(SUM(o.net_value_ngn) FILTER (WHERE e.early_decile = 1)
             / NULLIF(COUNT(*) FILTER (WHERE e.early_decile = 1), 0))          AS early_top_avg_order_ngn
FROM kora.v_order_summary o
LEFT JOIN early e ON e.customer_id = o.customer_id
WHERE NOT o.is_cancelled
GROUP BY o.order_month
ORDER BY o.order_month;

-- ---------------------------------------------------------------------
-- Extra 4g: Where the growth from May came from, by customer group
-- Splits customers into three groups using what they had done by April:
--   1. Early top 10%: the top decile from Extra 4f.
--   2. Other customers who had already ordered before May.
--   3. Customers whose first non-cancelled order came in May or later.
-- Each group's April value, May value and May to December value show how
-- the April to May rise splits between them. The groups come from order
-- dates only. The customer table has no start date, so group 3 is not
-- called "new". A customer whose earlier orders were all cancelled, and
-- whose first non-cancelled order came in May or later, sits in group 3.
-- Tie-out: the groups should add up to the 1,085 customers in Extra 1,
-- and their April, May and May to December value should match Q1.
-- ---------------------------------------------------------------------
WITH first_order AS (
    SELECT customer_id,
           MIN(order_date) AS first_order_date      -- first non-cancelled order
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
    GROUP BY customer_id
),
early AS (
    -- Same ranking as Extra 4f: January to April value only
    SELECT customer_id,
           NTILE(10) OVER (ORDER BY SUM(net_value_ngn) DESC) AS early_decile
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
      AND order_date < '2025-05-01'
    GROUP BY customer_id
),
grouped AS (
    SELECT o.order_month,
           o.customer_id,
           o.net_value_ngn,
           CASE WHEN f.first_order_date >= '2025-05-01' THEN '3. First order in May or later'
                WHEN e.early_decile = 1                 THEN '1. Early top 10%'
                ELSE                                         '2. Other customers ordering before May'
           END AS customer_group
    FROM kora.v_order_summary o
    JOIN first_order f ON f.customer_id = o.customer_id
    LEFT JOIN early e  ON e.customer_id = o.customer_id
    WHERE NOT o.is_cancelled
)
SELECT customer_group,
       COUNT(DISTINCT customer_id)                                    AS customers,
       SUM(net_value_ngn) FILTER (WHERE order_month = '2025-04-01')   AS april_value_ngn,
       SUM(net_value_ngn) FILTER (WHERE order_month = '2025-05-01')   AS may_value_ngn,
       SUM(net_value_ngn) FILTER (WHERE order_month >= '2025-05-01')  AS may_dec_value_ngn,
       ROUND(100.0 * SUM(net_value_ngn) FILTER (WHERE order_month >= '2025-05-01')
             / SUM(SUM(net_value_ngn) FILTER (WHERE order_month >= '2025-05-01')) OVER (), 1)
                                                                      AS pct_of_may_dec_value
FROM grouped
GROUP BY customer_group
ORDER BY customer_group;

-- Extra 4g (count): customers whose first non-cancelled order came in May
-- or later, and how many of them ordered in more than one month
SELECT COUNT(*)                                       AS customers_first_order_may_or_later,
       COUNT(*) FILTER (WHERE months_ordered > 1)     AS ordered_in_more_than_one_month
FROM (
    SELECT customer_id,
           MIN(order_date)               AS first_order_date,
           COUNT(DISTINCT order_month)   AS months_ordered
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
    GROUP BY customer_id
) AS f
WHERE first_order_date >= '2025-05-01';

-- =====================================================================
-- SECTION 6: ADDITIONAL QUALITY CHECKS (run after the analysis)
-- Two checks that close open points from the analysis: zero-gross orders
-- in Extra 3, and customers with no orders in Q5c.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Check A: Zero-gross orders
-- Extra 3 divides discount by gross value with NULLIF(..., 0), so an
-- order with zero or missing gross value gets a NULL discount rate. A
-- NULL fails every WHEN test and falls into the ELSE branch, which is
-- the top band ('4. 15% and over'). This counts any such orders. If the
-- count is 0, no order was put in the top band by accident.
-- Expected result: 0 in both columns
-- ---------------------------------------------------------------------
SELECT COUNT(*)                                               AS orders_checked,
       COUNT(*) FILTER (WHERE gross_value_ngn IS NULL
                           OR gross_value_ngn = 0)            AS zero_or_missing_gross_orders
FROM kora.v_order_summary;

-- The same check at line level
SELECT COUNT(*)                                               AS lines_checked,
       COUNT(*) FILTER (WHERE gross_order_value_ngn IS NULL
                           OR gross_order_value_ngn = 0)      AS zero_or_missing_gross_lines
FROM kora.order_lines;

-- ---------------------------------------------------------------------
-- Check B: Customers with no orders, three ways
-- Q5c found 14 customers with no 2025 orders after joining regions.
-- This shows the same count without the regions join, with NOT EXISTS,
-- and against the customers table total, to confirm the regions join
-- dropped nobody. Expected: 1100 customers, 1086 with orders, and 14
-- with no orders in every version.
-- ---------------------------------------------------------------------
SELECT (SELECT COUNT(*) FROM kora.customers)                             AS customers_in_table,
       (SELECT COUNT(DISTINCT customer_id) FROM kora.orders)             AS customers_with_orders,
       (SELECT COUNT(*) FROM kora.customers)
         - (SELECT COUNT(DISTINCT customer_id) FROM kora.orders)         AS table_minus_with_orders,
       (SELECT COUNT(*)
          FROM kora.customers c
          LEFT JOIN kora.orders o ON o.customer_id = c.customer_id
         WHERE o.order_id IS NULL)                                       AS no_orders_without_regions_join,
       (SELECT COUNT(*)
          FROM kora.customers c
          JOIN kora.regions r ON r.region_id = c.region_id
          LEFT JOIN kora.orders o ON o.customer_id = c.customer_id
         WHERE o.order_id IS NULL)                                       AS no_orders_with_regions_join_q5c,
       (SELECT COUNT(*)
          FROM kora.customers c
         WHERE NOT EXISTS (SELECT 1 FROM kora.orders o
                            WHERE o.customer_id = c.customer_id))        AS no_orders_not_exists;

-- =====================================================================
-- SECTION 7: CHANNEL AND BRANCH (added after review feedback)
-- The weighted discount and the May jump were first read by category and
-- customer group. Splitting by channel and branch shows where they sit.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 7a: Non-cancelled value and orders by channel and month
-- Shows when each channel starts and how the mix changes.
-- Tie-out: each month's channels add up to the Q1 non-cancelled value
-- and the Extra 4a order count (5,782 orders and NGN 17,109,190,346.27
-- over the year).
-- ---------------------------------------------------------------------
SELECT order_month,
       channel,
       COUNT(*)                  AS non_cancelled_orders,
       SUM(net_value_ngn)        AS non_cancelled_value_ngn
FROM kora.v_order_summary
WHERE NOT is_cancelled
GROUP BY order_month, channel
ORDER BY order_month, channel;

-- ---------------------------------------------------------------------
-- 7b: Channel profile, May to December
-- Customers, orders, value, share of value, weighted discount and
-- cancellation rate for each channel, so the channels can be compared
-- on the same period. A customer can order through more than one
-- channel, so the customer counts do not add up across channels.
-- Tie-out: the channels add up to the Q1 May to December totals: 4,234
-- orders placed, 4,077 non-cancelled and NGN 14,594,253,770.22.
-- ---------------------------------------------------------------------
SELECT channel,
       COUNT(DISTINCT customer_id)                                   AS customers,
       COUNT(*)                                                      AS orders_placed,
       COUNT(*) FILTER (WHERE NOT is_cancelled)                      AS non_cancelled_orders,
       SUM(net_value_ngn) FILTER (WHERE NOT is_cancelled)            AS non_cancelled_value_ngn,
       ROUND(100.0 * SUM(net_value_ngn) FILTER (WHERE NOT is_cancelled)
             / SUM(SUM(net_value_ngn) FILTER (WHERE NOT is_cancelled)) OVER (), 1)
                                                                     AS pct_of_value,
       ROUND(100.0 * SUM(discount_value_ngn) FILTER (WHERE NOT is_cancelled)
             / SUM(gross_value_ngn) FILTER (WHERE NOT is_cancelled), 1)
                                                                     AS weighted_discount_rate_pct,
       ROUND(100.0 * COUNT(*) FILTER (WHERE is_cancelled)
             / COUNT(*), 2)                                          AS cancellation_rate_pct
FROM kora.v_order_summary
WHERE order_date >= '2025-05-01'
GROUP BY channel
ORDER BY non_cancelled_value_ngn DESC;

-- ---------------------------------------------------------------------
-- 7c: Monthly non-cancelled value, Contract channel vs everything else
-- Tests whether the May jump exists outside the Contract channel.
-- Tie-out: each month's two columns add up to the Q1 non-cancelled
-- value, and the Contract column matches the Contract rows in 7a.
-- ---------------------------------------------------------------------
SELECT order_month,
       SUM(net_value_ngn) FILTER (WHERE channel = 'Contract')   AS contract_value_ngn,
       SUM(net_value_ngn) FILTER (WHERE channel <> 'Contract')  AS all_other_channels_value_ngn
FROM kora.v_order_summary
WHERE NOT is_cancelled
GROUP BY order_month
ORDER BY order_month;

-- ---------------------------------------------------------------------
-- 7d: Furniture-type weighted discount and units per line, by channel
-- and period. Shows which channel the furniture discount sits in.
-- The orders column counts orders with at least one furniture-type
-- line. Tie-out: Contract's 947 orders match the non-cancelled Contract
-- orders in 7b.
-- ---------------------------------------------------------------------
SELECT o.channel,
       CASE WHEN o.order_date < '2025-05-01' THEN 'Jan to Apr' ELSE 'May to Dec' END AS period,
       COUNT(DISTINCT o.order_id)                                   AS orders,
       ROUND(AVG(ol.ordered_quantity), 1)                           AS avg_units_per_line,
       ROUND(100.0 * SUM(ol.discount_value_ngn)
             / SUM(ol.gross_order_value_ngn), 1)                    AS weighted_discount_rate_pct
FROM kora.order_lines ol
JOIN kora.v_order_summary o ON o.order_id   = ol.order_id
JOIN kora.products p        ON p.product_id = ol.product_id
WHERE NOT o.is_cancelled
  AND p.category IN ('Fit-out', 'Meeting rooms', 'Seating', 'Desks', 'Storage')
GROUP BY o.channel, 2
ORDER BY o.channel, 2;

-- ---------------------------------------------------------------------
-- 7e: Credit-hold cancellations by channel and by branch
-- Tie-out: each version adds up to the credit hold total in Extra 2:
-- 89 orders and NGN 286,706,662.32.
-- ---------------------------------------------------------------------
-- By channel
SELECT channel,
       COUNT(*)                                       AS credit_hold_orders,
       SUM(net_value_ngn)                             AS credit_hold_value_ngn,
       ROUND(100.0 * SUM(net_value_ngn)
             / SUM(SUM(net_value_ngn)) OVER (), 1)    AS pct_of_credit_hold_value
FROM kora.v_order_summary
WHERE is_cancelled AND cancellation_reason = 'Credit hold'
GROUP BY channel
ORDER BY credit_hold_value_ngn DESC;

-- By branch
SELECT b.branch_name,
       COUNT(*)                                       AS credit_hold_orders,
       SUM(o.net_value_ngn)                           AS credit_hold_value_ngn,
       ROUND(100.0 * SUM(o.net_value_ngn)
             / SUM(SUM(o.net_value_ngn)) OVER (), 1)  AS pct_of_credit_hold_value
FROM kora.v_order_summary o
JOIN kora.branches b ON b.branch_id = o.branch_id
WHERE o.is_cancelled AND o.cancellation_reason = 'Credit hold'
GROUP BY b.branch_name
ORDER BY credit_hold_value_ngn DESC;

-- ---------------------------------------------------------------------
-- 7f: Top 10 customers by cancelled order value
-- Cancelled value by reason, with the channel(s) each customer used.
-- Tie-out: each customer's three reasons add up to the total.
-- ---------------------------------------------------------------------
SELECT customer_id,
       STRING_AGG(DISTINCT channel, ', ')                                       AS channels,
       SUM(net_value_ngn) FILTER (WHERE cancellation_reason = 'Credit hold')    AS credit_hold_ngn,
       SUM(net_value_ngn) FILTER (WHERE cancellation_reason = 'Customer changed requirements')
                                                                                AS changed_requirements_ngn,
       SUM(net_value_ngn) FILTER (WHERE cancellation_reason = 'Stock unavailable')
                                                                                AS stock_unavailable_ngn,
       SUM(net_value_ngn)                                                       AS total_cancelled_ngn
FROM kora.v_order_summary
WHERE is_cancelled
GROUP BY customer_id
ORDER BY total_cancelled_ngn DESC
LIMIT 10;

-- ---------------------------------------------------------------------
-- 7g: The Contract customers
-- One row per Contract customer: segment, region, orders, value, and
-- cancelled value. Also shows whether they ordered before May. The
-- orders and values cover all of a customer's channels, not only
-- Contract. Tie-out: 18 customers, matching 7b.
-- ---------------------------------------------------------------------
SELECT o.customer_id,
       c.segment,
       r.region_name,
       COUNT(*) FILTER (WHERE NOT o.is_cancelled)                                 AS non_cancelled_orders,
       SUM(o.net_value_ngn) FILTER (WHERE NOT o.is_cancelled)                     AS non_cancelled_value_ngn,
       SUM(o.net_value_ngn) FILTER (WHERE o.is_cancelled)                         AS cancelled_value_ngn,
       MIN(o.order_date) FILTER (WHERE o.channel <> 'Contract')                   AS earliest_non_contract_order
FROM kora.v_order_summary o
JOIN kora.customers c ON c.customer_id = o.customer_id
JOIN kora.regions   r ON r.region_id   = c.region_id
WHERE o.customer_id IN (SELECT customer_id FROM kora.v_order_summary WHERE channel = 'Contract')
GROUP BY o.customer_id, c.segment, r.region_name
ORDER BY non_cancelled_value_ngn DESC;

-- ---------------------------------------------------------------------
-- 7h: The 18 Contract accounts, May to December, by customer group
-- One row per Contract account: its non-cancelled Contract orders and
-- value, and which customer group it belonged to (the Extra 4g groups):
--   1. Early top 10%, ranked on January to April value only
--   2. Other customers who had already ordered before May
--   3. Customers whose first non-cancelled order came in May or later
-- Contract has no orders before May, so the Contract filter alone gives
-- the May to December figures.
-- Tie-out: 18 accounts, 947 orders and NGN 9,786,595,195.74, matching
-- the Contract row in 7b.
-- ---------------------------------------------------------------------
WITH early AS (
    SELECT customer_id,
           NTILE(10) OVER (ORDER BY SUM(net_value_ngn) DESC) AS early_decile
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
      AND order_date < '2025-05-01'
    GROUP BY customer_id
),
first_order AS (
    SELECT customer_id,
           MIN(order_date) AS first_order_date      -- first non-cancelled order
    FROM kora.v_order_summary
    WHERE NOT is_cancelled
    GROUP BY customer_id
)
SELECT o.customer_id,
       COUNT(*) FILTER (WHERE NOT o.is_cancelled)             AS contract_orders_may_dec,
       SUM(o.net_value_ngn) FILTER (WHERE NOT o.is_cancelled) AS contract_value_may_dec_ngn,
       CASE WHEN f.first_order_date >= '2025-05-01' THEN '3. First order in May or later'
            WHEN e.early_decile = 1                 THEN '1. Early top 10%'
            ELSE                                         '2. Other customers ordering before May'
       END AS customer_group
FROM kora.v_order_summary o
JOIN first_order f ON f.customer_id = o.customer_id
LEFT JOIN early e  ON e.customer_id = o.customer_id
WHERE o.channel = 'Contract'
GROUP BY o.customer_id, f.first_order_date, e.early_decile
ORDER BY contract_value_may_dec_ngn DESC;
