-- =============================================================================
-- maintenance.dq_load_result  (skrot: dqlr)
-- -----------------------------------------------------------------------------
-- Kontrola jakosci ladowania STG -> SILVER (tor DAILY), liczona PO silver_load.
-- Jeden wiersz = (pipeline_run_id, feed).
-- Pliki przebiegu: stg_load_log (load_mode='DAILY', loaded_at >= start runu).
-- Koszyki (kazdy rekord STG trafia do dokladnie jednego):
--   loaded   - nowy, wszedl do SILVER
--   skipped  - juz istnial w SILVER (nakladajace sie okna, insert-only)
--   filtered - pominiety swiadomie przez regule biznesowa SILVER (np. kurs w trakcie)
--   rejected - nie wszedl przez brak danych obowiazkowych (lista w dq_load_issue)
-- Bilans: read = loaded + skipped + filtered + rejected; niezgodnosc -> severity FAIL
-- (liczone w pakiecie, nie przez CHECK - wiersz ma sie zapisac).
-- warning_count zawiera sie w loaded + skipped (nie wchodzi do bilansu).
-- =============================================================================

CREATE TABLE maintenance.dq_load_result (
    id               NUMBER GENERATED ALWAYS AS IDENTITY,
    pipeline_run_id  NUMBER                    NOT NULL,   -- FK do pipeline_run
    load_date        DATE                      NOT NULL,   -- dzien pobrania (date= / part_date)
    feed             VARCHAR2(30 CHAR)         NOT NULL,   -- schedules/operations/disruptions/dict:<name>
    files_count      NUMBER                    NOT NULL,   -- pliki obsluzone w tym przebiegu (0 = brak)
    read_count       NUMBER                    NOT NULL,   -- rekordy odczytane ze STG
    loaded_count     NUMBER        DEFAULT 0   NOT NULL,   -- nowe w SILVER
    skipped_count    NUMBER        DEFAULT 0   NOT NULL,   -- juz istniejace (insert-only)
    filtered_count   NUMBER        DEFAULT 0   NOT NULL,   -- pominiete regula biznesowa SILVER
    rejected_count   NUMBER        DEFAULT 0   NOT NULL,   -- brak danych obowiazkowych
    warning_count    NUMBER        DEFAULT 0   NOT NULL,   -- weszly, ale z ostrzezeniem
    expected_count   NUMBER,                               -- norma wolumenu (NULL gdy brak historii)
    severity         VARCHAR2(10 CHAR)         NOT NULL,   -- OK / WARN / FAIL
    checked_at       TIMESTAMP WITH TIME ZONE  NOT NULL,   -- Europe/Warsaw (pkg_tool.f_now_warsaw)
    CONSTRAINT pk_dqlr_id PRIMARY KEY (id),
    CONSTRAINT fk_dqlr_pipeline_run_id FOREIGN KEY (pipeline_run_id)
        REFERENCES maintenance.pipeline_run (id),
    CONSTRAINT uq_dqlr_piru_feed UNIQUE (pipeline_run_id, feed),
    CONSTRAINT chk_dqlr_severity CHECK (severity IN ('OK','WARN','FAIL')),
    CONSTRAINT chk_dqlr_counts CHECK (
            files_count >= 0 AND read_count >= 0
        AND loaded_count >= 0 AND skipped_count >= 0
        AND filtered_count >= 0 AND rejected_count >= 0
        AND warning_count >= 0 AND NVL(expected_count, 0) >= 0)
);

CREATE INDEX maintenance.idx_dq_load_result_feed_loda
    ON maintenance.dq_load_result (feed, load_date);

COMMENT ON TABLE  maintenance.dq_load_result IS
    'Kontrola jakości ładowania STG -> SILVER (po silver_load) — jeden wiersz na (pipeline_run_id, feed).';
COMMENT ON COLUMN maintenance.dq_load_result.filtered_count IS
    'Rekordy pominięte świadomie przez regułę biznesową SILVER (np. kurs w trakcie) — nie błąd jakości.';
COMMENT ON COLUMN maintenance.dq_load_result.rejected_count IS
    'Rekordy, które nie weszły przez brak danych obowiązkowych; lista w dq_load_issue.';
COMMENT ON COLUMN maintenance.dq_load_result.warning_count IS
    'Zawiera się w loaded_count + skipped_count; nie wchodzi do bilansu.';
COMMENT ON COLUMN maintenance.dq_load_result.checked_at IS
    'Czas wyliczenia kontroli, strefa Europe/Warsaw (ustawiany w pakiecie).';

GRANT SELECT, INSERT, DELETE ON maintenance.dq_load_result TO DEV_APP;