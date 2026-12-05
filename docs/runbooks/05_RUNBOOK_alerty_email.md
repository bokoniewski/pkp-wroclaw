# Runbook — alerty e-mail z bazy (OCI Email Delivery)

Konfiguracja wysyłki alertów pollera (`maintenance.pkg_alert`) bezpośrednio z Autonomous
Database. Obejmuje trzy systemy: OCI (Email Delivery), DNS domeny nadawcy oraz bazę danych.

Opis działania alertów: [pipeline_flow.md](../pipeline_flow.md#alerty-pollera).

---

## 0. Architektura

```
JOB_PKP_ALERT (co 5 min) → pkg_alert.p_run → UTL_SMTP ──STARTTLS:587──▶ OCI Email Delivery ──▶ skrzynka odbiorcy
                                     │
                                     ├─ app_config   (host, port, nadawca, odbiorca)
                                     └─ SMTP_CRED    (login i hasło SMTP)
```

| Element | Gdzie | W repozytorium |
|---|---|---|
| SMTP credentials | OCI → użytkownik → SMTP credentials | nie |
| domena nadawcy, DKIM, Approved Sender | OCI → Email Delivery | nie |
| rekordy DKIM i SPF | DNS domeny nadawcy | nie |
| granty `UTL_SMTP`, `DBMS_CLOUD`, `CREATE JOB`, ACL | `migrations/admin/sql/V1__create_users_and_grants.sql` | tak |
| tabela `app_config`, pakiet, job | `migrations/maintenance/sql/` (`V10`, `R__04`, `R__05`) | tak |
| wpisy `app_config`, credential `SMTP_CRED` | baza, ręcznie | nie |

**Dlaczego OCI Email Delivery:** Autonomous Database z publicznym endpointem pozwala wysyłać
pocztę wyłącznie przez OCI Email Delivery. Zewnętrzny serwer SMTP (np. dostawcy hostingu)
wymaga prywatnego endpointu bazy, niedostępnego w Always Free.

---

## 1. SMTP credentials (OCI)

1. Włączenie funkcji dla użytkownika (jednorazowo): **Identity & Security → Domains →
   Default → User management → Users** → użytkownik → **Edit user capabilities** →
   zaznaczyć **SMTP credentials** → **Save**.
2. **Profil użytkownika → Tokens and keys → SMTP credentials → Generate credentials**,
   opis np. `pkp-alert`.
3. Zapisać **Username** (format `ocid1.user...@ocid1.tenancy...`) i **Password** — hasło
   wyświetlane jest tylko raz.

Dane logowania nie trafiają do repozytorium ani do plików `.env`.

---

## 2. Domena nadawcy i DKIM (OCI)

Region i kompartment muszą być zgodne z instancją bazy (`eu-paris-1`, `pkp-wroclaw-glowny`).

1. **Developer Services → Email Delivery → Email Domains → Create Email Domain** —
   domena nadawcy (`<domena>`). Domena musi być własna; domeny publicznych dostawców
   poczty (gmail.com, outlook.com) są odrzucane.
2. W domenie: **DKIM → Add DKIM → Add new DKIM** → selektor np. `pkp-paris-YYYYMM` →
   **Generate DKIM Record**.
3. Zanotować **CNAME Record** i **CNAME Value** (sekcja 3).

---

## 3. Rekordy DNS (dostawca domeny)

| Typ | Nazwa (subdomena) | Wartość |
|---|---|---|
| CNAME | `<selektor>._domainkey` | `<selektor>.<domena>.dkim.<kod_regionu>.oracleemaildelivery.com.` |
| SPF / TXT | `@` | dopisać `include:eu.rp.oracleemaildelivery.com` do istniejącego rekordu |

Przykład rekordu SPF po zmianie:

```
v=spf1 include:<serwery_dotychczasowe> include:eu.rp.oracleemaildelivery.com -all
```

- Rekord SPF może być **tylko jeden** — mechanizm `include` dopisuje się do istniejącego.
  Dotychczasowe `include` zostają, więc poczta wysyłana innymi kanałami działa bez zmian.
- `include:eu.rp...` dotyczy regionów europejskich.
- Kropka na końcu wartości CNAME zapobiega doklejeniu nazwy domeny przez panel DNS.

Po propagacji DNS (od kilkunastu minut do kilku godzin) w OCI: **Email Domains → domena**
— `DKIM Signing: Active`, `SPF Configured: Yes`.

---

## 4. Approved Sender (OCI)

**Email Delivery → Approved Senders → Create Approved Sender** — adres nadawcy
(`<nadawca>@<domena>`), ten sam kompartment.

Skrzynka nadawcy nie musi istnieć. Adres musi należeć do domeny z sekcji 2.

---

## 5. Uprawnienia w bazie

Granty i ACL są w migracji `admin/V1` i wykonują się przy `flyway migrate`:

```sql
GRANT EXECUTE ON UTL_SMTP   TO maintenance;
GRANT EXECUTE ON DBMS_CLOUD TO maintenance;
GRANT CREATE JOB            TO maintenance;

BEGIN
    DBMS_NETWORK_ACL_ADMIN.APPEND_HOST_ACE(
        host       => 'smtp.email.<region>.oci.oraclecloud.com',
        lower_port => 587,
        upper_port => 587,
        ace        => xs$ace_type(
                          privilege_list => xs$name_list('SMTP'),
                          principal_name => 'MAINTENANCE',
                          principal_type => xs_acl.ptype_db));
END;
/
```

Host SMTP: **Email Delivery → Configuration → SMTP Sending Information**.

---

## 6. Credential `SMTP_CRED` (ręcznie, raz na środowisko)

Credential musi należeć do schematu `MAINTENANCE` — pakiet działa z uprawnieniami
właściciela (`AUTHID DEFINER`) i szuka credentiala we własnym schemacie. Schematy projektu
nie mają logowania (`CREATE SESSION`), dlatego credential tworzy ADMIN przez jednorazową
procedurę w schemacie `MAINTENANCE`:

```sql
-- jako ADMIN
CREATE OR REPLACE PROCEDURE maintenance.tmp_create_smtp_cred(
    p_user VARCHAR2,
    p_pwd  VARCHAR2
) AUTHID DEFINER IS
BEGIN
    DBMS_CLOUD.CREATE_CREDENTIAL(
        credential_name => 'SMTP_CRED',
        username        => p_user,
        password        => p_pwd);
END;
/

SET DEFINE OFF
BEGIN
    maintenance.tmp_create_smtp_cred('<SMTP_USERNAME>', '<SMTP_PASSWORD>');
END;
/

DROP PROCEDURE maintenance.tmp_create_smtp_cred;
```

Weryfikacja:

```sql
SELECT owner, credential_name, username, enabled
FROM   dba_credentials
WHERE  credential_name = 'SMTP_CRED';   -- OWNER = MAINTENANCE
```

- `SET DEFINE OFF` — hasło ze znakiem `&` nie zostanie potraktowane jako zmienna.
- Po wykonaniu usunąć wpis z historii poleceń klienta SQL (np. SQL Developer → SQL History).

---

## 7. Konfiguracja `app_config` (ręcznie, raz na środowisko)

```sql
INSERT INTO maintenance.app_config (config_key, config_value, description)
VALUES ('ALERT_SMTP_HOST', 'smtp.email.<region>.oci.oraclecloud.com', 'Host SMTP OCI Email Delivery');
INSERT INTO maintenance.app_config (config_key, config_value, description)
VALUES ('ALERT_SMTP_PORT', '587', 'Port SMTP (STARTTLS)');
INSERT INTO maintenance.app_config (config_key, config_value, description)
VALUES ('ALERT_SMTP_CRED', 'SMTP_CRED', 'Nazwa credentialu DBMS_CLOUD');
INSERT INTO maintenance.app_config (config_key, config_value, description)
VALUES ('ALERT_MAIL_FROM', '<nadawca>@<domena>', 'Nadawca alertow (Approved Sender)');
INSERT INTO maintenance.app_config (config_key, config_value, description)
VALUES ('ALERT_MAIL_TO', '<odbiorca>', 'Odbiorca alertow pollera');
COMMIT;
```

---

## 8. Test

Sztuczny incydent `POLLER_DOWN` przy działającym pollerze sprawdza oba maile naraz:

```sql
SET SERVEROUTPUT ON

INSERT INTO maintenance.alert_incident (alert_code, opened_at, details)
VALUES ('POLLER_DOWN', maintenance.pkg_tool.f_now_warsaw, 'TEST');
COMMIT;

EXEC maintenance.pkg_alert.p_run;
```

Oczekiwany wynik:

1. mail `[ERROR] PKP alert: POLLER_DOWN` (ponowienie wysyłki dla incydentu bez maila),
2. mail `[OK] PKP alert: POLLER_DOWN - poller wstal` (poller żyje → incydent zamknięty),
3. w tabeli wypełnione `mail_open_at` i `mail_close_at`:

```sql
SELECT * FROM maintenance.alert_incident ORDER BY id DESC;
```

Potwierdzenie po stronie OCI: **Email Domains → domena → Monitoring** (`Emails Accepted`,
`Emails Relayed`). Adresy odrzucone przez serwer odbiorcy: **Email Delivery → Suppressions**.

---

## 9. Diagnostyka

Błąd wysyłki jest logowany w output jako `MAIL ERR [<krok>]: <błąd>`, a incydent zostaje
z `mail_open_at = NULL` i jest ponawiany przy kolejnym przebiegu joba.

| Objaw | Przyczyna | Rozwiązanie |
|---|---|---|
| `MAIL ERR [OPEN]: ORA-24247` | brak ACL dla użytkownika wykonującego | ACL z sekcji 5 dla `MAINTENANCE`; test z konta ADMIN zawsze da ten błąd |
| `MAIL ERR [OPEN]` przy pustym hoście | brak wpisu w `app_config` | sekcja 7 |
| `MAIL ERR [CRED]: ORA-29261` | credential w innym schemacie niż `MAINTENANCE` lub błędna nazwa | sekcja 6, weryfikacja `dba_credentials` |
| `PLS-00306` przy `UTL_SMTP.AUTH` | wywołanie z nazwą credentiala | dla credentiala: `UTL_SMTP.SET_CREDENTIAL` |
| `MAIL ERR [MAIL]` / `[RCPT]` | nadawca spoza Approved Senders lub błędny adres | sekcja 4, sekcja 7 |
| mail wysłany, brak w skrzynce | filtr antyspamowy, brak DKIM/SPF | folder spam, status domeny w OCI (sekcja 3) |

Stan joba:

```sql
SELECT state, last_start_date, next_run_date, failure_count
FROM   dba_scheduler_jobs
WHERE  job_name = 'JOB_PKP_ALERT';

SELECT log_date, status, error#, additional_info
FROM   dba_scheduler_job_run_details
WHERE  job_name = 'JOB_PKP_ALERT'
ORDER  BY log_date DESC
FETCH  FIRST 5 ROWS ONLY;
```

---

## 10. Utrzymanie

| Zmiana | Działanie |
|---|---|
| nowy odbiorca / nadawca | `UPDATE maintenance.app_config SET config_value = ... WHERE config_key = ...` — bez rekompilacji |
| rotacja hasła SMTP | nowe SMTP credentials w OCI (sekcja 1), potem `DBMS_CLOUD.UPDATE_CREDENTIAL('SMTP_CRED', 'PASSWORD', ...)` przez jednorazową procedurę jak w sekcji 6 |
| wstrzymanie alertów | `EXEC DBMS_SCHEDULER.DISABLE('MAINTENANCE.JOB_PKP_ALERT');` |
| wznowienie alertów | `EXEC DBMS_SCHEDULER.ENABLE('MAINTENANCE.JOB_PKP_ALERT');` |
| progi (15 min, 2 h, okno nocne) | stałe w specyfikacji `pkg_alert` → zmiana pliku `R__04` |

Zmiana pliku `R__05_job_alert.sql` odtwarza job (DROP + CREATE) ze stanem `enabled` z pliku —
ręczne wyłączenie joba nie przetrwa takiego wdrożenia.
