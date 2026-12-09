"""Thử nghiệm FinLens SDK: trả lời các điểm tài liệu không nói rõ.
Chạy: FINLENS_API_KEY=$(aws secretsmanager get-secret-value --secret-id findb/finlens-api-key --query SecretString --output text) python3 finlens_probe.py
Không in khoá API."""
import json
import traceback

import pandas as pd
import finlens

pd.set_option("display.width", 200)
pd.set_option("display.max_columns", 30)
c = finlens.client()


def probe(title, fn):
    print(f"\n===== {title} =====")
    try:
        r = fn()
        if r is not None:
            print(r)
    except Exception as e:  # noqa: BLE001
        print("LOI:", type(e).__name__, str(e)[:300])


def whoami():
    w = c.whoami()
    w = {k: v for k, v in w.items() if "key" not in k.lower()}  # bỏ mọi trường liên quan khoá
    return json.dumps(w, default=str, ensure_ascii=False)[:800]


probe("Goi dich vu", whoami)
probe("Han muc", lambda: json.dumps(c.limits(), default=str)[:800])
probe("Cac ham trong namespace", lambda: {n: [a for a in dir(getattr(c, n)) if not a.startswith("_")]
                                         for n in ["meta", "eod", "financials", "funds", "bonds", "macro"]})
probe("Ham eod.stock", lambda: [a for a in dir(c.eod.stock) if not a.startswith("_")])


def symbols():
    s = c.meta.symbols()
    out = [f"so dong: {len(s)}", f"cot: {list(s.columns)}",
           s["exchange"].value_counts(dropna=False).to_string(),
           s["kind"].value_counts(dropna=False).to_string(),
           s[s["symbol"].isin(["FLC", "ROS", "HPG", "VCB", "SSI", "BVH"])].to_string()]
    return "\n".join(out)


probe("Danh muc ma (co ma huy niem yet FLC, ROS khong?)", symbols)


def prices():
    raw = c.eod.stock.ohlcv("FLC,HPG", start="2022-03-28", end="2022-04-01", adjusted=False)
    adj = c.eod.stock.ohlcv("FLC,HPG", start="2022-03-28", end="2022-04-01", adjusted=True)
    return f"RAW\n{raw}\nADJ\n{adj}\nunits: {raw.attrs.get('finlens', {}).get('units')}\nfailed: {raw.attrs.get('finlens', {}).get('failed')}"


probe("Gia FLC (da huy) va HPG thang 3/2022", prices)
probe("Ngay giao dich dau tien cua HPG", lambda: c.eod.stock.ohlcv("HPG", start="2006-01-01", end="2008-03-31", adjusted=False).head(3))


def adj_factor():
    raw = c.eod.stock.ohlcv("HPG", start="2025-06-20", end="2025-07-03", adjusted=False).set_index("date")["close"]
    adj = c.eod.stock.ohlcv("HPG", start="2025-06-20", end="2025-07-03", adjusted=True).set_index("date")["close"]
    return pd.DataFrame({"raw": raw, "adj": adj, "ratio": (adj / raw).round(4)})


probe("He so dieu chinh quanh ngay GDKHQ co tuc CP 20% (26/06/2025)", adj_factor)
probe("Ky BCTC co san (HPG, FLC)", lambda: c.financials.periods("HPG,FLC").groupby("symbol")["year"].agg(["min", "max", "count"]))


def quarterly_basis():
    df = c.financials.statement("HPG", kind="income_statement", period="quarterly", start_year=2024, end_year=2024)
    print("cot:", list(df.columns))
    print(df.head(3).to_string())
    rev = df[df["line_item"].str.contains("Doanh thu thuần", case=False, na=False)]
    q = rev.pivot_table(index="line_item", columns="quarter", values="value", aggfunc="first")
    ann = c.financials.statement("HPG", kind="income_statement", period="annual", start_year=2024, end_year=2024)
    a = ann[ann["line_item"].str.contains("Doanh thu thuần", case=False, na=False)][["line_item", "value"]]
    return f"QUY:\n{q}\nNAM:\n{a}"


probe("So quy la rieng quy hay luy ke? (HPG 2024)", quarterly_basis)
probe("BCTC cua FLC 2021", lambda: c.financials.statement("FLC", kind="balance_sheet", period="annual", start_year=2020, end_year=2021).head(5))
probe("So chi tieu theo mau", lambda: {t: {k: len(c.financials.line_items(com_type=t, kind=k))
                                         for k in ["balance_sheet", "income_statement", "cash_flow_indirect"]}
                                      for t in ["CT", "NH", "CK", "BH"]})
probe("Han muc sau khi chay", lambda: json.dumps(c.limits(), default=str)[:400])
