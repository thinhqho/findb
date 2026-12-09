"""Vong thu 3: sua loi loc chuoi, tim chi tieu co phieu, kiem do phu thuyet minh."""
import re
import pandas as pd
import finlens

pd.set_option("display.width", 200)
pd.set_option("display.max_columns", 20)
pd.set_option("display.max_colwidth", 50)
c = finlens.client()
KW = re.compile(r"share|outstanding|cổ phiếu|vốn hóa|vốn hoá|market_cap|eps|bvps|float|cp_", re.I)


def has_kw(df, cols):
    t = df[cols].fillna("").astype(str).agg(" ".join, axis=1)
    return t.str.contains(KW)


def run(t, f):
    print(f"\n===== {t} =====", flush=True)
    try:
        f()
    except Exception as e:  # noqa: BLE001
        print("LOI:", type(e).__name__, str(e)[:300])


def catalog():
    cat = c.financials.indicator_catalog(com_type="CT")
    print("so chi tieu CT:", len(cat))
    print(cat.loc[has_kw(cat, ["code", "label", "formula"]), ["code", "label", "group", "unit"]].to_string())


def indicators():
    df = c.financials.indicators("HPG", period="annual", start_year=2024, end_year=2024)
    print("cot:", list(df.columns))
    m = has_kw(df, ["code"] + [x for x in df.columns if x in ("label", "name")])
    print(df.loc[m].drop(columns=["symbol", "company_type"], errors="ignore").to_string())


def notes_cov():
    for sym, sec in (("HPG", "equity"), ("HPG", "revenue"), ("VCB", "loan_quality")):
        df = c.financials.notes(sym, section=sec, start_year=2014, end_year=2025)
        print(sym, sec, "so dong:", len(df),
              df.groupby("year").size().to_dict() if len(df) else {})
    df = c.financials.notes("HPG", section="equity", start_year=2023, end_year=2023)
    print(df[["code", "level", "line_item", "quarter", "value"]].head(30).to_string())


run("Chi tieu lien quan co phieu trong danh muc CT", catalog)
run("Gia tri chi tieu co phieu HPG 2024", indicators)
run("Do phu thuyet minh", notes_cov)
print("\nlimits:", c.limits()["requests_remaining"])
