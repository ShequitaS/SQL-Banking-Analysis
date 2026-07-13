-- ============================================================================
-- RETAIL BANKING SQL ANALYSIS
-- Shequita Stevenson
--
-- Eight analytical queries against a retail banking warehouse.
-- Each answers a question a bank actually asks, and each is written the way it
-- would be written in production: CTEs for readability, window functions instead
-- of correlated subqueries, no SELECT *.
--
-- Schema:
--   dim_customers      10,000 customers (real public dataset)
--   fact_transactions   1.3M transactions
--   fact_support_cases   13K support cases
-- ============================================================================


-- ============================================================================
-- Q1. SIGNUP COHORT RETENTION
-- "Are the customers we acquired recently worse than the ones we acquired
--  five years ago?" — the first question any retention conversation needs.
-- Technique: CTE, date bucketing, aggregation with conditional counts.
-- ============================================================================
WITH cohorts AS (
    SELECT
        CAST(strftime('%Y', signup_date) AS INTEGER) AS signup_year,
        customer_id,
        churned,
        is_active_member,
        balance
    FROM dim_customers
)
SELECT
    signup_year,
    COUNT(*)                                             AS customers,
    SUM(churned)                                         AS churned,
    ROUND(100.0 * SUM(churned) / COUNT(*), 1)            AS churn_rate_pct,
    ROUND(100.0 * SUM(is_active_member) / COUNT(*), 1)   AS pct_active,
    ROUND(AVG(balance), 0)                               AS avg_balance
FROM cohorts
GROUP BY signup_year
ORDER BY signup_year;


-- ============================================================================
-- Q2. RFM SEGMENTATION
-- "Rank every customer on Recency, Frequency, Monetary value and bucket them."
-- The standard customer-analytics segmentation, done in one pass.
-- Technique: NTILE window function, multiple CTEs, CASE-based labelling.
-- ============================================================================
WITH rfm_raw AS (
    SELECT
        c.customer_id,
        c.segment,
        c.churned,
        JULIANDAY('2026-07-01') - JULIANDAY(MAX(t.txn_date)) AS recency_days,
        COUNT(t.txn_id)                                      AS frequency,
        COALESCE(SUM(t.amount), 0)                           AS monetary
    FROM dim_customers c
    LEFT JOIN fact_transactions t ON t.customer_id = c.customer_id
    GROUP BY c.customer_id, c.segment, c.churned
),
rfm_scored AS (
    SELECT
        customer_id, segment, churned, recency_days, frequency, monetary,
        NTILE(5) OVER (ORDER BY recency_days DESC) AS r_score,  -- lower recency = better
        NTILE(5) OVER (ORDER BY frequency ASC)     AS f_score,
        NTILE(5) OVER (ORDER BY monetary  ASC)     AS m_score
    FROM rfm_raw
)
SELECT
    CASE
        WHEN r_score >= 4 AND f_score >= 4 THEN 'Champions'
        WHEN r_score >= 3 AND f_score >= 3 THEN 'Loyal'
        WHEN r_score >= 4 AND f_score <= 2 THEN 'New / Promising'
        WHEN r_score <= 2 AND f_score >= 4 THEN 'At Risk - High Value'
        WHEN r_score <= 2 AND f_score <= 2 THEN 'Hibernating'
        ELSE 'Needs Attention'
    END                                          AS rfm_segment,
    COUNT(*)                                     AS customers,
    ROUND(AVG(monetary), 0)                      AS avg_spend,
    ROUND(100.0 * SUM(churned) / COUNT(*), 1)    AS churn_rate_pct
FROM rfm_scored
GROUP BY rfm_segment
ORDER BY churn_rate_pct DESC;


-- ============================================================================
-- Q3. DIGITAL ADOPTION BY CUSTOMER
-- "Which customers are still doing everything through the branch and the call
--  centre?" — these are both the most expensive to serve AND the most likely
--  to churn. This is the call-deflection targeting list.
-- Technique: conditional aggregation, ratio-to-total via window function.
-- ============================================================================
WITH channel_mix AS (
    SELECT
        t.customer_id,
        COUNT(*) AS total_txns,
        SUM(CASE WHEN t.channel IN ('ONLINE','MOBILE')       THEN 1 ELSE 0 END) AS digital_txns,
        SUM(CASE WHEN t.channel IN ('BRANCH','CALL_CENTER')  THEN 1 ELSE 0 END) AS assisted_txns
    FROM fact_transactions t
    GROUP BY t.customer_id
)
SELECT
    CASE WHEN c.age < 31 THEN '18-30'
         WHEN c.age < 41 THEN '31-40'
         WHEN c.age < 51 THEN '41-50'
         WHEN c.age < 61 THEN '51-60'
         ELSE                 '60+'   END                          AS age_band,
    COUNT(*)                                                        AS customers,
    ROUND(AVG(100.0 * m.digital_txns / m.total_txns), 1)            AS avg_pct_digital,
    ROUND(AVG(100.0 * m.assisted_txns / m.total_txns), 1)           AS avg_pct_assisted,
    SUM(CASE WHEN 1.0 * m.digital_txns / m.total_txns < 0.30
             THEN 1 ELSE 0 END)                                     AS branch_dependent,
    ROUND(100.0 * SUM(c.churned) / COUNT(*), 1)                     AS churn_rate_pct
FROM dim_customers c
JOIN channel_mix m ON m.customer_id = c.customer_id
GROUP BY age_band
ORDER BY age_band;


-- ============================================================================
-- Q4. TRANSACTION VELOCITY — CONSECUTIVE-TRANSACTION GAP DETECTION
-- "Find customers with an unusual burst of activity."  Velocity is the single
--  most common feature in real fraud detection, and it is a pure SQL problem.
-- Technique: LAG() to compare each transaction to the customer's previous one.
-- ============================================================================
WITH tx_gaps AS (
    SELECT
        customer_id,
        txn_id,
        txn_date,
        amount,
        channel,
        LAG(txn_date) OVER (PARTITION BY customer_id ORDER BY txn_date, txn_id) AS prev_txn_date,
        LAG(amount)   OVER (PARTITION BY customer_id ORDER BY txn_date, txn_id) AS prev_amount
    FROM fact_transactions
),
same_day_bursts AS (
    SELECT
        customer_id,
        txn_date,
        COUNT(*)     AS txns_same_day,
        SUM(amount)  AS amount_same_day
    FROM tx_gaps
    WHERE prev_txn_date = txn_date          -- transaction on the same day as the prior one
    GROUP BY customer_id, txn_date
    HAVING COUNT(*) >= 5                    -- burst threshold
)
SELECT
    b.customer_id,
    c.segment,
    c.is_active_member,
    COUNT(*)                    AS burst_days,
    MAX(b.txns_same_day)        AS max_txns_in_a_day,
    ROUND(MAX(b.amount_same_day), 2) AS max_amount_in_a_day
FROM same_day_bursts b
JOIN dim_customers c ON c.customer_id = b.customer_id
GROUP BY b.customer_id, c.segment, c.is_active_member
ORDER BY max_txns_in_a_day DESC, max_amount_in_a_day DESC
LIMIT 15;


-- ============================================================================
-- Q5. REPEAT CONTACT ANALYSIS
-- "Which customers contacted us more than once about the SAME problem?"
--  A repeat contact means we failed to fix it the first time. In a contact
--  centre this is the single best predictor of a customer about to leave.
-- Technique: self-join on the cases table with a date window.
-- ============================================================================
WITH repeat_contacts AS (
    SELECT DISTINCT
        a.customer_id,
        a.reason,
        a.case_id       AS first_case,
        b.case_id       AS repeat_case,
        JULIANDAY(b.opened_date) - JULIANDAY(a.opened_date) AS days_between
    FROM fact_support_cases a
    JOIN fact_support_cases b
      ON  b.customer_id = a.customer_id
      AND b.reason      = a.reason          -- SAME issue
      AND b.case_id    <> a.case_id
      AND b.opened_date > a.opened_date
      AND JULIANDAY(b.opened_date) - JULIANDAY(a.opened_date) <= 30   -- within 30 days
)
SELECT
    r.reason,
    COUNT(*)                                        AS repeat_contacts,
    ROUND(AVG(r.days_between), 1)                   AS avg_days_to_recontact,
    ROUND(100.0 * SUM(c.churned) / COUNT(*), 1)     AS churn_rate_pct
FROM repeat_contacts r
JOIN dim_customers c ON c.customer_id = r.customer_id
GROUP BY r.reason
ORDER BY repeat_contacts DESC;


-- ============================================================================
-- Q6. MONTH-OVER-MONTH SPEND TREND
-- "Is transaction volume growing, and where?"
-- Technique: LAG() over an aggregated CTE to compute MoM change without a
--            self-join, plus a running total.
-- ============================================================================
WITH monthly AS (
    SELECT
        strftime('%Y-%m', txn_date)  AS month,
        channel,
        COUNT(*)                     AS txns,
        ROUND(SUM(amount), 0)        AS total_amount
    FROM fact_transactions
    GROUP BY month, channel
),
with_lag AS (
    SELECT
        month,
        channel,
        txns,
        total_amount,
        LAG(total_amount) OVER (PARTITION BY channel ORDER BY month) AS prev_amount,
        SUM(total_amount) OVER (PARTITION BY channel ORDER BY month
                                ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
                                                                     AS running_total
    FROM monthly
)
SELECT
    month,
    channel,
    txns,
    total_amount,
    ROUND(100.0 * (total_amount - prev_amount) / NULLIF(prev_amount, 0), 1) AS mom_pct_change,
    running_total
FROM with_lag
WHERE channel IN ('ONLINE', 'BRANCH')
ORDER BY channel, month;


-- ============================================================================
-- Q7. SERVICE FAILURE vs CHURN
-- "Does failing to resolve a customer's case actually cost us the customer?"
--  The question that justifies the entire service-quality budget.
-- Technique: LEFT JOIN with aggregation, NULL handling, CASE bucketing.
-- ============================================================================
WITH case_summary AS (
    SELECT
        customer_id,
        COUNT(*)                                              AS total_cases,
        SUM(CASE WHEN is_resolved = 0 THEN 1 ELSE 0 END)      AS unresolved_cases,
        ROUND(AVG(days_to_close), 1)                          AS avg_days_to_close
    FROM fact_support_cases
    GROUP BY customer_id
)
SELECT
    CASE
        WHEN s.customer_id IS NULL       THEN '0 - never contacted us'
        WHEN s.unresolved_cases = 0      THEN '1 - contacted, all resolved'
        WHEN s.unresolved_cases = 1      THEN '2 - one unresolved case'
        ELSE                                  '3 - multiple unresolved cases'
    END                                            AS service_experience,
    COUNT(*)                                       AS customers,
    ROUND(AVG(COALESCE(s.total_cases, 0)), 2)      AS avg_cases,
    ROUND(AVG(s.avg_days_to_close), 1)             AS avg_days_to_close,
    SUM(c.churned)                                 AS churned,
    ROUND(100.0 * SUM(c.churned) / COUNT(*), 1)    AS churn_rate_pct
FROM dim_customers c
LEFT JOIN case_summary s ON s.customer_id = c.customer_id
GROUP BY service_experience
ORDER BY service_experience;


-- ============================================================================
-- Q8. TOP SPEND CATEGORY PER SEGMENT (top-N-per-group)
-- The classic SQL interview question, asked properly.
-- Technique: ROW_NUMBER() over a partition, filtered in an outer query.
--            (You cannot filter on a window function in WHERE — it must be
--             wrapped. This is the detail interviewers are checking for.)
-- ============================================================================
WITH segment_category AS (
    SELECT
        c.segment,
        t.category,
        COUNT(*)              AS txns,
        ROUND(SUM(t.amount))  AS total_amount
    FROM fact_transactions t
    JOIN dim_customers c ON c.customer_id = t.customer_id
    GROUP BY c.segment, t.category
),
ranked AS (
    SELECT
        segment,
        category,
        txns,
        total_amount,
        ROW_NUMBER() OVER (PARTITION BY segment ORDER BY total_amount DESC) AS rn,
        ROUND(100.0 * total_amount
              / SUM(total_amount) OVER (PARTITION BY segment), 1)           AS pct_of_segment
    FROM segment_category
)
SELECT segment, rn AS rank, category, txns, total_amount, pct_of_segment
FROM ranked
WHERE rn <= 3
ORDER BY segment, rn;
