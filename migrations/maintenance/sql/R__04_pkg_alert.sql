-- ============================================================
-- R__04_pkg_alert.sql
-- Alerty pollera: POLLER_DOWN (ERROR) / NO_NEW_DATA (WARNING)
-- 1 mail na incydent, log incydentow w maintenance.alert_incident
-- ============================================================

CREATE OR REPLACE PACKAGE maintenance.pkg_alert AUTHID DEFINER AS

    -- === PROGI ===
    c_poller_down_min CONSTANT PLS_INTEGER  := 15;
    c_no_data_min     CONSTANT PLS_INTEGER  := 120;
    c_night_from      CONSTANT VARCHAR2(5)  := '00:30';
    c_night_to        CONSTANT VARCHAR2(5)  := '04:30';
    c_feed            CONSTANT VARCHAR2(30) := 'operations';

    PROCEDURE p_run;
END pkg_alert;
/

CREATE OR REPLACE PACKAGE BODY maintenance.pkg_alert AS

    c_poller_down CONSTANT VARCHAR2(30) := 'POLLER_DOWN';
    c_no_new_data CONSTANT VARCHAR2(30) := 'NO_NEW_DATA';

    FUNCTION f_fmt(p_ts TIMESTAMP WITH TIME ZONE) RETURN VARCHAR2 IS
    BEGIN
        RETURN NVL(TO_CHAR(p_ts AT TIME ZONE 'Europe/Warsaw', 'YYYY-MM-DD HH24:MI'), 'brak');
    END f_fmt;

    FUNCTION f_severity(p_code VARCHAR2) RETURN VARCHAR2 IS
    BEGIN
        RETURN CASE p_code WHEN c_poller_down THEN 'ERROR' ELSE 'WARNING' END;
    END f_severity;

    -- TODO: UTL_SMTP po konfiguracji OCI Email Delivery
    FUNCTION f_severity(p_code VARCHAR2) RETURN VARCHAR2 IS
    BEGIN
        RETURN CASE p_code WHEN c_poller_down THEN 'ERROR' ELSE 'WARNING' END;
    END f_severity;

    FUNCTION f_config(p_key VARCHAR2) RETURN VARCHAR2 IS
        v_val maintenance.app_config.config_value%TYPE;
    BEGIN
        SELECT config_value INTO v_val
        FROM   maintenance.app_config
        WHERE  config_key = p_key;
        RETURN v_val;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN RETURN NULL;
    END f_config;

    FUNCTION f_send_mail(p_subject VARCHAR2, p_body VARCHAR2) RETURN BOOLEAN IS
        l_conn UTL_SMTP.CONNECTION;
        l_crlf CONSTANT VARCHAR2(2) := CHR(13) || CHR(10);
        l_msg  VARCHAR2(4000);
        l_step VARCHAR2(30);
        l_host VARCHAR2(500);
        l_port PLS_INTEGER;
        l_cred VARCHAR2(500);
        l_from VARCHAR2(500);
        l_to   VARCHAR2(500);
    BEGIN
        l_step := 'CONFIG';
        l_host := f_config('ALERT_SMTP_HOST');
        l_port := TO_NUMBER(f_config('ALERT_SMTP_PORT'));
        l_cred := f_config('ALERT_SMTP_CRED');
        l_from := f_config('ALERT_MAIL_FROM');
        l_to   := f_config('ALERT_MAIL_TO');

        l_step := 'OPEN';  l_conn := UTL_SMTP.OPEN_CONNECTION(l_host, l_port);
        l_step := 'TLS';   UTL_SMTP.STARTTLS(l_conn);
        l_step := 'CRED';  UTL_SMTP.SET_CREDENTIAL(l_conn, l_cred, schemes => 'PLAIN');
        l_step := 'MAIL';  UTL_SMTP.MAIL(l_conn, l_from);
        l_step := 'RCPT';  UTL_SMTP.RCPT(l_conn, l_to);

        l_msg := 'From: PKP Alert <' || l_from || '>' || l_crlf
              || 'To: '      || l_to || l_crlf
              || 'Subject: ' || p_subject || l_crlf
              || 'MIME-Version: 1.0' || l_crlf
              || 'Content-Type: text/plain; charset=UTF-8' || l_crlf
              || l_crlf
              || p_body;

        l_step := 'DATA';  UTL_SMTP.OPEN_DATA(l_conn);
                           UTL_SMTP.WRITE_RAW_DATA(l_conn, UTL_RAW.CAST_TO_RAW(l_msg));
                           UTL_SMTP.CLOSE_DATA(l_conn);
        l_step := 'QUIT';  UTL_SMTP.QUIT(l_conn);
        RETURN TRUE;
    EXCEPTION
        WHEN OTHERS THEN
            DBMS_OUTPUT.PUT_LINE('MAIL ERR [' || l_step || ']: ' || SQLERRM);
            BEGIN UTL_SMTP.QUIT(l_conn); EXCEPTION WHEN OTHERS THEN NULL; END;
            RETURN FALSE;
    END f_send_mail;

    FUNCTION f_open_id(p_code VARCHAR2) RETURN NUMBER IS
        v_id maintenance.alert_incident.id%TYPE;
    BEGIN
        SELECT id INTO v_id
        FROM   maintenance.alert_incident
        WHERE  alert_code = p_code
        AND    closed_at IS NULL;
        RETURN v_id;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN RETURN NULL;
    END f_open_id;

    PROCEDURE p_mail_open(p_id NUMBER) IS
        v_code    maintenance.alert_incident.alert_code%TYPE;
        v_details maintenance.alert_incident.details%TYPE;
    BEGIN
        SELECT alert_code, details INTO v_code, v_details
        FROM   maintenance.alert_incident
        WHERE  id = p_id;

        IF f_send_mail('[' || f_severity(v_code) || '] PKP alert: ' || v_code, v_details) THEN
            UPDATE maintenance.alert_incident
            SET    mail_open_at = maintenance.pkg_tool.f_now_warsaw
            WHERE  id = p_id;
        END IF;
    END p_mail_open;

    PROCEDURE p_open(p_code VARCHAR2, p_details VARCHAR2) IS
        v_id maintenance.alert_incident.id%TYPE;
    BEGIN
        INSERT INTO maintenance.alert_incident (alert_code, opened_at, details)
        VALUES (p_code, maintenance.pkg_tool.f_now_warsaw, SUBSTR(p_details, 1, 500))
        RETURNING id INTO v_id;

        p_mail_open(v_id);
    END p_open;

    PROCEDURE p_close(p_id NUMBER, p_code VARCHAR2, p_details VARCHAR2) IS
    BEGIN
        UPDATE maintenance.alert_incident
        SET    closed_at = maintenance.pkg_tool.f_now_warsaw
        WHERE  id = p_id;

        IF p_code = c_poller_down
           AND f_send_mail('[OK] PKP alert: ' || p_code || ' - poller wstal', p_details) THEN
            UPDATE maintenance.alert_incident
            SET    mail_close_at = maintenance.pkg_tool.f_now_warsaw
            WHERE  id = p_id;
        END IF;
    END p_close;

    PROCEDURE p_retry_mail IS
    BEGIN
        FOR r IN (SELECT id
                  FROM   maintenance.alert_incident
                  WHERE  closed_at IS NULL
                  AND    mail_open_at IS NULL)
        LOOP
            p_mail_open(r.id);
        END LOOP;
    END p_retry_mail;

    PROCEDURE p_check_poller IS
        v_last TIMESTAMP WITH TIME ZONE;
        v_id   NUMBER := f_open_id(c_poller_down);
        v_down BOOLEAN;
    BEGIN
        SELECT MAX(created_at) INTO v_last
        FROM   maintenance.poller_heartbeat;

        v_down := v_last IS NULL
               OR v_last < SYSTIMESTAMP - NUMTODSINTERVAL(c_poller_down_min, 'MINUTE');

        IF v_down AND v_id IS NULL THEN
            p_open(c_poller_down, 'Brak heartbeatu od ' || c_poller_down_min
                                  || ' min. Ostatni: ' || f_fmt(v_last));
        ELSIF NOT v_down AND v_id IS NOT NULL THEN
            p_close(v_id, c_poller_down, 'Poller wstal. Ostatni heartbeat: ' || f_fmt(v_last));
        END IF;
    END p_check_poller;

    PROCEDURE p_check_no_data IS
        v_last TIMESTAMP WITH TIME ZONE;
        v_id   NUMBER;
        v_hm   VARCHAR2(5);
    BEGIN
        -- poller lezy -> brak danych oczywisty
        IF f_open_id(c_poller_down) IS NOT NULL THEN
            RETURN;
        END IF;

        -- noc -> nie sprawdzamy
        v_hm := TO_CHAR(SYSTIMESTAMP AT TIME ZONE 'Europe/Warsaw', 'HH24:MI');
        IF v_hm BETWEEN c_night_from AND c_night_to THEN
            RETURN;
        END IF;

        SELECT MAX(created_at) INTO v_last
        FROM   maintenance.poller_heartbeat
        WHERE  feed = c_feed
        AND    delta_count > 0;

        v_id := f_open_id(c_no_new_data);

        IF (v_last IS NULL OR v_last < SYSTIMESTAMP - NUMTODSINTERVAL(c_no_data_min, 'MINUTE'))
           AND v_id IS NULL THEN
            p_open(c_no_new_data, 'Brak nowych danych (' || c_feed || ') od '
                                  || c_no_data_min || ' min. Ostatnie: ' || f_fmt(v_last));
        ELSIF v_last >= SYSTIMESTAMP - NUMTODSINTERVAL(c_no_data_min, 'MINUTE')
              AND v_id IS NOT NULL THEN
            p_close(v_id, c_no_new_data, NULL);   -- cicho
        END IF;
    END p_check_no_data;

    PROCEDURE p_run IS
    BEGIN
        p_retry_mail;
        p_check_poller;
        p_check_no_data;
        COMMIT;
    EXCEPTION
        WHEN OTHERS THEN
            ROLLBACK;
            RAISE;
    END p_run;

END pkg_alert;
/