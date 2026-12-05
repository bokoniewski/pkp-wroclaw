"""
stg_load.py
-----------
prepare_stg / prepare_stg_live: zapelniaja tabele landing STG danymi z bucketu
(daily z bucketu daily, live z bucketu live).

Statusy w maintenance.stg_load_log (object_name = klucz):
  * STAGED  - plik wczytany do stg.land_* (tor DAILY); na LOADED zmienia go
              silver.pkg_silver_load.p_mark_files_loaded('DAILY') w commicie SILVER.
  * LOADED  - DAILY: dane zatwierdzone w SILVER; LIVE: plik wczytany do landingu.
  * FAILED  - blad chwilowy (siec, OCI, baza) -> ponawiany w kolejnych przebiegach.
  * INVALID - plik trwale zly (pusty, niepoprawny JSON) -> NIE ponawiany.

Zasady:
  * Gate: pomijamy LOADED i INVALID; STAGED i FAILED ladujemy ponownie.
  * DAILY czyta ostatnie DAILY_LOOKBACK_DAYS partycji (ponawia pliki z dni awarii).
  * Slowniki = pelny stan: z nowych plikow bierzemy tylko najnowszy
    (kilka plikow slownika w landingu = duplikaty w MERGE SILVER, ORA-30926).
  * Landing = scratch: dla kazdego feedu TRUNCATE, potem ladujemy WYLACZNIE delte.
    Feed bez nowych plikow -> landing nietkniety (pkg_dq go wtedy nie czyta).
  * Commit PER plik (izolacja bledu): zly plik nie blokuje dobrych.
  * Zapis do land_* i wpis w manifescie sa w jednej transakcji.
  * loaded_at nadaje baza (SYSTIMESTAMP, UTC) - nie Python (oracledb gubi strefe).

Polaczenie do bazy jest wstrzykiwane z zewnatrz (db.get_connection()),
zeby ten modul nie byl zwiazany z konkretnym zrodlem polaczenia.
"""

from datetime import date, datetime, timedelta

import oracledb
import re

from .client.config import DATA_ENDPOINTS, DICTIONARY_ENDPOINTS, SPECIAL_DICTIONARIES
from .paths import bucket_prefix, bucket_prefix_live
from .settings import OCI_BUCKET_LIVE
from .storage.oci_reader import OciReader

# Feedy = (kategoria w buckecie, nazwa feedu == czlon nazwy tabeli land_<name>)
DICT_FEEDS = list(DICTIONARY_ENDPOINTS) + list(SPECIAL_DICTIONARIES)
DATA_FEEDS = list(DATA_ENDPOINTS)

# feedy live = tylko dane operacyjne (bez slownikow)
LIVE_FEEDS = ("operations", "disruptions")

# DAILY: dzis + N-1 dni wstecz (ponawia STAGED / FAILED z dni awarii)
DAILY_LOOKBACK_DAYS = 3

# bledy skladni JSON zglaszane przez Oracle przy JSON(:doc) -> plik trwale zly
_JSON_SYNTAX_ORA = ("ORA-40441", "ORA-40442", "ORA-40444", "ORA-40446")


class EmptyFileError(Exception):
    """Plik w buckecie bez tresci."""


def _iter_feeds():
    for name in DICT_FEEDS:
        yield "dict", name
    for name in DATA_FEEDS:
        yield "data", name


def _loaded_objects(cur, prefix: str) -> set[str]:
    """Pliki do pominiecia: LOADED (zatwierdzone) i INVALID (trwale zle)."""
    cur.setinputsizes()  # bez bindu CLOB z ewentualnej poprzedniej iteracji
    cur.execute(
        "SELECT object_name FROM maintenance.stg_load_log "
        "WHERE status IN ('LOADED','INVALID') AND object_name LIKE :p",
        p=prefix + "%",
    )
    return {row[0] for row in cur.fetchall()}


def _is_permanent_error(exc: Exception) -> bool:
    """True = plik jest zly (INVALID, nie ponawiac); False = blad chwilowy (FAILED)."""
    if isinstance(exc, EmptyFileError):
        return True
    msg = str(exc)
    return any(code in msg for code in _JSON_SYNTAX_ORA)


def _log_manifest(cur, object_name, feed, load_mode, part_date, status, nbytes, err_msg):
    cur.setinputsizes()
    # najpierw UPDATE
    cur.execute(
        """UPDATE maintenance.stg_load_log
           SET status=:st, bytes=:b, err_msg=:em, loaded_at=SYSTIMESTAMP,
               feed=:fd, load_mode=:lm, part_date=:pd
           WHERE object_name=:obj""",
        obj=object_name, fd=feed, lm=load_mode,
        pd=datetime.strptime(part_date, "%Y%m%d").date(),
        st=status, b=nbytes, em=err_msg,
    )
    if cur.rowcount == 0:               # nie bylo - wstaw
        cur.execute(
            """INSERT INTO maintenance.stg_load_log
               (object_name, feed, load_mode, part_date, status, bytes, err_msg, loaded_at)
               VALUES (:obj,:fd,:lm,:pd,:st,:b,:em,SYSTIMESTAMP)""",
            obj=object_name, fd=feed, lm=load_mode,
            pd=datetime.strptime(part_date, "%Y%m%d").date(),
            st=status, b=nbytes, em=err_msg,
        )


def _load_file(connection, cur, reader, table, object_name, feed, load_mode,
               part_date, ok_status) -> bool:
    """
    Wczytuje jeden plik do landingu + wpis w manifescie (commit per plik).
    Zwraca True przy sukcesie. Blad: INVALID (trwaly) albo FAILED (chwilowy).
    """
    try:
        doc = reader.download_text(object_name)
        if not doc or not doc.strip():
            raise EmptyFileError("EMPTY_FILE")
        clob = cur.var(oracledb.DB_TYPE_CLOB)   # surowy tekst -> CLOB, konwersja JSON() po stronie Oracle
        clob.setvalue(0, doc)
        cur.execute(
            f"INSERT INTO stg.{table} (payload) VALUES (JSON(:doc))",
            doc=clob,
        )
        _log_manifest(cur, object_name, feed, load_mode, part_date,
                      ok_status, len(doc.encode("utf-8")), None)
        connection.commit()                     # land + manifest razem
        return True
    except Exception as exc:                    # izolacja bledu per plik
        connection.rollback()                   # cofa tylko ten niepelny insert
        status = "INVALID" if _is_permanent_error(exc) else "FAILED"
        _log_manifest(cur, object_name, feed, load_mode, part_date,
                      status, None, f"{exc.__class__.__name__}: {exc}"[:4000])
        connection.commit()
        print(f"{status:7} stg.{table:28} <- {object_name} ({exc.__class__.__name__})")
        return False


def prepare_stg(connection, day: str | None = None, load_mode: str = "DAILY") -> None:
    """
    Zapelnia landing NOWYMI plikami z ostatnich DAILY_LOOKBACK_DAYS partycji.
    day        - YYYYMMDD; domyslnie dzis (pliki nazwane data ingestii).
    load_mode  - zapisywany w manifescie (DAILY).
    connection - otwarte polaczenie oracledb (np. z db.get_connection()).
    Udany plik dostaje STAGED; LOADED nadaje SILVER po zatwierdzeniu danych.
    """
    anchor = datetime.strptime(day, "%Y%m%d").date() if day else date.today()
    part_dates = [(anchor - timedelta(days=i)).strftime("%Y%m%d")
                  for i in range(DAILY_LOOKBACK_DAYS)]
    reader = OciReader()
    with connection.cursor() as cur:
        for category, name in _iter_feeds():
            table = f"land_{name}"

            # 1) nowe pliki ze wszystkich partycji okna: (object_name, part_date)
            new_objects: list[tuple[str, str]] = []
            for pd in part_dates:
                prefix = bucket_prefix(category, name, pd)
                objects = reader.list_objects(prefix)
                if not objects:
                    continue
                already = _loaded_objects(cur, prefix)
                new_objects += [(o, pd) for o in objects if o not in already]

            if not new_objects:
                print(f"==  stg.{table:26} pominieto (brak NOWYCH plikow, {DAILY_LOOKBACK_DAYS} dni)")
                continue

            # 2) slownik = pelny stan -> tylko najnowszy plik (nazwa zawiera YYYYMMDDHHMISS)
            if category == "dict":
                new_objects = [max(new_objects, key=lambda x: x[0])]

            # 3) scratch: czyscimy landing i ladujemy WYLACZNIE delte
            cur.setinputsizes()
            cur.execute(f"TRUNCATE TABLE stg.{table}")
            connection.commit()

            ok = err = 0
            for object_name, pd in new_objects:
                if _load_file(connection, cur, reader, table, object_name, name,
                              load_mode, pd, ok_status="STAGED"):
                    ok += 1
                else:
                    err += 1

            print(f"OK  stg.{table:26} <- {ok:>3} nowych (err={err}, dni={DAILY_LOOKBACK_DAYS})")


def prepare_stg_live(connection, day: str | None = None) -> None:
    """
    Landing LIVE: laduje delty z bucketu live do stg.land_<feed>_live.
    - listuje DWIE partycje: dzis + wczoraj (przelom polnocy - delty z 23:5x
      siedza pod wczorajszym date=, a poller juz pisze pod dzisiejszym),
    - gate przez maintenance.stg_load_log (LOADED / INVALID pomija, FAILED retry),
    - landing = scratch: TRUNCATE + wlanie WYLACZNIE delty,
    - commit per plik (izolacja bledu), manifest load_mode='LIVE'.
    - LIVE zapisuje od razu LOADED (STAGED -> LOADED tylko w DAILY, na razie).
    """
    anchor = datetime.strptime(day, "%Y%m%d").date() if day else date.today()
    today_str = anchor.strftime("%Y%m%d")
    yday_str  = (anchor - timedelta(days=1)).strftime("%Y%m%d")

    reader = OciReader(bucket=OCI_BUCKET_LIVE)     # osobny bucket live
    with connection.cursor() as cur:
        for name in LIVE_FEEDS:
            table = f"land_{name}_live"

            # 1) listuj obie partycje (dzis + wczoraj); gate i tak odsieje stare
            prefixes = [bucket_prefix_live("data", name, today_str),
                        bucket_prefix_live("data", name, yday_str)]
            objects: list[str] = []
            for p in prefixes:
                objects.extend(reader.list_objects(p))

            if not objects:
                print(f"--  stg.{table:28} pominieto (brak pliku)")
                continue

            # 2) gate: pomijamy LOADED i INVALID (FAILED retryujemy) - sprawdzamy oba prefiksy
            already: set[str] = set()
            for p in prefixes:
                already |= _loaded_objects(cur, p)
            new_objects = [o for o in objects if o not in already]

            if not new_objects:
                print(f"==  stg.{table:28} pominieto (brak NOWYCH plikow)")
                continue

            # 3) scratch: czyscimy landing i ladujemy WYLACZNIE delte
            cur.setinputsizes()
            cur.execute(f"TRUNCATE TABLE stg.{table}")
            connection.commit()

            ok = err = 0
            for object_name in new_objects:
                # part_date do manifestu = data z prefiksu pliku (date=YYYYMMDD w object_name)
                obj_part = _part_date_from_object(object_name, today_str)
                if _load_file(connection, cur, reader, table, object_name, name,
                              "LIVE", obj_part, ok_status="LOADED"):
                    ok += 1
                else:
                    err += 1

            print(f"OK  stg.{table:28} <- {ok:>3} nowych (err={err})")


def _part_date_from_object(object_name: str, fallback: str) -> str:
    """Wyciaga YYYYMMDD z fragmentu 'date=YYYYMMDD/' w object_name (manifest part_date)."""
    m = re.search(r"date=(\d{8})/", object_name)
    return m.group(1) if m else fallback