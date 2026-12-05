-- ============================================================
-- V10__app_config.sql
-- Konfiguracja srodowiskowa (klucz -> wartosc), czytana przez pakiety
-- (np. maintenance.pkg_alert.f_config).
-- Wartosci NIE sa w repo - wstawiane recznie, raz na srodowisko (DEV / PROD).
-- ============================================================

CREATE TABLE maintenance.app_config (
    id            NUMBER GENERATED ALWAYS AS IDENTITY,
    config_key    VARCHAR2(50)   NOT NULL,
    config_value  VARCHAR2(500)  NOT NULL,
    description   VARCHAR2(200),
    CONSTRAINT pk_apco_id         PRIMARY KEY (id),
    CONSTRAINT uq_apco_config_key UNIQUE (config_key)
);


-- ============================================================
-- UWAGA: WYMAGANE RECZNE WPISY (raz na srodowisko, poza Flyway)
-- Podmien wartosci <...> na wlasne i odpal jako ADMIN / wlasciciel.
-- Bez tych wpisow pkg_alert nie wysle maila (MAIL ERR [OPEN/MAIL/RCPT]).
-- ============================================================
--
-- INSERT INTO maintenance.app_config (config_key, config_value, description)
-- VALUES ('ALERT_SMTP_HOST', 'smtp.email.<region>.oci.oraclecloud.com', 'Host SMTP OCI Email Delivery');
--
-- INSERT INTO maintenance.app_config (config_key, config_value, description)
-- VALUES ('ALERT_SMTP_PORT', '587', 'Port SMTP (STARTTLS)');
--
-- INSERT INTO maintenance.app_config (config_key, config_value, description)
-- VALUES ('ALERT_SMTP_CRED', '<NAZWA_CREDENTIALU>', 'Nazwa credentialu DBMS_CLOUD (w schemacie MAINTENANCE)');
--
-- INSERT INTO maintenance.app_config (config_key, config_value, description)
-- VALUES ('ALERT_MAIL_FROM', '<nadawca@twoja-domena.pl>', 'Nadawca alertow (Approved Sender w OCI)');
--
-- INSERT INTO maintenance.app_config (config_key, config_value, description)
-- VALUES ('ALERT_MAIL_TO', '<odbiorca@domena.pl>', 'Odbiorca alertow pollera');
--
-- COMMIT;