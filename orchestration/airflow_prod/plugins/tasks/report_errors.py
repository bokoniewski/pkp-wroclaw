# report_errors.py
# -----------------------------------------------------------------------------
# Informacje o bledach runu dla raportu mailowego:
#   * run_summary()        - status runu + liczba taskow ERROR + feedy DQ z FAIL
#                            (do tematu i tresci maila)
#   * generate_errors_txt() - errors_{date}.txt z pelnym error_details taskow ERROR
#                            (plik powstaje TYLKO gdy sa bledy)
# Zrodlo: maintenance.pipeline_run, pipeline_run_step, dq_load_result.
# -----------------------------------------------------------------------------

import os

try:
    from report_excel import ENV, REPORTS_DIR, _db, _strip_timezone
except ImportError:
    from tasks.report_excel import ENV, REPORTS_DIR, _db, _strip_timezone


def run_summary(pipeline_run_id) -> tuple[str, int, int]:
    """(status runu, liczba taskow ERROR, liczba feedow DQ z FAIL). Blad -> UNKNOWN."""
    if not pipeline_run_id:
        return "UNKNOWN", 0, 0
    try:
        conn = _db.get_connection()
        try:
            with conn.cursor() as cur:
                cur.execute(
                    """
                    SELECT r.status,
                           (SELECT COUNT(*) FROM maintenance.pipeline_run_step s
                             WHERE s.pipeline_run_id = r.id AND s.status = 'ERROR'),
                           (SELECT COUNT(*) FROM maintenance.dq_load_result d
                             WHERE d.pipeline_run_id = r.id AND d.severity = 'FAIL')
                    FROM   maintenance.pipeline_run r
                    WHERE  r.id = :run_id
                    """,
                    {"run_id": pipeline_run_id},
                )
                row = cur.fetchone()
        finally:
            conn.close()
        return (row[0], int(row[1]), int(row[2])) if row else ("UNKNOWN", 0, 0)
    except Exception as e:
        print(f"[report_errors] Nie udalo sie odczytac statusu runu: {e}")
        return "UNKNOWN", 0, 0


def generate_errors_txt(run_date: str, pipeline_run_id: int, conn):
    """
    errors_{date}.txt - pelne komunikaty (error_details) taskow ze statusem ERROR.
    Zwraca sciezke pliku albo None, gdy bledow nie ma.
    """
    rows = []
    try:
        with conn.cursor() as cur:
            cur.execute(
                """
                SELECT step_name, start_time, end_time, error_details
                FROM   maintenance.pipeline_run_step
                WHERE  pipeline_run_id = :run_id
                  AND  status = 'ERROR'
                ORDER  BY start_time
                """,
                {"run_id": pipeline_run_id},
            )
            for step, start_t, end_t, details in cur:
                text = details.read() if hasattr(details, "read") else (details or "")
                rows.append((step, start_t, end_t, text))
    except Exception as e:
        print(f"[report_errors] Blad odczytu bledow taskow: {e}")
        return None

    if not rows:
        print("[report_errors] Brak taskow z ERROR - plik bledow nie powstaje")
        return None

    file_path = os.path.join(REPORTS_DIR, f"errors_{run_date}.txt")
    with open(file_path, "w", encoding="utf-8") as f:
        f.write(f"Bledy taskow pipeline PKP [{ENV}] - {run_date} (pipeline_run_id={pipeline_run_id})\n")
        f.write(f"Liczba taskow z ERROR: {len(rows)}\n")
        f.write("=" * 80 + "\n\n")
        for step, start_t, end_t, text in rows:
            f.write(f"### TASK: {step}\n")
            f.write(f"Start: {_strip_timezone(start_t)} | Koniec: {_strip_timezone(end_t)}\n\n")
            f.write(text.rstrip() + "\n")
            f.write("\n" + "-" * 80 + "\n\n")
    print(f"[report_errors] Zapisano: {file_path} ({len(rows)} bledow)")
    return file_path