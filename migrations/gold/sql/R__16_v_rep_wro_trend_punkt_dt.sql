-- =============================================================================
-- gold.v_rep_wro_trend_punkt_dt
-- -----------------------------------------------------------------------------
-- Punktualnosc przyjazdow i odjazdow na stacji Wroclaw Glowny (60103) wg dnia
-- tygodnia w ostatnich 6 pelnych miesiacach. Grain: miesiac x dzien tygodnia
-- (1 = pn ... 7 = nd) x kierunek (P/O) x pora dnia x przewoznik.
-- Zrodla: f_train_stop_daily (P), f_train_dep_daily (O) + d_date + d_train_type.
-- Okno i pory dnia jak w v_rep_wro_trend_punkt. Surowe liczniki i sumy.
-- =============================================================================

create or replace view gold.v_rep_wro_trend_punkt_dt as
with okno as (
    select add_months(trunc(maintenance.pkg_tool.f_now_warsaw, 'MM'), -6)              as d_od,
           trunc(maintenance.pkg_tool.f_now_warsaw, 'MM')                              as d_do,
           (select min(month) from gold.f_train_stop_monthly)              as m_start
      from dual
),
z as (
    select f.date_id, 'P' as kierunek, f.hour_id, f.train_type_id,
           f.arrivals_count   as n,
           f.arrivals_on_time as n_ok,
           f.cancelled_count  as n_odw
      from gold.f_train_stop_daily f
     where f.station_id = 60103
    union all
    select f.date_id, 'O', f.hour_id, f.train_type_id,
           f.departures_count,
           f.departures_on_time,
           f.cancelled_count
      from gold.f_train_dep_daily f
     where f.station_id = 60103
)
select d.year * 100 + d.month                                   as month,
       to_char(d.full_date, 'YYYY-MM')                          as month_txt,
       trunc(d.full_date) - trunc(d.full_date, 'IW') + 1        as dzien_tyg,
       z.kierunek,
       case when z.hour_id between  0 and  5 then 'NOC'
            when z.hour_id between  6 and  9 then 'RANO'
            when z.hour_id between 10 and 14 then 'DZIEN'
            when z.hour_id between 15 and 18 then 'POPOL'
            else 'WIECZ' end                                     as pora,
       t.carrier_code                                            as przewoznik_kod,
       t.carrier_name                                            as przewoznik,
       sum(z.n)                                                  as n,
       sum(z.n_ok)                                               as n_ok,
       sum(z.n_odw)                                              as n_odw,
       count(distinct z.date_id)                                 as liczba_dni
  from z
  join gold.d_date d       on d.id = z.date_id
  join gold.d_train_type t on t.id = z.train_type_id
 cross join okno o
 where d.full_date >= o.d_od
   and d.full_date <  o.d_do
   and d.year * 100 + d.month > o.m_start
 group by d.year * 100 + d.month,
          to_char(d.full_date, 'YYYY-MM'),
          trunc(d.full_date) - trunc(d.full_date, 'IW') + 1,
          z.kierunek,
          case when z.hour_id between  0 and  5 then 'NOC'
               when z.hour_id between  6 and  9 then 'RANO'
               when z.hour_id between 10 and 14 then 'DZIEN'
               when z.hour_id between 15 and 18 then 'POPOL'
               else 'WIECZ' end,
          t.carrier_code, t.carrier_name;

grant select on gold.v_rep_wro_trend_punkt_dt to DEV_APP;
