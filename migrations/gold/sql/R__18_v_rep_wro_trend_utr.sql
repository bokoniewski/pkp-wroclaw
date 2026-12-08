-- =============================================================================
-- gold.v_rep_wro_trend_utr
-- -----------------------------------------------------------------------------
-- Pociagi z utrudnieniem na stacji Wroclaw Glowny (60103) w ostatnich 6 pelnych
-- miesiacach. Grain: miesiac x typ dnia (WD/WE) x pora dnia x przewoznik x przyczyna.
-- Zrodlo: f_train_disruption_monthly + d_train_type, d_disruption_cause.
-- kursy       = pociagi z utrudnieniem o danej przyczynie (nie sumowac miedzy przyczynami)
-- kursy_razem = pociagi z utrudnieniem, pociag liczony raz (sumowalne takze miedzy przyczynami)
-- Okno: 6 pelnych miesiecy przed biezacym; pierwszy miesiac danych (niepelny)
-- pominiety. Pora dnia wg planowej godziny: NOC 0-5, RANO 6-9, DZIEN 10-14,
-- POPOL 15-18, WIECZ 19-23.
-- =============================================================================

create or replace view gold.v_rep_wro_trend_utr as
with okno as (
    select to_number(to_char(add_months(trunc(maintenance.pkg_tool.f_now_warsaw, 'MM'), -6), 'YYYYMM')) as m_od,
           to_number(to_char(add_months(trunc(maintenance.pkg_tool.f_now_warsaw, 'MM'), -1), 'YYYYMM')) as m_do,
           (select min(month) from gold.f_train_stop_monthly)                                           as m_start
      from dual
)
select f.month,
       substr(to_char(f.month), 1, 4) || '-' || substr(to_char(f.month), 5, 2) as month_txt,
       f.day_type,
       case when f.hour_id between  0 and  5 then 'NOC'
            when f.hour_id between  6 and  9 then 'RANO'
            when f.hour_id between 10 and 14 then 'DZIEN'
            when f.hour_id between 15 and 18 then 'POPOL'
            else 'WIECZ' end                                     as pora,
       t.carrier_code                                            as przewoznik_kod,
       t.carrier_name                                            as przewoznik,
       f.cause_id,
       regexp_replace(c.cause_name,
                      'Na odcinku od stacji \{[^}]*\} do stacji \{[^}]*\}',
                      'Na części trasy')                         as przyczyna,
       sum(f.runs_count)                                         as kursy,
       sum(f.runs_total_count)                                   as kursy_razem
  from gold.f_train_disruption_monthly f
  join gold.d_train_type t       on t.id = f.train_type_id
  join gold.d_disruption_cause c on c.id = f.cause_id
 cross join okno o
 where f.station_id = 60103
   and f.month between o.m_od and o.m_do
   and f.month > o.m_start
 group by f.month, f.day_type,
          case when f.hour_id between  0 and  5 then 'NOC'
               when f.hour_id between  6 and  9 then 'RANO'
               when f.hour_id between 10 and 14 then 'DZIEN'
               when f.hour_id between 15 and 18 then 'POPOL'
               else 'WIECZ' end,
          t.carrier_code, t.carrier_name, f.cause_id,
          regexp_replace(c.cause_name,
                         'Na odcinku od stacji \{[^}]*\} do stacji \{[^}]*\}',
                         'Na części trasy');

grant select on gold.v_rep_wro_trend_utr to DEV_APP;