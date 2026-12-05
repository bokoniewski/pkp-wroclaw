-- ============================================================
-- R__05_job_alert.sql
-- Job DBMS_SCHEDULER: co 5 min uruchamia maintenance.pkg_alert.p_run
-- (alerty pollera: POLLER_DOWN / NO_NEW_DATA).
-- Idempotentny: DROP (jesli istnieje) + CREATE.
-- Uwaga: przy zmianie tego pliku Flyway odtworzy job ze stanem 'enabled' z pliku.
-- ============================================================

BEGIN
    BEGIN
        DBMS_SCHEDULER.DROP_JOB(job_name => 'MAINTENANCE.JOB_PKP_ALERT', force => TRUE);
    EXCEPTION
        WHEN OTHERS THEN
            IF SQLCODE != -27475 THEN RAISE; END IF;   -- job nie istnieje
    END;

    DBMS_SCHEDULER.CREATE_JOB(
        job_name        => 'MAINTENANCE.JOB_PKP_ALERT',
        job_type        => 'STORED_PROCEDURE',
        job_action      => 'MAINTENANCE.PKG_ALERT.P_RUN',
        start_date      => SYSTIMESTAMP,
        repeat_interval => 'FREQ=MINUTELY;INTERVAL=5',
        enabled         => TRUE,
        comments        => 'Alert pollera: POLLER_DOWN / NO_NEW_DATA'
    );
END;
/
