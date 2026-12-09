"""Vong thu 2 FinLens: so co phieu luu hanh, thuyet minh, LCTT truc tiep, so de doi chieu WiData.
Chay: FINLENS_API_KEY=$(aws secretsmanager get-secret-value --secret-id findb/finlens-api-key \
        --query SecretString --output text) python finlens_probe2.py
Khong in khoa.
"""
import json
import re
import pandas as pd
import finlens

pd.set_option("display.width", 200)
pd.set_option("display.max_columns", 20)
pd.set_option("display.max_colwidth", 60)
c = finlens.client()


def sec(t):
    print(f"\n===== {t} =====", flush=True)


def run(t, f):
    sec(t)
    try:
        f()
    except Exception as e:  # noqa: BLE001
        print("LOI:", type(e).__name__, str(e)[:300])


KW = re.compile(r"share|stock|outstanding|cổ phiếu|cp |vốn hóa|vốn hoá|market_cap|eps|bvps|float", re.I)


def catalog():
    cat = c.financials.indicator_catalog()
    print("cot:", list(cat.columns), "so dong:", len(cat))
    gcol = [x for x in cat.columns if "group" in x]
    if gcol:
        print(cat[gcol[0]].value_counts().to_string())
    txt = cat.astype(str).agg(" ".join, axis=1)
    print(cat[txt.str.contains(KW)].to_string(max_rows=60))


def indicators():
    df = c.financials.indicators("HPG", period="annual", start_year=2023, end_year=2024)
    print("cot:", list(df.columns), "so dong:", len(df))
    txt = df.astype(str).agg(" ".join, axis=1)
    print(df[txt.str.contains(KW)].to_string(max_rows=40))


def note_sections():
    ns = c.financials.note_sections()
    print("cot:", list(ns.columns), "so dong:", len(ns))
    print(ns.head(60).to_string())


def notes_equity():
    df = c.financials.notes("HPG", section="equity", start_year=2024, end_year=2024)
    print("cot:", list(df.columns), "so dong:", len(df))
    print(df.head(50).to_string())


def cf_direct():
    df = c.financials.statement("HPG", kind="cash_flow_direct", start_year=2022, end_year=2024)
    print("so dong:", len(df), "khac null:", int(df["value"].notna().sum()))
    print(df.groupby("year")["value"].apply(lambda s: int(s.notna().sum())).to_string())


def hpg_is_2024():
    df = c.financials.statement("HPG", kind="income_statement", start_year=2024, end_year=2024)
    print(df[["item_id", "parent_id", "level", "line_item", "value"]].to_string())


def hpg_bs_2024():
    df = c.financials.statement("HPG", kind="balance_sheet", start_year=2024, end_year=2024)
    m = df["line_item"].str.contains(r"TỔNG|Tổng cộng|Vốn góp|Lợi ích|cổ đông không", case=False, regex=True)
    print(df.loc[m, ["item_id", "level", "line_item", "value"]].to_string())


def vcb_is_2024():
    df = c.financials.statement("VCB", kind="income_statement", start_year=2024, end_year=2024)
    print(df[["item_id", "level", "line_item", "value"]].head(30).to_string())


def investor_flow():
    df = c.eod.stock.investor.breakdown("HPG", start="2024-12-02", end="2024-12-06")
    print("cot:", list(df.columns))
    print(df.head(12).to_string())


run("Danh muc chi tieu (tim so CP luu hanh, von hoa, EPS)", catalog)
run("Chi tieu HPG 2023-2024 lien quan co phieu", indicators)
run("Danh sach nhom thuyet minh", note_sections)
run("Thuyet minh von chu so huu HPG 2024", notes_equity)
run("LCTT truc tiep HPG", cf_direct)
run("KQKD HPG 2024 (doi chieu WiData, hop nhat hay rieng?)", hpg_is_2024)
run("CDKT HPG 2024 (tong tai san, von gop, loi ich CDKKS)", hpg_bs_2024)
run("KQKD VCB 2024", vcb_is_2024)
run("Giao dich theo nhom NDT HPG", investor_flow)
sec("Han muc sau khi chay")
print(json.dumps(c.limits(), ensure_ascii=False, default=str))
