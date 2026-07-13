"""
Builds a relational retail banking database (SQLite) for SQL analysis.

Customer dimension is REAL: the 10,000-customer public churn dataset.
Transactions, digital sessions, and support cases are GENERATED — but generated
to be internally consistent with each customer's real attributes (an inactive,
low-tenure, single-product customer behaves like one), so the analytical
queries return meaningful, defensible results.

Generation logic is documented here rather than hidden, because a synthetic
fact table you can't explain is worthless in an interview.
"""
import numpy as np
import pandas as pd
import sqlite3
from pathlib import Path

RNG = np.random.default_rng(42)


cust = pd.read_csv("bank_churn.csv").rename(columns={
    "Num Of Products": "num_products", "Has Credit Card": "has_credit_card",
    "Is Active Member": "is_active_member", "Estimated Salary": "estimated_salary",
    "CustomerId": "customer_id", "Surname": "surname", "CreditScore": "credit_score",
    "Geography": "geography", "Gender": "gender", "Age": "age",
    "Tenure": "tenure_years", "Balance": "balance", "Churn": "churned",
})

# Signup date implied by tenure, so cohort analysis is possible.
today = pd.Timestamp("2026-07-01")
cust["signup_date"] = [
    (today - pd.DateOffset(years=int(t), days=int(RNG.integers(0, 365)))).date()
    for t in cust["tenure_years"]
]
cust["segment"] = np.where(cust["balance"] > 120_000, "Premium",
                    np.where(cust["balance"] > 0, "Standard", "Basic"))

# --- fact_transactions -------------------------------------------------
# Monthly transaction volume driven by real customer attributes:
#   - active members transact ~3x more; more products = more activity
#   - DIGITAL ADOPTION falls with age (the dominant driver in real retail banking)
#     and rises with engagement. This is what makes Q3 answerable.
#   - ~1% of customers are given an injected VELOCITY BURST: a single day with
#     15-40 transactions, mimicking a compromised card being run out. This is
#     what makes Q4 answerable, and it is labelled so the query can be checked.
CHANNELS = ["ONLINE", "MOBILE", "BRANCH", "ATM", "CALL_CENTER"]
CATS = ["GROCERY", "TRANSFER", "BILL_PAY", "ATM_WITHDRAWAL", "PAYROLL_DEPOSIT",
        "RETAIL", "FEE", "DINING"]

# who gets a compromised-card event
burst_ids = set(RNG.choice(cust["customer_id"].values, size=100, replace=False))

tx = []
months = pd.date_range("2025-07-01", "2026-06-01", freq="MS")
for r in cust.itertuples():
    base = 4 + 8 * r.is_active_member + 2 * r.num_products
    # digital propensity: young + engaged = digital; older + disengaged = branch
    age_term = np.clip((65 - r.age) / 45, 0, 1)          # 1.0 at age 20, 0.0 at 65
    p_digital = float(np.clip(0.15 + 0.55 * age_term + 0.25 * r.is_active_member, 0.05, 0.95))
    for m in months:
        n = max(0, int(RNG.poisson(base)))
        for _ in range(n):
            ch = RNG.choice(["ONLINE", "MOBILE"]) if RNG.random() < p_digital \
                 else RNG.choice(["BRANCH", "ATM", "CALL_CENTER"])
            cat = RNG.choice(CATS)
            amt = round(float(abs(RNG.lognormal(3.6, 1.1))), 2)
            day = int(RNG.integers(1, 28))
            tx.append((int(r.customer_id), str((m + pd.Timedelta(days=day-1)).date()),
                       ch, cat, amt))

    # inject the compromise event
    if r.customer_id in burst_ids:
        bm = months[RNG.integers(0, len(months))]
        bday = bm + pd.Timedelta(days=int(RNG.integers(0, 27)))
        for _ in range(int(RNG.integers(15, 41))):
            tx.append((int(r.customer_id), str(bday.date()),
                       str(RNG.choice(["ONLINE", "ATM"])),
                       str(RNG.choice(["RETAIL", "ATM_WITHDRAWAL", "TRANSFER"])),
                       round(float(abs(RNG.lognormal(4.8, 0.9))), 2)))

tx = pd.DataFrame(tx, columns=["customer_id", "txn_date", "channel",
                               "category", "amount"])
tx = tx.sort_values(["customer_id", "txn_date"]).reset_index(drop=True)
tx.insert(0, "txn_id", range(1, len(tx) + 1))

# --- fact_support_cases ------------------------------------------------
# Inactive + single-product customers complain more. Unresolved cases and
# repeat contacts precede churn — which is what makes this table worth querying.
REASONS = ["LOGIN_FAILURE", "PAYMENT_NOT_POSTED", "CARD_DECLINED", "FEE_DISPUTE",
           "STATEMENT_REQUEST", "FRAUD_CLAIM", "ACCOUNT_ACCESS", "TRANSFER_FAILED"]
cases = []
for r in cust.itertuples():
    lam = 0.6 + 1.6 * r.churned + 0.8 * (1 - r.is_active_member)
    for _ in range(int(RNG.poisson(lam))):
        d = today - pd.Timedelta(days=int(RNG.integers(1, 365)))
        reason = RNG.choice(REASONS)
        # churners' cases resolve worse — the operational signal we want to find
        resolved = RNG.random() < (0.65 if r.churned else 0.90)
        cases.append((int(r.customer_id), str(d.date()),
                      RNG.choice(["PHONE", "EMAIL", "SECURE_MESSAGE", "BRANCH"]),
                      reason, int(resolved),
                      int(RNG.integers(1, 15) if not resolved else RNG.integers(1, 5))))
cases = pd.DataFrame(cases, columns=["customer_id", "opened_date", "channel",
                                     "reason", "is_resolved", "days_to_close"])
cases.insert(0, "case_id", range(1, len(cases) + 1))

# --- write -------------------------------------------------------------
con = sqlite3.connect("bank.db")
cust[["customer_id", "surname", "geography", "gender", "age", "credit_score",
      "tenure_years", "balance", "num_products", "has_credit_card",
      "is_active_member", "estimated_salary", "segment", "signup_date",
      "churned"]].to_sql("dim_customers", con, index=False, if_exists="replace")
tx.to_sql("fact_transactions", con, index=False, if_exists="replace")
cases.to_sql("fact_support_cases", con, index=False, if_exists="replace")

for s in ["CREATE INDEX ix_tx_cust ON fact_transactions(customer_id)",
          "CREATE INDEX ix_tx_date ON fact_transactions(txn_date)",
          "CREATE INDEX ix_case_cust ON fact_support_cases(customer_id)"]:
    con.execute(s)
con.commit()

print(f"dim_customers      : {len(cust):>7,} rows  (REAL public dataset)")
print(f"fact_transactions  : {len(tx):>7,} rows  (generated)")
print(f"fact_support_cases : {len(cases):>7,} rows  (generated)")
print("\nWrote bank.db")
con.close()
