-- V9__alert_incident.sql
CREATE TABLE maintenance.alert_incident (
    id             NUMBER GENERATED ALWAYS AS IDENTITY,
    alert_code     VARCHAR2(30)  NOT NULL,
    opened_at      TIMESTAMP     NOT NULL,
    closed_at      TIMESTAMP,
    details        VARCHAR2(500),
    mail_open_at   TIMESTAMP,
    mail_close_at  TIMESTAMP,
    CONSTRAINT pk_alin_id          PRIMARY KEY (id),
    CONSTRAINT chk_alin_alert_code CHECK (alert_code IN ('POLLER_DOWN','NO_NEW_DATA')),
    CONSTRAINT chk_alin_dates      CHECK (closed_at IS NULL OR closed_at >= opened_at)
);

-- max 1 otwarty incydent na alert_code
CREATE UNIQUE INDEX maintenance.uq_alin_open_alert_code
    ON maintenance.alert_incident (CASE WHEN closed_at IS NULL THEN alert_code END);