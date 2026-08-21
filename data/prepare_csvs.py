"""Split the public sample-sales dataset into the three CSVs the challenge assumes were given.

Not part of the graded deliverable -- it exists so the inputs are reproducible.
The pipeline itself (load_raw.sql, dbt_sales/) treats data/*.csv as an opaque
delivery and never runs this.

Eight deliberately invalid rows are appended so the staging validation has
something to reject; they are what ANALYTICS.DATA_QUALITY_REJECTS reports.

Usage, from anywhere:

    curl -sSLo data/sales_data_sample.csv \
      https://raw.githubusercontent.com/echu-vb/manufacturing-sales-analysis/main/sales_data_sample.csv
    python3 data/prepare_csvs.py

Source: Kaggle "Sample Sales Data" (kyanyoga) -- the classicmodels teaching dataset.
"""

import csv
import datetime
import re
from pathlib import Path

# Resolved against this file, not the working directory, so the output is the same
# no matter where the script is invoked from.
HERE = Path(__file__).resolve().parent
SRC = HERE / "sales_data_sample.csv"
OUT = HERE


def slug(name):
    return re.sub(r"[^a-z0-9]+", ".", name.lower()).strip(".")


def main():
    OUT.mkdir(exist_ok=True)
    if not SRC.exists():
        raise SystemExit(f"{SRC} not found -- download it first (see the module docstring).")
    with SRC.open(encoding="latin-1", newline="") as f:
        rows = list(csv.DictReader(f))

    # No surrogate keys in the source; assign them deterministically so re-runs
    # produce identical files.
    customer_ids = {n: i for i, n in enumerate(sorted({r["CUSTOMERNAME"] for r in rows}), 1)}
    product_ids = {c: i for i, c in enumerate(sorted({r["PRODUCTCODE"] for r in rows}), 1)}

    customers = {}
    products = {}
    for r in rows:
        customers.setdefault(r["CUSTOMERNAME"], r["COUNTRY"])
        products.setdefault(r["PRODUCTCODE"], (r["PRODUCTLINE"], r["MSRP"]))

    with (OUT / "customers.csv").open("w", encoding="utf-8", newline="") as f:
        w = csv.writer(f)
        w.writerow(["CustomerID", "Name", "Email", "Country"])
        for name, country in sorted(customers.items()):
            # Email is synthesised: the source carries no email column.
            w.writerow([customer_ids[name], name, f"{slug(name)}@example.com", country])
        w.writerows([
            [9001, "", "no.name@example.com", "France"],          # missing NOT NULL name
            [9002, "Freedonia Imports", "fi@example.com", "Freedonia"],  # unresolvable country
            [1, "Duplicate Key Co", "dup@example.com", "USA"],    # duplicate CustomerID
        ])

    with (OUT / "products.csv").open("w", encoding="utf-8", newline="") as f:
        w = csv.writer(f)
        w.writerow(["ProductID", "ProductName", "Category", "Price"])
        for code, (line, msrp) in sorted(products.items()):
            w.writerow([product_ids[code], code, line, msrp])
        w.writerows([
            [9001, "S99_0001", "Planes", "-5.00"],   # negative price
            [9002, "", "Ships", "42.00"],            # missing NOT NULL name
        ])

    with (OUT / "sales.csv").open("w", encoding="utf-8", newline="") as f:
        w = csv.writer(f)
        w.writerow(["TransactionID", "Date", "CustomerID", "ProductID", "Amount"])
        for r in rows:
            d = datetime.datetime.strptime(r["ORDERDATE"], "%m/%d/%y").date()
            w.writerow([
                int(r["ORDERNUMBER"]) * 100 + int(r["ORDERLINENUMBER"]),
                d.isoformat(),
                customer_ids[r["CUSTOMERNAME"]],
                product_ids[r["PRODUCTCODE"]],
                r["SALES"],
            ])
        w.writerows([
            [99900001, "2005-01-15", 1, 1, "N/A"],          # non-numeric amount
            [99900002, "2005-13-45", 1, 1, "100.00"],       # impossible date
            [99900003, "2005-01-15", 99999, 1, "100.00"],   # orphan customer reference
        ])

    print(f"customers.csv  {len(customers)} real + 3 seeded bad")
    print(f"products.csv   {len(products)} real + 2 seeded bad")
    print(f"sales.csv      {len(rows)} real + 3 seeded bad")


if __name__ == "__main__":
    main()
