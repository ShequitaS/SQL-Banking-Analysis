# Retail Banking SQL Analysis

**Shequita Stevenson** | SQL · Python · Tableau/Power BI

Eight analytical queries against a retail banking warehouse — the questions a
bank actually asks, written the way they'd be written in production.

---

## ⚠️ Read this first: what is real and what is not

Being precise about this matters more than the queries themselves.

| Table | Rows | Source |
|---|---|---|
| `dim_customers` | 10,000 | **Real** — public retail banking dataset |
| `fact_transactions` | 1,345,457 | **Generated** |
| `fact_support_cases` | 12,844 | **Generated** |

Public banking data doesn't exist at transaction grain — for obvious privacy
reasons — so I generated the fact tables against the real customer dimension,
with the generation logic documented in `build_db.py` rather than hidden.

**This means the queries demonstrate SQL technique, not discovery.**

When Q7 shows that customers with multiple unresolved cases churn at 93.6%, that
relationship is there **because I put it there.** I am not claiming to have
discovered it. I am claiming the SQL correctly finds a relationship that exists
in the data — which is the only thing a query can ever claim.

The distinction matters. A portfolio that presents engineered relationships as
findings is worse than no portfolio, because the first sharp interviewer who
asks *"how was this data constructed?"* will get an answer that undermines
everything else in it.

**Real findings live in the churn and fraud projects.** This one demonstrates
that I can write the SQL these roles screen for.

---

## Techniques demonstrated

| Query | Business question | SQL technique |
|---|---|---|
| **Q1** | Are recent signup cohorts worse than old ones? | CTEs, date bucketing, conditional aggregation |
| **Q2** | RFM customer segmentation | `NTILE()`, chained CTEs, CASE bucketing |
| **Q3** | Who's still branch-dependent? | Conditional aggregation, ratio metrics |
| **Q4** | Transaction velocity / burst detection | `LAG()` partitioned by customer |
| **Q5** | Who contacted us twice about the same thing? | **Self-join** with a date window |
| **Q6** | Month-over-month channel trend | `LAG()` + running total (`ROWS BETWEEN…`) |
| **Q7** | Does poor service cost us customers? | `LEFT JOIN`, NULL handling, CASE bucketing |
| **Q8** | Top 3 categories per segment | `ROW_NUMBER()` — top-N-per-group |

Q4, Q5, Q6, and Q8 are the four patterns that come up in essentially every
banking SQL screen.

---

## Selected output

### Q3 — Digital adoption collapses with age, and churn tracks it

| Age band | % digital | % branch/phone | Branch-dependent | Churn rate |
|---|---|---|---|---|
| 18–30 | 74.6% | 16.9% | 0 | 7.5% |
| 31–40 | 63.5% | 24.2% | 0 | 12.1% |
| 41–50 | 51.7% | 32.1% | 70 | 34.0% |
| **51–60** | **41.7%** | **38.9%** | **217** | **56.2%** |
| 60+ | 36.6% | 42.4% | 90 | 24.8% |

*(Churn rates are real. The channel mix is generated.)*

### Q4 — Velocity bursts surface cleanly

`LAG()` over each customer's transaction history isolates same-day bursts. The
top result: **41 transactions in one day totaling $9,771** against a customer
whose normal volume is ~12/month. In a real bank this is a compromised-card
signature, and velocity is the single most valuable engineered feature in fraud
detection — which is why it's worth being able to write it in SQL.

### Q5 — Repeat contacts on the *same issue*

A self-join finds customers who came back about the same problem within 30 days.
`TRANSFER_FAILED` and `PAYMENT_NOT_POSTED` generate the most repeats. From
working an online banking queue, this is the metric I'd actually want on a
dashboard: a repeat contact means we didn't fix it the first time, and the
customer now knows it.

### Q7 — The service-failure gradient

| Service experience | Customers | Churn rate |
|---|---|---|
| Never contacted us | 3,527 | 4.6% |
| Contacted, all resolved | 4,566 | 14.6% |
| One unresolved case | 1,343 | 50.6% |
| **Multiple unresolved cases** | **564** | **93.6%** |

**This gradient is engineered, not discovered** — see the warning above. It's
included because the *query* is the point: this is exactly how you'd measure it
against real data, and it's the analysis that justifies a service-quality budget.

---

## Notes on the SQL itself

- **CTEs over nested subqueries** throughout — these queries are meant to be read
  and maintained by someone else.
- **Window functions over correlated subqueries.** Q6 computes month-over-month
  change with `LAG()` rather than joining the table to itself. On 1.3M rows the
  difference is not academic.
- **`NULLIF` on every division** that could hit zero.
- **No `SELECT *`.**
- Q8 wraps `ROW_NUMBER()` in a CTE because **you cannot filter on a window
  function in `WHERE`** — it hasn't been computed yet at that point in the
  execution order. That's the detail SQL screens are usually checking for.

---

## Files

```
build_db.py     builds bank.db — generation logic fully documented
queries.sql     the eight queries
results.txt     full output of every query
bank_churn.csv  the real customer dimension (public dataset)
```

Run with: `python build_db.py`, then execute `queries.sql` against `bank.db`.
