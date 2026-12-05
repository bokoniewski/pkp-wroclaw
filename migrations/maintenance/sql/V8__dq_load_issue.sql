-- =============================================================================
-- maintenance.dq_load_issue  (skrot: dqli)
-- -----------------------------------------------------------------------------
-- Szczegoly kontroli jakosci ladowania STG -> SILVER (tor DAILY), po silver_load.
-- Jeden wiersz = jeden rekord danych z problemem.
-- Feed, przebieg i dzien pobrania: naglowek maintenance.dq_load_result.
-- issue_type:
--   REJECTED - rekord nie wszedl do SILVER przez brak danych obowiazkowych
--   WARNING  - rekord wszedl, ale wartosc wymaga uwagi (np. opoznienie > 24 h)
-- Rekordy pominiete regula biznesowa (filtered) NIE sa tu zapisywane - tylko licznik.
-- issues: lista "pole:problem" po przecinku, np. operating_date:MISSING,delay:RANGE
-- Bilans z naglowkiem: count(REJECTED) = rejected_count,
--                      count(WARNING)  = warning_count.
-- =============================================================================

CREATE TABLE maintenance.dq_load_issue (
    id               NUMBER GENERATED ALWAYS AS IDENTITY,
    dqlr_id          NUMBER                    NOT NULL,   -- FK do dq_load_result
    issue_type       VARCHAR2(10 CHAR)         NOT NULL,   -- REJECTED / WARNING
    issues           VARCHAR2(1000 CHAR)       NOT NULL,   -- pole:problem, po przecinku
    payload_snippet  CLOB                      NOT NULL,   -- caly rekord JSON
    CONSTRAINT pk_dqli_id PRIMARY KEY (id),
    CONSTRAINT fk_dqli_dqlr_id FOREIGN KEY (dqlr_id)
        REFERENCES maintenance.dq_load_result (id) ON DELETE CASCADE,
    CONSTRAINT chk_dqli_issue_type CHECK (issue_type IN ('REJECTED','WARNING'))
);

CREATE INDEX maintenance.idx_dq_load_issue_dqlr_id
    ON maintenance.dq_load_issue (dqlr_id);

COMMENT ON TABLE  maintenance.dq_load_issue IS
    'Rekordy z problemami jakości z ładowania STG -> SILVER — jeden wiersz na rekord.';
COMMENT ON COLUMN maintenance.dq_load_issue.issues IS
    'Lista "pole:problem" oddzielona przecinkami, np. operating_date:MISSING,delay:RANGE.';
COMMENT ON COLUMN maintenance.dq_load_issue.issue_type IS
    'REJECTED = nie wszedł do SILVER (brak danych obowiązkowych); WARNING = wszedł, wartość do sprawdzenia.';

GRANT SELECT, INSERT, DELETE ON maintenance.dq_load_issue TO DEV_APP;