# =============================================================================
# pkp_daily.py — dzienny DAG Airflow dla pipeline'u PKP
# -----------------------------------------------------------------------------
# Orkiestracja pełnego przebiegu dobowego (cron 06:00):
#   ingest (słowniki, rozkłady, operacje, utrudnienia) -> upload do OCI ->
#   staging -> SILVER -> GOLD (wymiary + fakty dzienne) -> maintenance
#   (reorg tabel i indeksów) -> raport (Excel/PDF na maila).
#
# Każdy krok jest audytowany w maintenance.pipeline_run(_step) przez callbacki
# (start/success/failure/skipped); finalize_success / finalize_error domykają
# run. keepalive_dev na końcu podtrzymuje instancję DEV (zapytanie SELECT 1),
# by Always Free ADB nie usnęła z braku aktywności.
# pkp_daily.py — dzienny pipeline PKP: ingest -> upload -> stg -> silver -> gold -> maintenance -> raport
# =============================================================================

from datetime import datetime, timedelta

from airflow import DAG
from airflow.operators.python import PythonOperator
from airflow.utils.trigger_rule import TriggerRule
from airflow.decorators import task

from audit import (
    SET_RUN_DATE_TASK, create_pipeline_run,
    on_task_start, on_task_success, on_task_failure, on_task_skipped,
    finalize_pipeline_success, finalize_pipeline_error,
)

MAINT_SCHEMAS = ["SILVER", "GOLD", "MAINTENANCE"]
# ── retry / timeout per task (jedno miejsce do strojenia) ──
#   timeout w minutach; retries = ile razy ponowic (0 = bez retry)
RETRY_DELAY_MIN = 5
TASK_CFG = {
    SET_RUN_DATE_TASK:   {"timeout": 5,  "retries": 0},
    "all_dictionaries":  {"timeout": 30, "retries": 0},   # API: wlasny retry + limit API
    "schedules":         {"timeout": 30, "retries": 0},
    "operations":        {"timeout": 30, "retries": 0},
    "disruptions":       {"timeout": 30, "retries": 0},
    "upload":            {"timeout": 30, "retries": 2},   # idempotentne -> retry
    "prepare_stg":       {"timeout": 30, "retries": 2},
    "silver_load":       {"timeout": 30, "retries": 2},
    "gold_load":         {"timeout": 30, "retries": 2},
    "clear_queue":       {"timeout": 10, "retries": 1},
    "table_maintenance": {"timeout": 60, "retries": 1},
    "index_maintenance": {"timeout": 60, "retries": 1},
    "finalize_success":  {"timeout": 5,  "retries": 0},
    "finalize_error":    {"timeout": 5,  "retries": 0},
    "prepare_report":    {"timeout": 15, "retries": 0},   # raport: bez retry (drugi mail)
    "send_report":       {"timeout": 15, "retries": 0},
}

def cfg(task_id: str) -> dict:
    """Parametry operatora z TASK_CFG: execution_timeout + retries + retry_delay."""
    c = TASK_CFG[task_id]
    return {
        "execution_timeout": timedelta(minutes=c["timeout"]),
        "retries": c["retries"],
        "retry_delay": timedelta(minutes=RETRY_DELAY_MIN),
    }


def _drain(cur):
    line = cur.var(str); status = cur.var(int)
    while True:
        cur.callproc("dbms_output.get_line", (line, status))
        if status.getvalue() != 0:
            break
        print(line.getvalue())


# ── ingest / upload / load ──
def t_all_dictionaries(**_):
    from pkp_ingestion.domains.dictionaries import run_all_dictionaries
    run_all_dictionaries()

def t_schedules(**_):
    from pkp_ingestion.domains.schedules import run_schedules
    run_schedules()

def t_operations(**_):
    from pkp_ingestion.domains.operations import run_operations
    run_operations()

def t_disruptions(**_):
    from pkp_ingestion.domains.disruptions import run_disruptions
    run_disruptions()

def t_upload(**_):
    from pkp_ingestion.upload import run_upload
    run_upload()

def t_prepare_stg(**_):
    import db
    from pkp_ingestion.stg_load import prepare_stg
    with db.get_connection() as conn:
        prepare_stg(conn)

def t_silver(**_):
    import db
    with db.get_connection() as conn, conn.cursor() as cur:
        cur.callproc("dbms_output.enable", (None,))
        cur.callproc("silver.pkg_silver_load.p_load_all")
        _drain(cur)

def t_gold(**context):
    days = int(context["params"]["gold_days_back"])
    import db
    with db.get_connection() as conn, conn.cursor() as cur:
        cur.callproc("dbms_output.enable", (None,))
        cur.callproc("gold.pkg_gold_load.p_load_dimensions", [False])
        cur.callproc("gold.pkg_gold_load.p_load_facts_daily", [days])
        cur.callproc("gold.pkg_gold_load.p_load_facts_monthly", [days])
        _drain(cur)


# ── maintenance (kolejka wspoldzielona -> table PRZED index, sekwencyjnie) ──
def t_clear_queue(**_):
    import db
    with db.get_connection() as conn, conn.cursor() as cur:
        cur.callproc("dbms_output.enable", (None,))
        cur.callproc("maintenance.pkg_maintenance.p_clear_queue")
        _drain(cur)
        
def t_table_maint(**_):
    import db
    with db.get_connection() as conn, conn.cursor() as cur:
        cur.callproc("dbms_output.enable", (None,))
        for s in MAINT_SCHEMAS:
            cur.callproc("maintenance.pkg_maintenance.p_gen_table_move_schema", [s])
        try:
            cur.callproc("maintenance.pkg_maintenance.p_run_compress_queue")
        finally:
            _drain(cur)

def t_index_maint(**_):
    import db
    with db.get_connection() as conn, conn.cursor() as cur:
        cur.callproc("dbms_output.enable", (None,))
        for s in MAINT_SCHEMAS:
            cur.callproc("maintenance.pkg_maintenance.p_gen_index_rebuild_schema", [s])
        try:
            cur.callproc("maintenance.pkg_maintenance.p_run_compress_queue")
        finally:
            _drain(cur)


# ── raport: prepare (NOWY wrapper na generatory) + send (istniejacy) ──
def t_prepare_report(**context):
    # 1) kontrola jakosci danych (pkg_dq) - tylko obserwuje; blad DQ nie blokuje raportu
    import db
    run_id = context["ti"].xcom_pull(task_ids=SET_RUN_DATE_TASK, key="pipeline_run_id")
    try:
        with db.get_connection() as conn, conn.cursor() as cur:
            cur.callproc("dbms_output.enable", (None,))
            cur.callproc("maintenance.pkg_dq.p_run_all", [run_id])
            _drain(cur)
    except Exception as e:
        print(f"[dq_check] BLAD kontroli jakosci (raport idzie dalej): {e}")

    # 2) sprzatanie starych plikow raportu
    from tasks.report_excel import cleanup_reports
    for pat in ("report_steps_*.xlsx", "report_schema_sizes_*.xlsx", "summary_*.pdf",
                "report_dq_*.xlsx", "report_gold_rejects_*.xlsx", "errors_*.txt"):
        cleanup_reports(pat)


def t_send_report(**context):
    # generowanie PRZENIESIONE tutaj -> w tym momencie prepare_report jest juz SUCCESS
    from tasks.report_excel import (generate_steps_excel, generate_schema_sizes_excel, _db, 
                                    generate_dq_excel, generate_gold_rejects_excel)
    from tasks.report_pdf import generate_summary_pdf
    from tasks.send_report_tasks import send_report
    from tasks.report_errors import generate_errors_txt
    ti = context["ti"]
    run_date = ti.xcom_pull(task_ids=SET_RUN_DATE_TASK, key="run_date")
    run_id   = ti.xcom_pull(task_ids=SET_RUN_DATE_TASK, key="pipeline_run_id")
    conn = _db.get_connection()
    try:
        generate_steps_excel(run_date, run_id, conn)
        generate_schema_sizes_excel(run_date, conn)
        generate_summary_pdf(run_date, conn)
        generate_dq_excel(run_date, run_id, conn)
        generate_gold_rejects_excel(run_date, run_id, int(context["params"]["gold_days_back"]), conn)
        generate_errors_txt(run_date, run_id, conn)
    finally:
        conn.close()
    send_report(**context)

# task do utrzymania instancji DEV jako "używana"
@task(task_id="keepalive_dev", trigger_rule="all_done")
def keepalive_dev():
    import os, oracledb
    dsn = os.environ.get("KEEPALIVE_DEV_DSN")
    if not dsn:
        print("keepalive_dev: brak konfiguracji DEV — pomijam"); return
    w = os.environ["KEEPALIVE_DEV_WALLET_DIR"]
    with oracledb.connect(
        user=os.environ["KEEPALIVE_DEV_USER"],
        password=os.environ["KEEPALIVE_DEV_PASSWORD"],
        dsn=os.environ["KEEPALIVE_DEV_DSN"],
        config_dir=w, wallet_location=w,
        wallet_password=os.environ["KEEPALIVE_DEV_WALLET_PASSWORD"],
    ) as c, c.cursor() as cur:
        cur.execute("SELECT 1 FROM dual"); cur.fetchone()


default_args = {
    "pre_execute":         on_task_start,
    "on_success_callback": on_task_success,
    "on_failure_callback": on_task_failure,
    "on_skipped_callback": on_task_skipped,
    "retries":             0,     # domyslnie BEZ retry
}

with DAG(
    dag_id="pkp_daily",
    description="PKP dzienny: ingest -> upload -> stg -> silver -> gold -> maintenance -> raport",
    start_date=datetime(2026, 9, 1),
    schedule="0 6 * * *",
    catchup=False,
    max_active_runs=1,
    default_args=default_args,
    tags=["pkp", "daily", "etl"],
    params={"gold_days_back": 3},
) as dag:

    set_run_date = PythonOperator(task_id=SET_RUN_DATE_TASK, python_callable=create_pipeline_run,
                                  **cfg(SET_RUN_DATE_TASK))

    all_dictionaries = PythonOperator(task_id="all_dictionaries", python_callable=t_all_dictionaries,
                                      **cfg("all_dictionaries"))
    schedules   = PythonOperator(task_id="schedules",   python_callable=t_schedules,   **cfg("schedules"))
    operations  = PythonOperator(task_id="operations",  python_callable=t_operations,  **cfg("operations"))
    disruptions = PythonOperator(task_id="disruptions", python_callable=t_disruptions, **cfg("disruptions"))

    upload   = PythonOperator(task_id="upload",      python_callable=t_upload,      **cfg("upload"))
    prep_stg = PythonOperator(task_id="prepare_stg", python_callable=t_prepare_stg, **cfg("prepare_stg"))
    silver   = PythonOperator(task_id="silver_load", python_callable=t_silver,      **cfg("silver_load"))
    gold     = PythonOperator(task_id="gold_load",   python_callable=t_gold,        **cfg("gold_load"))

    clear_queue = PythonOperator(task_id="clear_queue",       python_callable=t_clear_queue, **cfg("clear_queue"))
    table_maint = PythonOperator(task_id="table_maintenance", python_callable=t_table_maint, **cfg("table_maintenance"))
    index_maint = PythonOperator(task_id="index_maintenance", python_callable=t_index_maint, **cfg("index_maintenance"))

    finalize_ok  = PythonOperator(task_id="finalize_success", python_callable=finalize_pipeline_success,
                                  trigger_rule=TriggerRule.ALL_SUCCESS, **cfg("finalize_success"))
    finalize_err = PythonOperator(task_id="finalize_error", python_callable=finalize_pipeline_error,
                                  trigger_rule=TriggerRule.ONE_FAILED, **cfg("finalize_error"))

    prepare_report = PythonOperator(task_id="prepare_report", python_callable=t_prepare_report,
                                    trigger_rule=TriggerRule.ALL_DONE, **cfg("prepare_report"))
    send_report    = PythonOperator(task_id="send_report", python_callable=t_send_report,
                                    trigger_rule=TriggerRule.ALL_DONE, **cfg("send_report"))

    # ── przeplyw ──
    set_run_date >> [all_dictionaries, schedules, operations, disruptions] >> upload >> prep_stg >> silver >> gold
    gold >> clear_queue >> table_maint >> index_maint

    chain = [set_run_date, all_dictionaries, schedules, operations, disruptions,
             upload, prep_stg, silver, gold, clear_queue, table_maint, index_maint]
    for t in chain:
        t >> finalize_ok
        t >> finalize_err

    [finalize_ok, finalize_err] >> prepare_report >> send_report >> keepalive_dev()