# Pipeline — przepływ

Pipeline ma dwa niezależne tory, które zapisują do tych samych tabel warstwy Silver:

| Tor | Uruchamianie | Zakres danych | Cel |
|---|---|---|---|
| **DAILY** | Airflow, DAG `pkp_daily`, `0 6 * * *` | pełny obraz doby | statystyki historyczne (Gold) |
| **LIVE** | serwis `live_poller` w kontenerze Docker, cykl co 200 s | tylko zmiany od poprzedniego cyklu | tablica odjazdów i przyjazdów na żywo |

**Dlaczego dwa tory:** API PKP PLK nie wysyła zdarzeń — dane trzeba odpytywać. Batch dzienny daje kompletny, zweryfikowany obraz doby pod agregaty. Poller live dosyła zmiany w ciągu dnia, żeby dane operacyjne nie czekały do następnego poranka. Rozdzielenie pozwala każdemu torowi mieć własną obsługę błędów i własny rytm.

---

<br>
<br>

## 1. Tor DAILY — DAG `pkp_daily`

![Pipeline DAILY](images/pipeline_flow.jpg)

### Kroki

| # | Task | Co robi |
|---|---|---|
| 1 | `set_run_date` | zakłada wiersz w `maintenance.pipeline_run` (status `PENDING`), przekazuje `pipeline_run_id` przez XCom |
| 2 | `all_dictionaries` | pobiera 7 słowników z API |
| 2 | `schedules` | rozkład jazdy, okno D-2 … D+7 |
| 2 | `operations` | wykonanie kursów, snapshot z API (paginowany, pełne trasy) |
| 2 | `disruptions` | utrudnienia, okno D-3 … D-1 |
| 3 | `upload` | pliki JSON z `TODO/DAILY` → bucket OCI (daily) |
| 4 | `prepare_stg` | bucket → tabele `stg.land_*` |
| 5 | `silver_load` | `silver.pkg_silver_load.p_load_all` |
| 6 | `gold_load` | `gold.pkg_gold_load`: wymiary → fakty dzienne → fakty miesięczne |
| 7 | `clear_queue` | czyści kolejkę `maintenance.sql_exec_queue` |
| 8 | `table_maintenance` | `MOVE` tabel o niskim wypełnieniu bloków |
| 9 | `index_maintenance` | `REBUILD` zdegradowanych indeksów |
| 10 | `finalize_success` / `finalize_error` | domyka `pipeline_run` statusem `SUCCESS` albo `ERROR` |
| 11 | `prepare_report` → `send_report` | kontrola jakości danych (`maintenance.pkg_dq`), potem raport utrzymaniowy (Excel + PDF + TXT) wysyłany e-mailem |

Taski z kroku 2 działają równolegle, pozostałe sekwencyjnie.

---

### Ingestion (krok 2)

Każdy task pobiera dane z API, waliduje je schematem JSON Schema (`ingestion/pkp_ingestion/schemas/`) i zapisuje plik do `data/<ENV>/TODO/DAILY`. Plik, który nie przechodzi walidacji, trafia do `ERR/DAILY/<data>` razem z opisem błędu i nie idzie dalej.

**Dlaczego walidacja przed zapisem:** zmiana struktury odpowiedzi API ma zostać wykryta na wejściu, a nie jako błąd parsowania JSON w PL/SQL kilka kroków później.

---

### Upload do Bronze (krok 3)

Każdy plik jest wysyłany niezależnie, z weryfikacją sumy MD5. Po sukcesie plik przechodzi do `ARCHIVE/DAILY/<data>`, po błędzie do `ERR/DAILY/<data>`. Błąd jednego pliku nie przerywa pozostałych.

Ścieżka obiektu w buckecie: `daily/<data|dict>/<typ>/date=YYYYMMDD/<plik>`. Partycja `date=` to data pobrania.

---

### Staging (krok 4)

`prepare_stg` czyta pliki z bucketu i wstawia je do tabel `stg.land_*` jako jedną kolumnę typu `JSON`.

- **Okno 3 dni:** czytane są partycje z ostatnich 3 dni (`DAILY_LOOKBACK_DAYS`), więc pliki z dnia awarii są ponawiane automatycznie przy kolejnych przebiegach.
- **Bramka `maintenance.stg_load_log`:** każdy plik ma status:

| Status | Znaczenie | Przy kolejnym przebiegu |
|---|---|---|
| `STAGED` | plik w `stg.land_*`, dane jeszcze niezatwierdzone w Silver | ładowany ponownie |
| `LOADED` | dane zatwierdzone w Silver (ustawia `pkg_silver_load`) | pomijany |
| `FAILED` | błąd chwilowy (sieć, OCI, baza) | ponawiany |
| `INVALID` | plik trwale zły (pusty, niepoprawny JSON) | pomijany |

- **Słowniki:** słownik to pełny stan, więc z nowych plików ładowany jest tylko najnowszy (kilka wersji w landingu dałoby duplikaty w `MERGE`).
- **Landing jako scratch:** tabela jest czyszczona (`TRUNCATE`) i dostaje wyłącznie pliki jeszcze niezaładowane. Feed bez nowych plików zostaje nietknięty.
- **Commit per plik:** wstawienie danych i wpis do `stg_load_log` są w jednej transakcji; zły plik nie blokuje pozostałych.
- **Czas wpisu:** `loaded_at` nadaje baza (`SYSTIMESTAMP`, UTC), nie Python.

**Dlaczego `STAGED`, a nie od razu `LOADED`:** plik w landingu to jeszcze nie dane w Silver. Gdyby Silver padł, a plik miał już `LOADED`, następny przebieg wyczyściłby landing i plik nigdy by nie trafił do Silver. `LOADED` pada dopiero w tym samym commicie co dane Silver.

**Dlaczego `INVALID` osobno od `FAILED`:** pusty plik albo zły JSON nie naprawi się przy ponowieniu. Rozdzielenie statusów sprawia, że ponawiane są tylko błędy, które mają szansę przejść.

---

### Silver (krok 5)

`p_load_all` uruchamia procedury w ustalonej kolejności i zamyka całość jednym `COMMIT` (błąd = `ROLLBACK` całego kroku):

1. słowniki `def_*` — `MERGE` po kluczu biznesowym,
2. `schedule_header` → `schedule_details`,
3. `operation_header` → `operation_details`,
4. `disruption_header` → `disruption_details`,
5. `p_mark_files_loaded('DAILY')` — pliki `STAGED` w `stg_load_log` dostają status `LOADED`,
6. odświeżenie widoków zmaterializowanych pod raporty.

Dane operacyjne są ładowane jako insert-only-new (`INSERT … WHERE NOT EXISTS`). Wyjątkiem jest `schedule_header`: oprócz dopisania nowych kursów ładowanie aktualizuje flagę `is_active` — plan, którego nie ma już w oknie dat z bieżącej paczki, zostaje oznaczony jako nieaktualny.

**Dlaczego oznaczenie plików przed odświeżeniem widoków:** `dbms_mview.refresh` wykonuje niejawny `COMMIT`. Zmiana `STAGED` → `LOADED` musi być w tej samej transakcji co dane Silver, więc stoi przed odświeżeniem. Jeśli ładowanie padnie wcześniej, `ROLLBACK` cofa też statusy i pliki zostają `STAGED` do ponowienia.

---

### Gold (krok 6)

Task `gold_load` wywołuje trzy procedury pakietu `gold.pkg_gold_load`, po kolei:

1. `p_load_dimensions` — wymiary: generowane (`d_date`, `d_hour`) przez idempotentny `INSERT`, pozostałe przez `MERGE`; `d_train_type` w modelu SCD2. Wszystkie wymiary zamyka jeden `COMMIT`.
2. `p_load_facts_daily(gold_days_back)` — cztery fakty dzienne (`f_train_run_daily`, `f_train_stop_daily`, `f_train_disruption_daily`, `f_train_dep_daily`) dla okna ostatnich dni: `DELETE` okna + `INSERT`.
3. `p_load_facts_monthly(gold_days_back)` — cztery fakty miesięczne przeliczane z dziennych, dla pełnych miesięcy, których dotyka okno: `DELETE` miesięcy + `INSERT`.

Parametr DAG-a `gold_days_back` (domyślnie 3) ustala szerokość okna.

**Transakcje:** każda tabela faktów ładuje się w osobnej transakcji (`DELETE` + `INSERT` + `COMMIT`). Błąd jednego faktu cofa tylko ten fakt (`ROLLBACK`) i przerywa krok — fakty załadowane wcześniej zostają zatwierdzone, kolejne nie są ładowane.

**Dlaczego osobno, a nie jedna transakcja:** zasada w projekcie — jedna transakcja tylko tam, gdzie dane muszą być spójne „wszystko albo nic” (Silver: nagłówki i szczegóły). Fakty Gold są od siebie niezależne, więc każdy ma własną, krótszą transakcję, co mniej obciąża instancję Always Free. Częściowo załadowany Gold nie wymaga naprawy ręcznej: kolejne uruchomienie kasuje to samo okno i liczy je od nowa.

**Dlaczego okno, a nie tylko wczoraj:** dane o wykonaniu kursów i utrudnieniach potrafią uzupełniać się z opóźnieniem. Przeliczenie kilku ostatnich dni koryguje fakty bez osobnego mechanizmu poprawek, a `DELETE` + `INSERT` czyni krok idempotentnym.

---

### Maintenance (kroki 7–9)

Pakiet `maintenance.pkg_maintenance` analizuje schematy `SILVER`, `GOLD` i `MAINTENANCE`, generuje polecenia DDL do wspólnej kolejki `sql_exec_queue` i wykonuje je, logując wynik każdego polecenia w `sql_exec_queue_log`.

- `table_maintenance` — `ALTER TABLE … MOVE` dla tabel powyżej progu rozmiaru i poniżej progu wypełnienia bloków.
- `index_maintenance` — `REBUILD` indeksów powyżej progu degradacji, z kompresją `COMPRESS ADVANCED LOW`. Wyjątek: jednokolumnowe indeksy `UNIQUE` (w tym klucze główne) są przebudowywane bez kompresji i tylko wtedy, gdy przekroczą próg usuniętych wpisów.

Tabele idą przed indeksami, bo `MOVE` unieważnia indeksy tabeli.

**Dlaczego kolejka zamiast wykonania od razu:** oddzielenie analizy od wykonania zostawia w bazie pełny ślad — co zostało wygenerowane, co się wykonało i z jakim błędem. Executor nie przerywa na pierwszym błędzie, tylko wykonuje resztę i zgłasza błąd na końcu.

**Dlaczego wyjątek dla jednokolumnowych `UNIQUE`:** Oracle nie pozwala kompresować prefiksu w indeksie unikalnym z jedną kolumną (`ORA-25193`). Rodzaj indeksu jest sprawdzany w `DBA_IND_COLUMNS`, zanim polecenie trafi do kolejki.

---

### Obsługa błędów

Taski od `upload` do `index_maintenance` mają domyślny trigger rule: błąd wcześniejszego kroku zatrzymuje kolejne. Niezależnie od wyniku wykonują się:

| Task | Trigger rule | Rola |
|---|---|---|
| `finalize_success` | `ALL_SUCCESS` | status `SUCCESS` w `pipeline_run` |
| `finalize_error` | `ONE_FAILED` | status `ERROR` w `pipeline_run` |
| `prepare_report`, `send_report`, `keepalive_dev` | `ALL_DONE` | raport zawsze |

Oba taski `finalize_*` zależą od każdego z 12 tasków przebiegu, nie tylko od ostatniego.

**Dlaczego raport zawsze:** e-mail jest jedynym powiadomieniem o stanie pipeline'u. Raport po nieudanym przebiegu jest ważniejszy niż po udanym.

---

#### Ponowienia i limity czasu

Każdy task ma własny limit czasu (`execution_timeout`) i liczbę ponowień (`retries`, odstęp 5 min). Ustawienia są w jednym miejscu — słowniku `TASK_CFG` w `pkp_daily.py`.

| Taski | Ponowienia | Timeout | Uzasadnienie |
|---|---|---|---|
| `set_run_date`, `finalize_*` | 0 | 5 min | szybkie wpisy audytu |
| pobieranie z API (krok 2) | 0 | 30 min | klient API ma własny retry z backoffem; ponowienie tasku zużywałoby limit zapytań |
| `upload`, `prepare_stg`, `silver_load`, `gold_load` | 2 | 30 min | kroki idempotentne — ponowienie jest bezpieczne |
| `clear_queue` | 1 | 10 min | |
| `table_maintenance`, `index_maintenance` | 1 | 60 min | długie operacje DDL |
| `prepare_report`, `send_report` | 0 | 15 min | ponowienie wysłałoby drugi e-mail |

**Dlaczego ponowienia tylko dla kroków idempotentnych:** chwilowy błąd sieci, OCI albo bazy nie powinien kończyć całego dnia statusem `ERROR`. Ponowić wolno jednak tylko krok, który drugi raz na tych samych danych da ten sam wynik.

---

### Audyt

Każdy task jest rejestrowany w `maintenance.pipeline_run_step` przez callbacki Airflow ustawione w `default_args`:

| Callback | Status kroku |
|---|---|
| `pre_execute` | `PENDING` |
| `on_success_callback` | `SUCCESS` |
| `on_failure_callback` | `ERROR` + treść błędu |
| `on_skipped_callback` | `SKIPPED` |

Przy ponowieniu tasku (`retries`) nie powstaje nowy wiersz. Callback startowy najpierw aktualizuje `start_time` istniejącego kroku z tego przebiegu, a `INSERT` wykonuje tylko wtedy, gdy kroku jeszcze nie ma. Jeden task = jeden wiersz w `pipeline_run_step`, niezależnie od liczby prób.

**Dlaczego własne tabele, skoro Airflow ma historię:** audyt w bazie danych można łączyć SQL-em z resztą danych (rozmiary schematów, logi ładowania) i z niego powstaje raport dzienny. Metadane Airflow żyją w osobnej bazie Postgres i znikają razem z kontenerem.

---

### Raport utrzymaniowy

`prepare_report` najpierw uruchamia kontrolę jakości danych (`maintenance.pkg_dq.p_run_all`, opis niżej), potem czyści stare pliki raportu. `send_report` generuje załączniki i wysyła je e-mailem (SMTP):

| Plik | Zawartość | Kiedy |
|---|---|---|
| `report_steps_*.xlsx` | kroki przebiegu z czasami i statusami | zawsze |
| `report_schema_sizes_*.xlsx` | rozmiary obiektów per schemat | zawsze |
| `summary_*.pdf` | podsumowanie: wykorzystanie przestrzeni bazy, buckety, zużycie limitu API | zawsze |
| `report_dq_*.xlsx` | wynik kontroli jakości per feed; zakładka ze szczegółami rekordów tylko, gdy są problemy | zawsze |
| `report_gold_rejects_*.xlsx` | wiersze odrzucone przy ładowaniu faktów Gold (`in_fact = 'N'` z widoków `*_trace`), dla okna `gold_days_back` | zawsze |
| `errors_*.txt` | pełne komunikaty błędów tasków ze statusem `ERROR` | tylko gdy są błędy |

Temat maila pokazuje stan przebiegu bez otwierania załączników:

```
[SUCCESS] Raport utrzymaniowy PKP [PROD] - 2026-12-04
[ERROR] [DQ FAIL: 2] Raport utrzymaniowy PKP [PROD] - 2026-12-04
```

Treść maila podaje status runu, liczbę tasków z błędem i liczbę feedów z `FAIL` w kontroli jakości, ze wskazaniem pliku ze szczegółami.

**Dlaczego status w temacie:** skrzynka pokazuje temat od razu. Problem widać na liście maili, bez otwierania Excela.

---

### Kontrola jakości danych (DQ)

Pakiet `maintenance.pkg_dq` sprawdza, co z plików przebiegu dotarło do Silver. Uruchamia go `prepare_report` (`p_run_all(pipeline_run_id)`), czyli już po załadowaniu Silver i Gold. Kontrola **tylko obserwuje**: nie blokuje ładowania, a jej błąd nie zatrzymuje raportu.

Każdy rekord z plików przebiegu (`stg_load_log`, tor `DAILY`) trafia do jednego koszyka:

| Koszyk | Znaczenie |
|---|---|
| `LOADED` | nowy rekord, wszedł do Silver |
| `SKIPPED` | rekord był już w Silver wcześniej (insert-only-new) |
| `FILTERED` | pominięty celowo regułą Silver (np. `operations`: kurs bez statusu końcowego `C`/`X`) |
| `REJECTED` | nie wszedł do Silver: brak pola klucza (`<pole>:MISSING`) albo zgubiony bez powodu (`record:NOT_IN_SILVER`) |

Rekordy z ostrzeżeniem (`WARNING`, np. `carrier_code:UNKNOWN_DICT_REF`) weszły do Silver, ale wymagają sprawdzenia — zawierają się w `LOADED`/`SKIPPED`.

Bilans musi się zamykać: `read = loaded + skipped + filtered + rejected`.

**Wynik per feed** (`maintenance.dq_load_result`) dostaje ocenę:

| Ocena | Warunek |
|---|---|
| `FAIL` | plik się nie załadował, plik został `STAGED` po Silver, rekord zgubiony bez powodu, bilans się nie zamyka albo wolumen odbiega od normy o ponad 60% |
| `WARN` | wolumen odbiega od normy o ponad 30%, są rekordy `REJECTED`/`WARNING` albo brak normy do porównania |
| `OK` | pozostałe |

**Norma wolumenu:** średnia `read_count` z tego samego dnia tygodnia z ostatnich 4 tygodni — tylko udane przebiegi, bez `FAIL` i bez pustych ładowań. Przez pierwszy tydzień działania brak historii daje `WARN`.

Szczegóły rekordów z problemem trafiają do `maintenance.dq_load_issue` (jeden wiersz na rekord, z listą problemów i kluczowymi polami rekordu w JSON). Rekordy `FILTERED` są tylko liczone, nie zapisywane.

**Dlaczego po Silver, a nie przed:** kontrola porównuje wejście (pliki) z wynikiem (Silver). Dopiero po załadowaniu widać, które rekordy zginęły i dlaczego.

**Dlaczego tylko obserwacja:** blokowanie ładowania na podstawie świeżych reguł groziłoby wstrzymaniem pipeline'u przez fałszywy alarm. Najpierw zbierana jest historia i kalibrowane progi.

**Dlaczego norma z tego samego dnia tygodnia:** ruch kolejowy w weekend różni się od dni roboczych. Porównanie z dniem poprzednim dawałoby fałszywe alarmy w każdy poniedziałek i sobotę.

---

### Keep-alive DEV

Instancja DEV nie ma własnego ruchu (poller i DAG działają na PROD), a Always Free Autonomous Database zatrzymuje się po 7 dniach bez aktywności. `keepalive_dev` otwiera raz dziennie sesję na DEV, żeby walidacja migracji w CI miała zawsze dostępną bazę.

<br>
<br>

## 2. Tor LIVE — `live_poller`

![Pipeline LIVE](images/pipeline_flow_live.jpg)

Poller działa jako stale uruchomiony kontener (`restart: unless-stopped`), nie jako DAG.

**Dlaczego nie Airflow:** cykl co ok. 3 minuty to praca dla serwisu. DAG o takiej częstotliwości zaśmieca historię przebiegów i obciąża scheduler, a nic nie zyskuje.

### Cykl

Jeden cykl obsługuje dwa feedy: `operations` i `disruptions`.

**1. Prep (osobno dla każdego feedu)**

1. pobranie snapshotu z API (`operations`: wszystkie strony sklejone w jeden snapshot),
2. walidacja JSON Schema — błędny plik trafia do `ERR/LIVE/<data>`,
3. sprawdzenie świeżości: `generatedAt` nie nowszy niż w `STATE` kończy feed wynikiem `STALE`,
4. diff względem `STATE`: SHA-256 skanonikalizowanych pól śledzonych,
5. zapis delty (tylko nowe i zmienione rekordy) do `TODO/LIVE/DATA`.

**2. Upload**

Jeden upload dla obu feedów do bucketu live, z weryfikacją MD5. Pliki lokalne przechodzą do `ARCHIVE/LIVE/<data>` albo `ERR/LIVE/<data>`.

**3. STATE i heartbeat**

`STATE` (`state_<feed>.json`) jest zapisywany dopiero po uploadzie, atomowo (plik tymczasowy + `os.replace`).

**4. Baza**

Wykonywane tylko wtedy, gdy delta trafiła do bucketu:

1. `prepare_stg_live` — bucket live → `stg.land_*_live`, z tą samą bramką `stg_load_log` co w torze dziennym,
2. `silver.pkg_silver_load_live.p_load_all_live` — w jednej transakcji:
   - `operation_tracking_log` — insert-only według `change_hash`,
   - `disruption_tracking_log` — model SCD2 (dezaktywacja starych wersji, zamknięcie zakończonych utrudnień).

Po cyklu poller czeka do pełnych 200 s od startu (`PKP_TICK_SECONDS`).

---

### Wyniki feedu

| Wynik | Znaczenie | `STATE` |
|---|---|---|
| `OK` | jest delta i trafiła do bucketu | zapisany |
| `EMPTY` | snapshot nowy, ale bez zmian | zapisany |
| `STALE` | API nie odświeżyło danych | bez zmian |
| `ERR` | błąd pobrania, walidacji albo uploadu | bez zmian |

---

### Odporność na błędy

- **`STATE` po uploadzie.** Nieudany upload nie przesuwa stanu, więc następny cykl wylicza tę samą deltę ponownie. Nie ma osobnej kolejki ponowień.
- **Izolacja per feed.** Wyjątek w jednym feedzie nie zatrzymuje drugiego.
- **Niepełny snapshot = brak diffu.** Jeżeli którakolwiek strona `operations` jest błędna, cały feed kończy się `ERR`. Diff na częściowych danych pokazałby fałszywe zmiany.
- **Baza jako best-effort.** Błąd ładowania do bazy nie cofa `STATE` ani uploadu. Delta leży w buckecie, a bramka `stg_load_log` dociągnie ją w kolejnym cyklu.
- **Okno dwóch partycji.** `prepare_stg_live` czyta partycje `date=` z dziś i wczoraj, żeby nie zgubić delt z przełomu północy.

**Dlaczego diff po stronie pollera:** API zwraca za każdym razem pełny snapshot. Wysyłanie go w całości co 3 minuty oznaczałoby ok. 480 prawie identycznych plików dziennie w buckecie i tyle samo pełnych ładowań do bazy. Diff zamienia odpytywanie w strumień zmian — dalej idzie tylko to, co faktycznie się zmieniło.

---

### Heartbeat

Po każdym cyklu, dla każdego feedu, poller zapisuje wiersz do `maintenance.poller_heartbeat`: wynik, liczba rekordów w delcie, opóźnienie względem `generatedAt` (lag), czas cyklu, treść błędu.

Wpis trafia najpierw do lokalnego pliku `heartbeat_spool.jsonl`, a potem cały spool jest wgrywany do bazy w jednej transakcji. Klucz główny `(run_ts, feed)` chroni przed duplikatami.

**Dlaczego spool:** heartbeat ma dokumentować także te cykle, w których baza była niedostępna. Zapis bezpośrednio do bazy zgubiłby dokładnie te wpisy, które są najciekawsze.

---

### Alerty pollera

Job bazodanowy `maintenance.JOB_PKP_ALERT` (`DBMS_SCHEDULER`, co 5 min) uruchamia `maintenance.pkg_alert.p_run`, który na podstawie `poller_heartbeat` wykrywa dwa rodzaje incydentów:

| Alert | Poziom | Warunek | Uwagi |
|---|---|---|---|
| `POLLER_DOWN` | `ERROR` | brak jakiegokolwiek wpisu heartbeatu od 15 min | po powrocie pollera wysyłany jest mail „poller wstał” |
| `NO_NEW_DATA` | `WARNING` | poller żyje, ale feed `operations` nie dostarczył zmian (`delta_count > 0`) od 2 h | nie sprawdzany w nocy (00:30–04:30) ani gdy otwarty jest `POLLER_DOWN`; zamknięcie bez maila |

**Jeden mail na incydent:** każdy incydent to jeden wiersz w `maintenance.alert_incident` — `INSERT` przy otwarciu, `UPDATE` przy zamknięciu. Kolejne przebiegi joba nic nie zapisują, dopóki stan się nie zmieni. Unikalny indeks pilnuje, by dla jednego typu alertu był otwarty najwyżej jeden incydent. Gdy wysyłka się nie powiedzie, incydent zostaje bez znacznika wysłania i job ponawia mail przy kolejnym przebiegu.

**Wysyłka:** prosto z bazy przez `UTL_SMTP` i OCI Email Delivery. Adresy i serwer SMTP są w `maintenance.app_config`, a dane logowania w credentialu bazy — żadna z tych wartości nie jest w repozytorium.

**Dlaczego job w bazie, a nie w Airflow albo w pollerze:** alert ma działać właśnie wtedy, gdy serwer domowy z kontenerami jest wyłączony albo nie ma internetu. Baza w OCI działa niezależnie od niego.

**Dlaczego dwa poziomy:** padnięty poller to awaria do naprawy. Brak nowych danych przy działającym pollerze może być spokojnym okresem na kolei albo problemem po stronie API — wymaga tylko sprawdzenia.

---

### Kontener i odporność serwisu

Poller działa jako kontener Docker (`ingestion/docker-compose.yml`) z zabezpieczeniami, żeby długo działający serwis nie zaszkodził maszynie ani sam sobie:

| Mechanizm | Ustawienie | Po co |
|---|---|---|
| Restart | `restart: unless-stopped` | kontener wstaje sam po błędzie i po restarcie Dockera |
| Limit zasobów | `mem_limit: 512m`, `cpus: 0.5` | poller nie zajmie całej pamięci i procesora maszyny |
| Rotacja logów | 2 pliki po 20 MB | logi nie zapchają dysku (twardy limit 40 MB) |
| Healthcheck | `heartbeat_last.json` młodszy niż 10 min | kontener „żyje” tylko wtedy, gdy cykle faktycznie się kończą, a nie gdy proces po prostu istnieje |
| Konfiguracja | wallet, klucze OCI i `.env` montowane przy starcie | obraz zawiera wyłącznie kod, bez sekretów |

---

### Zamrażanie zakończonych kursów

Kurs, który na stacji ma już stan końcowy (odjazd potwierdzony albo odwołanie), jest „zamrożony”: kolejne zmiany w API nie trafiają już do delty. Dzięki temu późne korekty po odjeździe nie zaśmiecają logu śledzenia i nie zmieniają historii tablicy.

---

### Komunikacja z API i bucketem

- **API:** błędy przejściowe (429, 5xx, zerwane połączenie) są ponawiane z rosnącym odstępem; przy 429/503 klient czeka tyle, ile wskaże API w nagłówku `Retry-After`. Błędy 4xx (poza 429) nie są ponawiane.
- **Bucket:** każdy plik wysyłany z sumą MD5, którą sprawdza serwer, a potem ponownie klient po odpowiedzi; błędy przejściowe ponawiane przez SDK OCI.

<br>
<br>

## 3. Wspólne elementy

### Struktura katalogu `data/`

```
data/<ENV>/
├── TODO/       pliki oczekujące na upload (DAILY: DICT, DATA · LIVE: RAW, DATA)
├── ARCHIVE/    pliki wysłane do bucketu, w podkatalogach YYYYMMDD
├── ERR/        pliki odrzucone przez walidację lub upload + opis błędu
├── STATE/      stan pollera live (baseline, spool heartbeatu)
└── RAPORT/     tymczasowe pliki raportu dziennego
```

`<ENV>` to `DEV` albo `PROD` (zmienna `PKP_ENV`). Środowiska nie współdzielą żadnych plików, bucketów ani stanu.

---

### Retencja

| Miejsce | Retencja |
|---|---|
| bucket daily | 3 dni (lifecycle rule) |
| bucket live | 2 dni (lifecycle rule) |
| `ARCHIVE/DAILY` | dla każdego feedu i dnia zostaje najnowszy przebieg |

---

### Idempotentność

| Warstwa | Mechanizm |
|---|---|
| Staging | bramka `stg_load_log` — plik `LOADED` (zatwierdzony w Silver) i `INVALID` (trwale zły) nie jest ładowany ponownie; `STAGED` i `FAILED` są ponawiane |
| Silver, słowniki | `MERGE` po kluczu biznesowym |
| Silver, dane operacyjne | `INSERT … WHERE NOT EXISTS`; w `schedule_header` dodatkowo aktualizacja `is_active` tylko tam, gdzie flaga się zmienia |
| Silver, tracking live | `change_hash` |
| Gold, wymiary | `MERGE` / idempotentny `INSERT` |
| Gold, fakty | `DELETE` okna + `INSERT` |

Każdy krok można uruchomić ponownie na tych samych danych bez duplikatów i bez ręcznego sprzątania.

---

### Działanie po przerwie

Pipeline działa na serwerze domowym, więc musi bezpiecznie wrócić po wyłączeniu maszyny, restarcie albo braku internetu.

| Element | Co się dzieje po powrocie | Co jest tracone |
|---|---|---|
| Kontenery | wstają same po starcie Dockera (`restart: unless-stopped`) | — |
| DAG `pkp_daily` | Airflow uruchamia jeden zaległy przebieg (najnowszy); `catchup=False`, więc nie nadrabia wszystkich pominiętych dni | dni starsze niż ostatni — do uruchomienia ręcznie |
| Staging | `prepare_stg` czyta partycje z ostatnich 3 dni, więc pliki niezaładowane w czasie przerwy wchodzą przy kolejnym przebiegu | pliki starsze niż 3 dni — do załadowania ręcznie (`prepare_stg(conn, day=...)`) |
| Alerty | job w bazie działa niezależnie od serwera domowego: brak heartbeatu daje mail `POLLER_DOWN`, powrót pollera — mail „poller wstał” | — |
| Poller live | pobiera aktualny snapshot i porównuje go z `STATE` sprzed przerwy, więc wysyła jedną zbiorczą deltę | historia pośrednich zmian z czasu przerwy (np. kolejne wartości opóźnienia) |
| Gold | okno `gold_days_back` przelicza ostatnie dni, więc braki z przerwy krótszej niż okno uzupełniają się same | — |

Statystyki pozostają kompletne, bo opierają się na danych dziennych, a nie na historii live.

