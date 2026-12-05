-- =============================================================================
-- maintenance.pkg_dq
-- -----------------------------------------------------------------------------
--   LOADED   - jest w SILVER z loaded_at >= start runu
--   SKIPPED  - byl w SILVER wczesniej (nakladajace sie okna)
--   FILTERED - pominiety regula biznesowa SILVER (operations: status <> C/X)
--   REJECTED - brak klucza albo rekord nie trafil do SILVER bez powodu
--              (issues: <pole>:MISSING / record:NOT_IN_SILVER)
-- =============================================================================

-- ---- granty na obiekty bazowe ----
grant select on stg.land_schedules              to maintenance;
grant select on stg.land_operations             to maintenance;
grant select on stg.land_disruptions            to maintenance;
grant select on stg.land_cities                 to maintenance;
grant select on stg.land_stations               to maintenance;
grant select on stg.land_carriers               to maintenance;
grant select on stg.land_train_statuses         to maintenance;
grant select on stg.land_stop_types             to maintenance;
grant select on stg.land_commercial_categories  to maintenance;
grant select on stg.land_disruption_types       to maintenance;
grant select on silver.schedule_header          to maintenance;
grant select on silver.operation_header         to maintenance;
grant select on silver.disruption_header        to maintenance;
grant select on silver.def_carrier              to maintenance;

-- ---- synonimy ----
CREATE OR REPLACE SYNONYM maintenance.land_schedules             FOR stg.land_schedules;
CREATE OR REPLACE SYNONYM maintenance.land_operations            FOR stg.land_operations;
CREATE OR REPLACE SYNONYM maintenance.land_disruptions           FOR stg.land_disruptions;
CREATE OR REPLACE SYNONYM maintenance.land_cities                FOR stg.land_cities;
CREATE OR REPLACE SYNONYM maintenance.land_stations              FOR stg.land_stations;
CREATE OR REPLACE SYNONYM maintenance.land_carriers              FOR stg.land_carriers;
CREATE OR REPLACE SYNONYM maintenance.land_train_statuses        FOR stg.land_train_statuses;
CREATE OR REPLACE SYNONYM maintenance.land_stop_types            FOR stg.land_stop_types;
CREATE OR REPLACE SYNONYM maintenance.land_commercial_categories FOR stg.land_commercial_categories;
CREATE OR REPLACE SYNONYM maintenance.land_disruption_types      FOR stg.land_disruption_types;
CREATE OR REPLACE SYNONYM maintenance.schedule_header            FOR silver.schedule_header;
CREATE OR REPLACE SYNONYM maintenance.operation_header           FOR silver.operation_header;
CREATE OR REPLACE SYNONYM maintenance.disruption_header          FOR silver.disruption_header;
CREATE OR REPLACE SYNONYM maintenance.def_carrier                FOR silver.def_carrier;


CREATE OR REPLACE PACKAGE maintenance.pkg_dq AUTHID DEFINER AS

    -- progi wolumenu: odchylenie read_count od normy
    c_vol_warn_pct  CONSTANT NUMBER := 0.30;   -- > 30% -> WARN
    c_vol_fail_pct  CONSTANT NUMBER := 0.60;   -- > 60% -> FAIL
    c_norm_weeks    CONSTANT PLS_INTEGER := 4; -- norma: ten sam dzien tygodnia, ostatnie N tygodni

    -- procedura glowna (COMMIT / ROLLBACK tylko tutaj)
    PROCEDURE p_run_all(p_pipeline_run_id IN NUMBER);

    -- kontrole pojedynczych feedow (bez COMMIT)
    PROCEDURE p_check_schedules  (p_pipeline_run_id IN NUMBER);
    PROCEDURE p_check_operations (p_pipeline_run_id IN NUMBER);
    PROCEDURE p_check_disruptions(p_pipeline_run_id IN NUMBER);
    PROCEDURE p_check_dicts      (p_pipeline_run_id IN NUMBER);

    -- norma wolumenu dla feedu i dnia pobrania (NULL = brak historii)
    FUNCTION f_expected_count(p_feed IN VARCHAR2, p_load_date IN DATE) RETURN NUMBER;

END pkg_dq;
/


CREATE OR REPLACE PACKAGE BODY maintenance.pkg_dq AS

    -- kontekst przebiegu (ustawiany w p_init)
    g_run_id     NUMBER;
    g_run_start  TIMESTAMP WITH TIME ZONE;
    g_load_date  DATE;

    -- statystyki plikow feedu w tym przebiegu
    TYPE t_files IS RECORD (
        loaded_cnt     NUMBER,   -- pliki LOADED w tym przebiegu
        failed_cnt     NUMBER,   -- pliki FAILED w tym przebiegu
        staged_cnt     NUMBER,   -- pliki, ktore po SILVER nadal sa STAGED (SILVER ich nie przyjal)
        loaded_before  NUMBER    -- 1 = dla tego dnia pobrania byl wczesniej LOADED
    );


    /**********************************************************************************************************/
    /***** p_log *****/
    /**********************************************************************************************************/
    PROCEDURE p_log(p_feed IN VARCHAR2, p_msg IN VARCHAR2) IS
    BEGIN
        DBMS_OUTPUT.PUT_LINE(RPAD('dq ' || p_feed, 32) || ' -> ' || p_msg);
    END p_log;


    /**********************************************************************************************************/
    /***** p_init - kontekst przebiegu, walidacja pipeline_run_id *****/
    /**********************************************************************************************************/
    PROCEDURE p_init(p_pipeline_run_id IN NUMBER) IS
    BEGIN
        IF p_pipeline_run_id IS NULL THEN
            RAISE_APPLICATION_ERROR(-20001, 'pkg_dq: pipeline_run_id jest pusty');
        END IF;

        SELECT r.id, r.start_time, TRUNC(r.run_date)
        INTO   g_run_id, g_run_start, g_load_date
        FROM   pipeline_run r
        WHERE  r.id = p_pipeline_run_id;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(-20002,
                'pkg_dq: brak pipeline_run o id = ' || p_pipeline_run_id);
    END p_init;


    /**********************************************************************************************************/
    /***** f_files - pliki feedu obsluzone w tym przebiegu *****/
    /**********************************************************************************************************/
    FUNCTION f_files(p_feed IN VARCHAR2) RETURN t_files IS
        v_res t_files;
    BEGIN
        SELECT NVL(SUM(CASE WHEN l.status IN ('STAGED','LOADED')  THEN 1 ELSE 0 END), 0),
               NVL(SUM(CASE WHEN l.status IN ('FAILED','INVALID') THEN 1 ELSE 0 END), 0),
               NVL(SUM(CASE WHEN l.status = 'STAGED'              THEN 1 ELSE 0 END), 0)
        INTO   v_res.loaded_cnt, v_res.failed_cnt, v_res.staged_cnt
        FROM   stg_load_log l
        WHERE  l.feed      = p_feed
          AND  l.load_mode = 'DAILY'
          AND  l.loaded_at >= g_run_start;

        SELECT CASE WHEN EXISTS (
                   SELECT 1 FROM stg_load_log l
                   WHERE  l.feed      = p_feed
                     AND  l.load_mode = 'DAILY'
                     AND  l.part_date = g_load_date
                     AND  l.status    = 'LOADED'
                     AND  l.loaded_at < g_run_start)
               THEN 1 ELSE 0 END
        INTO   v_res.loaded_before
        FROM   dual;

        RETURN v_res;
    END f_files;


    /**********************************************************************************************************/
    /***** f_expected_count - norma wolumenu *****/
    /**********************************************************************************************************/
    FUNCTION f_expected_count(p_feed IN VARCHAR2, p_load_date IN DATE) RETURN NUMBER IS
        v_avg NUMBER;
    BEGIN
        -- ten sam dzien tygodnia z ostatnich c_norm_weeks tygodni,
        -- najnowszy wynik dla dnia, tylko udane przebiegi, bez FAIL i bez pustych ladowan
        SELECT ROUND(AVG(x.read_count))
        INTO   v_avg
        FROM (
            SELECT d.read_count
            FROM   dq_load_result d
            JOIN   pipeline_run   r ON r.id = d.pipeline_run_id
            WHERE  d.feed        = p_feed
              AND  d.load_date  IN (SELECT p_load_date - 7 * LEVEL FROM dual CONNECT BY LEVEL <= c_norm_weeks)
              AND  d.files_count > 0
              AND  d.severity   <> 'FAIL'
              AND  r.status      = 'SUCCESS'
            QUALIFY ROW_NUMBER() OVER (PARTITION BY d.load_date ORDER BY d.checked_at DESC) = 1
        ) x;

        RETURN v_avg;   -- NULL, gdy brak historii
    END f_expected_count;


    /**********************************************************************************************************/
    /***** f_severity *****/
    /**********************************************************************************************************/
    FUNCTION f_severity(p_files      IN t_files,
                        p_read       IN NUMBER,
                        p_loaded     IN NUMBER,
                        p_skipped    IN NUMBER,
                        p_filtered   IN NUMBER,
                        p_rejected   IN NUMBER,
                        p_warning    IN NUMBER,
                        p_not_silver IN NUMBER,
                        p_expected   IN NUMBER) RETURN VARCHAR2 IS
        v_dev NUMBER;
    BEGIN
        -- brak nowych plikow: OK gdy dzien byl juz zaladowany, inaczej FAIL
        IF p_files.loaded_cnt = 0 AND p_files.failed_cnt = 0 THEN
            RETURN CASE WHEN p_files.loaded_before = 1 THEN 'OK' ELSE 'FAIL' END;
        END IF;

        IF p_files.failed_cnt > 0                                         -- plik sie nie zaladowal
           OR p_files.staged_cnt > 0                                      -- SILVER nie przyjal pliku
           OR p_not_silver > 0                                            -- rekord zgubiony bez powodu
           OR p_read <> p_loaded + p_skipped + p_filtered + p_rejected    -- bilans sie nie zamyka
        THEN
            RETURN 'FAIL';
        END IF;

        IF p_expected IS NOT NULL AND p_expected > 0 THEN
            v_dev := ABS(p_read - p_expected) / p_expected;
            IF v_dev > c_vol_fail_pct THEN RETURN 'FAIL'; END IF;
            IF v_dev > c_vol_warn_pct THEN RETURN 'WARN'; END IF;
        END IF;

        IF p_rejected > 0 OR p_warning > 0 OR p_expected IS NULL THEN
            RETURN 'WARN';
        END IF;

        RETURN 'OK';
    END f_severity;


    /**********************************************************************************************************/
    /***** p_evaluate - wspolny przebieg kontroli feedu *****/
    /*  p_cur zwraca: bucket (LOADED/SKIPPED/FILTERED/REJECTED), issues, rec (JSON rekordu z problemem)         */
    /**********************************************************************************************************/
    PROCEDURE p_evaluate(p_feed IN VARCHAR2, p_files IN t_files, p_cur IN OUT SYS_REFCURSOR) IS
        v_bucket     VARCHAR2(10);
        v_issues     VARCHAR2(1000);
        v_rec        CLOB;
        v_id         dq_load_result.id%TYPE;
        v_read       NUMBER := 0;
        v_loaded     NUMBER := 0;
        v_skipped    NUMBER := 0;
        v_filtered   NUMBER := 0;
        v_rejected   NUMBER := 0;
        v_warning    NUMBER := 0;
        v_not_silver NUMBER := 0;
        v_expected   NUMBER;
        v_severity   dq_load_result.severity%TYPE;
    BEGIN
        -- naglowek zakladany od razu (potrzebny id dla szczegolow); liczniki na koncu
        INSERT INTO dq_load_result
            (pipeline_run_id, load_date, feed, files_count, read_count, severity, checked_at)
        VALUES
            (g_run_id, g_load_date, p_feed, p_files.loaded_cnt, 0, 'OK', pkg_tool.f_now_warsaw)
        RETURNING id INTO v_id;

        IF p_cur%ISOPEN THEN
            LOOP
                FETCH p_cur INTO v_bucket, v_issues, v_rec;
                EXIT WHEN p_cur%NOTFOUND;

                v_read := v_read + 1;
                CASE v_bucket
                    WHEN 'LOADED'   THEN v_loaded   := v_loaded   + 1;
                    WHEN 'SKIPPED'  THEN v_skipped  := v_skipped  + 1;
                    WHEN 'FILTERED' THEN v_filtered := v_filtered + 1;
                    WHEN 'REJECTED' THEN v_rejected := v_rejected + 1;
                END CASE;

                IF v_bucket = 'REJECTED' THEN
                    IF v_issues LIKE '%NOT_IN_SILVER%' THEN
                        v_not_silver := v_not_silver + 1;
                    END IF;
                    INSERT INTO dq_load_issue (dqlr_id, issue_type, issues, payload_snippet)
                    VALUES (v_id, 'REJECTED', v_issues, v_rec);
                ELSIF v_issues IS NOT NULL AND v_bucket IN ('LOADED','SKIPPED') THEN
                    v_warning := v_warning + 1;
                    INSERT INTO dq_load_issue (dqlr_id, issue_type, issues, payload_snippet)
                    VALUES (v_id, 'WARNING', v_issues, v_rec);
                END IF;
            END LOOP;
            CLOSE p_cur;
        END IF;

        v_expected := CASE WHEN p_files.loaded_cnt > 0 THEN f_expected_count(p_feed, g_load_date) END;
        v_severity := f_severity(p_files, v_read, v_loaded, v_skipped, v_filtered,
                                 v_rejected, v_warning, v_not_silver, v_expected);

        UPDATE dq_load_result
        SET    read_count     = v_read,
               loaded_count   = v_loaded,
               skipped_count  = v_skipped,
               filtered_count = v_filtered,
               rejected_count = v_rejected,
               warning_count  = v_warning,
               expected_count = v_expected,
               severity       = v_severity
        WHERE  id = v_id;

        p_log(p_feed, v_severity || '  files=' || p_files.loaded_cnt || '/err=' || p_files.failed_cnt
                      || '/staged=' || p_files.staged_cnt
                      || '  read=' || v_read || ' loaded=' || v_loaded || ' skipped=' || v_skipped
                      || ' filtered=' || v_filtered || ' rejected=' || v_rejected
                      || ' warning=' || v_warning || ' expected=' || NVL(TO_CHAR(v_expected), '-'));
    EXCEPTION
        WHEN OTHERS THEN
            IF p_cur%ISOPEN THEN CLOSE p_cur; END IF;
            RAISE;
    END p_evaluate;


    /**********************************************************************************************************/
    /***** p_check_schedules *****/
    /**********************************************************************************************************/
    PROCEDURE p_check_schedules(p_pipeline_run_id IN NUMBER) IS
        c_feed CONSTANT VARCHAR2(30) := 'schedules';
        v_files t_files;
        v_cur   SYS_REFCURSOR;
    BEGIN
        p_init(p_pipeline_run_id);
        v_files := f_files(c_feed);

        IF v_files.loaded_cnt > 0 THEN
            OPEN v_cur FOR
                WITH src AS (
                    SELECT j.schedule_id, j.order_id, j.train_order_id,
                           to_date(j.operating_date, 'YYYY-MM-DD') AS operating_date,
                           j.carrier_code
                    FROM land_schedules s,
                         json_table(s.payload, '$.routes[*]'
                             columns (
                                 schedule_id    number              path '$.scheduleId',
                                 order_id       number              path '$.orderId',
                                 train_order_id number              path '$.trainOrderId',
                                 carrier_code   varchar2(4000 char) path '$.carrierCode',
                                 nested path '$.operatingDates[*]'
                                     columns (operating_date varchar2(4000 char) path '$')
                             )) j
                    QUALIFY ROW_NUMBER() OVER (
                        PARTITION BY j.operating_date, j.schedule_id, j.order_id, j.train_order_id
                        ORDER BY 1) = 1
                ),
                cls AS (
                    SELECT s.*,
                           CASE
                               WHEN s.schedule_id IS NULL OR s.order_id IS NULL
                                 OR s.train_order_id IS NULL OR s.operating_date IS NULL THEN 'REJECTED'
                               WHEN t.loaded_at >= g_run_start THEN 'LOADED'
                               WHEN t.loaded_at IS NOT NULL    THEN 'SKIPPED'
                               ELSE 'REJECTED'
                           END AS bucket,
                           CASE
                               WHEN s.schedule_id IS NULL OR s.order_id IS NULL
                                 OR s.train_order_id IS NULL OR s.operating_date IS NULL THEN
                                   RTRIM(  CASE WHEN s.schedule_id    IS NULL THEN 'schedule_id:MISSING,'    END
                                        || CASE WHEN s.order_id       IS NULL THEN 'order_id:MISSING,'       END
                                        || CASE WHEN s.train_order_id IS NULL THEN 'train_order_id:MISSING,' END
                                        || CASE WHEN s.operating_date IS NULL THEN 'operating_date:MISSING,' END, ',')
                               WHEN t.loaded_at IS NULL THEN 'record:NOT_IN_SILVER'
                               WHEN s.carrier_code IS NOT NULL
                                AND NOT EXISTS (SELECT 1 FROM def_carrier d WHERE d.code = s.carrier_code)
                                    THEN 'carrier_code:UNKNOWN_DICT_REF'
                           END AS issues
                    FROM src s
                    LEFT JOIN schedule_header t
                           ON t.operating_date = s.operating_date
                          AND t.schedule_id    = s.schedule_id
                          AND t.order_id       = s.order_id
                          AND t.train_order_id = s.train_order_id
                )
                SELECT bucket, issues,
                       CASE WHEN issues IS NOT NULL THEN
                           JSON_OBJECT('scheduleId'    VALUE schedule_id,
                                       'orderId'       VALUE order_id,
                                       'trainOrderId'  VALUE train_order_id,
                                       'operatingDate' VALUE TO_CHAR(operating_date, 'YYYY-MM-DD'),
                                       'carrierCode'   VALUE carrier_code
                                       RETURNING CLOB)
                       END AS rec
                FROM cls;
        END IF;

        p_evaluate(c_feed, v_files, v_cur);
    END p_check_schedules;


    /**********************************************************************************************************/
    /***** p_check_operations *****/
    /*  FILTERED: kurs nie wszedl, bo status <> C/X (kurs w trakcie albo Q nie spelniajacy warunkow SILVER)    */
    /**********************************************************************************************************/
    PROCEDURE p_check_operations(p_pipeline_run_id IN NUMBER) IS
        c_feed CONSTANT VARCHAR2(30) := 'operations';
        v_files t_files;
        v_cur   SYS_REFCURSOR;
    BEGIN
        p_init(p_pipeline_run_id);
        v_files := f_files(c_feed);

        IF v_files.loaded_cnt > 0 THEN
            OPEN v_cur FOR
                WITH src AS (
                    SELECT j.schedule_id, j.order_id, j.train_order_id,
                           to_date(j.operating_date, 'YYYY-MM-DD') AS operating_date,
                           j.train_status
                    FROM land_operations s,
                         json_table(s.payload, '$'
                             columns (
                                 snapshot_ts timestamp with time zone path '$.generatedAt',
                                 nested path '$.trains[*]' columns (
                                     schedule_id    number              path '$.scheduleId',
                                     order_id       number              path '$.orderId',
                                     train_order_id number              path '$.trainOrderId',
                                     operating_date varchar2(4000 char) path '$.operatingDate',
                                     train_status   varchar2(4000 char) path '$.trainStatus'
                                 )
                             )) j
                    QUALIFY ROW_NUMBER() OVER (
                        PARTITION BY j.operating_date, j.schedule_id, j.order_id, j.train_order_id
                        ORDER BY j.snapshot_ts DESC) = 1          -- najswiezszy snapshot, jak w SILVER
                ),
                cls AS (
                    SELECT s.*,
                           CASE
                               WHEN s.schedule_id IS NULL OR s.order_id IS NULL
                                 OR s.train_order_id IS NULL OR s.operating_date IS NULL THEN 'REJECTED'
                               WHEN t.loaded_at >= g_run_start THEN 'LOADED'
                               WHEN t.loaded_at IS NOT NULL    THEN 'SKIPPED'
                               WHEN NVL(s.train_status, '-') NOT IN ('C','X') THEN 'FILTERED'
                               ELSE 'REJECTED'
                           END AS bucket,
                           CASE
                               WHEN s.schedule_id IS NULL OR s.order_id IS NULL
                                 OR s.train_order_id IS NULL OR s.operating_date IS NULL THEN
                                   RTRIM(  CASE WHEN s.schedule_id    IS NULL THEN 'schedule_id:MISSING,'    END
                                        || CASE WHEN s.order_id       IS NULL THEN 'order_id:MISSING,'       END
                                        || CASE WHEN s.train_order_id IS NULL THEN 'train_order_id:MISSING,' END
                                        || CASE WHEN s.operating_date IS NULL THEN 'operating_date:MISSING,' END, ',')
                               WHEN t.loaded_at IS NULL
                                AND NVL(s.train_status, '-') IN ('C','X') THEN 'record:NOT_IN_SILVER'
                           END AS issues
                    FROM src s
                    LEFT JOIN operation_header t
                           ON t.operating_date = s.operating_date
                          AND t.schedule_id    = s.schedule_id
                          AND t.order_id       = s.order_id
                          AND t.train_order_id = s.train_order_id
                )
                SELECT bucket, issues,
                       CASE WHEN issues IS NOT NULL THEN
                           JSON_OBJECT('scheduleId'    VALUE schedule_id,
                                       'orderId'       VALUE order_id,
                                       'trainOrderId'  VALUE train_order_id,
                                       'operatingDate' VALUE TO_CHAR(operating_date, 'YYYY-MM-DD'),
                                       'trainStatus'   VALUE train_status
                                       RETURNING CLOB)
                       END AS rec
                FROM cls;
        END IF;

        p_evaluate(c_feed, v_files, v_cur);
    END p_check_operations;


    /**********************************************************************************************************/
    /***** p_check_disruptions *****/
    /**********************************************************************************************************/
    PROCEDURE p_check_disruptions(p_pipeline_run_id IN NUMBER) IS
        c_feed CONSTANT VARCHAR2(30) := 'disruptions';
        v_files t_files;
        v_cur   SYS_REFCURSOR;
    BEGIN
        p_init(p_pipeline_run_id);
        v_files := f_files(c_feed);

        IF v_files.loaded_cnt > 0 THEN
            OPEN v_cur FOR
                WITH src AS (
                    SELECT j.disruption_id,
                           to_date(j.operating_date, 'YYYY-MM-DD') AS operating_date
                    FROM land_disruptions s,
                         json_table(s.payload, '$.disruptions[*]'
                             columns (
                                 disruption_id number           path '$.disruptionId',
                                 nested path '$.affectedRoutes[*]'
                                     columns (operating_date varchar2(4000 char) path '$.operatingDate')
                             )) j
                    QUALIFY ROW_NUMBER() OVER (
                        PARTITION BY j.operating_date, j.disruption_id ORDER BY 1) = 1
                ),
                cls AS (
                    SELECT s.*,
                           CASE
                               WHEN s.disruption_id IS NULL OR s.operating_date IS NULL THEN 'REJECTED'
                               WHEN t.loaded_at >= g_run_start THEN 'LOADED'
                               WHEN t.loaded_at IS NOT NULL    THEN 'SKIPPED'
                               ELSE 'REJECTED'
                           END AS bucket,
                           CASE
                               WHEN s.disruption_id IS NULL OR s.operating_date IS NULL THEN
                                   RTRIM(  CASE WHEN s.disruption_id  IS NULL THEN 'disruption_id:MISSING,'  END
                                        || CASE WHEN s.operating_date IS NULL THEN 'operating_date:MISSING,' END, ',')
                               WHEN t.loaded_at IS NULL THEN 'record:NOT_IN_SILVER'
                           END AS issues
                    FROM src s
                    LEFT JOIN disruption_header t      -- klucz SILVER: YYYYMMDD * 1000000 + disruption_id
                           ON t.id = TO_NUMBER(TO_CHAR(s.operating_date, 'YYYYMMDD')) * 1000000 + s.disruption_id
                )
                SELECT bucket, issues,
                       CASE WHEN issues IS NOT NULL THEN
                           JSON_OBJECT('disruptionId'  VALUE disruption_id,
                                       'operatingDate' VALUE TO_CHAR(operating_date, 'YYYY-MM-DD')
                                       RETURNING CLOB)
                       END AS rec
                FROM cls;
        END IF;

        p_evaluate(c_feed, v_files, v_cur);
    END p_check_disruptions;


    /**********************************************************************************************************/
    /***** p_check_dicts - slowniki: liczniki i wolumen (MERGE -> kazda pozycja = LOADED) *****/
    /**********************************************************************************************************/
    PROCEDURE p_check_dicts(p_pipeline_run_id IN NUMBER) IS
        TYPE t_dict IS RECORD (feed VARCHAR2(30), sql_text VARCHAR2(1000));
        TYPE t_dicts IS TABLE OF t_dict;

        -- nazwy tabel i sciezek sa stalymi w kodzie (bez danych z zewnatrz)
        c_obj CONSTANT VARCHAR2(1000) :=
            'SELECT ''LOADED'', NULL, NULL FROM %T l, '
         || 'json_table(pkg_tool.f_json_obj_to_kv(json_query(l.payload, ''%P'' returning clob)), '
         || '''$[*]'' columns (n for ordinality)) j';
        c_arr CONSTANT VARCHAR2(1000) :=
            'SELECT ''LOADED'', NULL, NULL FROM %T l, '
         || 'json_table(l.payload, ''%P'' columns (n for ordinality)) j';

        v_dicts t_dicts := t_dicts(
            t_dict('carriers',              REPLACE(REPLACE(c_arr, '%T', 'land_carriers'),              '%P', '$.carriers[*]')),
            t_dict('cities',                REPLACE(REPLACE(c_arr, '%T', 'land_cities'),                '%P', '$.cities[*]')),
            t_dict('stations',              REPLACE(REPLACE(c_arr, '%T', 'land_stations'),              '%P', '$.stations[*]')),
            t_dict('stop_types',            REPLACE(REPLACE(c_arr, '%T', 'land_stop_types'),            '%P', '$.stopTypes[*]')),
            t_dict('commercial_categories', REPLACE(REPLACE(c_arr, '%T', 'land_commercial_categories'), '%P', '$.commercialCategories[*]')),
            t_dict('train_statuses',        REPLACE(REPLACE(c_obj, '%T', 'land_train_statuses'),        '%P', '$.trainStatuses')),
            t_dict('disruption_types',      REPLACE(REPLACE(c_obj, '%T', 'land_disruption_types'),      '%P', '$.disruptionTypes'))
        );
        v_files t_files;
        v_cur   SYS_REFCURSOR;
    BEGIN
        p_init(p_pipeline_run_id);

        FOR i IN 1 .. v_dicts.COUNT LOOP
            v_files := f_files(v_dicts(i).feed);
            IF v_files.loaded_cnt > 0 THEN
                OPEN v_cur FOR v_dicts(i).sql_text;
            END IF;
            p_evaluate(v_dicts(i).feed, v_files, v_cur);
        END LOOP;
    END p_check_dicts;


    /**********************************************************************************************************/
    /***** p_run_all - procedura glowna *****/
    /**********************************************************************************************************/
    PROCEDURE p_run_all(p_pipeline_run_id IN NUMBER) IS
    BEGIN
        EXECUTE IMMEDIATE 'ALTER SESSION DISABLE PARALLEL DML';
        p_init(p_pipeline_run_id);

        -- idempotentnosc: wyniki tego przebiegu liczone od zera (kaskada czysci dq_load_issue)
        DELETE FROM dq_load_result WHERE pipeline_run_id = p_pipeline_run_id;

        p_check_dicts(p_pipeline_run_id);
        p_check_schedules(p_pipeline_run_id);
        p_check_operations(p_pipeline_run_id);
        p_check_disruptions(p_pipeline_run_id);

        COMMIT;
    EXCEPTION
        WHEN OTHERS THEN
            ROLLBACK;
            DBMS_OUTPUT.PUT_LINE('=== DQ check ERROR - ROLLBACK: ' || SQLERRM);
            RAISE;
    END p_run_all;

END pkg_dq;
/

GRANT EXECUTE ON maintenance.pkg_dq TO DEV_APP;