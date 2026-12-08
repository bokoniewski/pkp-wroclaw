-- =============================================================================
-- gold.v_rep_wro_trend_punkt
-- -----------------------------------------------------------------------------
-- Punktualnosc przyjazdow i odjazdow na stacji Wroclaw Glowny (60103) w ostatnich
-- 6 pelnych miesiacach. Grain: miesiac x kierunek (P/O) x pora dnia x przewoznik.
-- Zrodla: f_train_stop_monthly (P), f_train_dep_monthly (O) + d_train_type.
-- Okno: 6 pelnych miesiecy przed biezacym; pierwszy miesiac danych (niepelny)
-- pominiety. Pora dnia wg planowej godziny: NOC 0-5, RANO 6-9, DZIEN 10-14,
-- POPOL 15-18, WIECZ 19-23. Surowe liczniki i sumy (progi UTK: na czas <= 5 min).
-- =============================================================================

create or replace view gold.v_rep_wro_trend_punkt as
with okno as (
    select to_number(to_char(add_months(trunc(maintenance.pkg_tool.f_now_warsaw, 'MM'), -6), 'YYYYMM')) as m_od,
           to_number(to_char(add_months(trunc(maintenance.pkg_tool.f_now_warsaw, 'MM'), -1), 'YYYYMM')) as m_do,
           (select min(month) from gold.f_train_stop_monthly)                                as m_start
      from dual
),
z as (
    select f.month, 'P' as kierunek, f.hour_id, f.train_type_id,
           f.arrivals_count        as n,
           f.arrivals_on_time      as n_ok,
           f.arrivals_delayed      as n_late,
           f.cancelled_count       as n_odw,
           f.sum_arrival_delay_min as sum_op
      from gold.f_train_stop_monthly f
     where f.station_id = 60103
    union all
    select f.month, 'O', f.hour_id, f.train_type_id,
           f.departures_count,
           f.departures_on_time,
           f.departures_delayed,
           f.cancelled_count,
           f.sum_departure_delay_min
      from gold.f_train_dep_monthly f
     where f.station_id = 60103
)
select z.month,
       substr(to_char(z.month), 1, 4) || '-' || substr(to_char(z.month), 5, 2) as month_txt,
       z.kierunek,
       case when z.hour_id between  0 and  5 then 'NOC'
            when z.hour_id between  6 and  9 then 'RANO'
            when z.hour_id between 10 and 14 then 'DZIEN'
            when z.hour_id between 15 and 18 then 'POPOL'
            else 'WIECZ' end                     as pora,
       t.carrier_code                            as przewoznik_kod,
       t.carrier_name                            as przewoznik,
       sum(z.n)      as n,
       sum(z.n_ok)   as n_ok,
       sum(z.n_late) as n_late,
       sum(z.n_odw)  as n_odw,
       sum(z.sum_op) as sum_op
  from z
  join gold.d_train_type t on t.id = z.train_type_id
 cross join okno o
 where z.month between o.m_od and o.m_do
   and z.month > o.m_start
 group by z.month, z.kierunek,
          case when z.hour_id between  0 and  5 then 'NOC'
               when z.hour_id between  6 and  9 then 'RANO'
               when z.hour_id between 10 and 14 then 'DZIEN'
               when z.hour_id between 15 and 18 then 'POPOL'
               else 'WIECZ' end,
          t.carrier_code, t.carrier_name;

grant select on gold.v_rep_wro_trend_punkt to DEV_APP;