-- =============================================================================
-- gold.v_rep_wro_trend_utr_dt
-- -----------------------------------------------------------------------------
-- Pociagi z utrudnieniem i wszystkie pociagi na stacji Wroclaw Glowny (60103)
-- wg dnia tygodnia w ostatnich 6 pelnych miesiacach.
-- Grain: miesiac x dzien tygodnia (1 = pn ... 7 = nd) x pora dnia x przewoznik.
-- kursy_razem = pociagi z utrudnieniem (pociag liczony raz);
-- pociagi     = wszystkie pociagi (przyjazdy + odjazdy tras rozpoczynajacych sie
--               we Wroclawiu; zrealizowane i odwolane).
-- Zrodla: f_train_disruption_daily, f_train_stop_daily, f_train_dep_daily
-- + d_date, d_route, d_train_type. Okno i pory dnia jak w v_rep_wro_trend_utr.
-- =============================================================================

create or replace view gold.v_rep_wro_trend_utr_dt as
with okno as (
    select to_number(to_char(add_months(trunc(maintenance.pkg_tool.f_now_warsaw, 'MM'), -6), 'YYYYMMDD')) as d_od,
           to_number(to_char(trunc(maintenance.pkg_tool.f_now_warsaw, 'MM') - 1, 'YYYYMMDD'))           as d_do,
           (select min(month) * 100 + 99 from gold.f_train_stop_monthly)                                 as d_start
      from dual
),
z as (
    select f.date_id, f.hour_id, f.train_type_id,
           f.runs_total_count                    as kursy_razem,
           0                                     as pociagi
      from gold.f_train_disruption_daily f
     where f.station_id = 60103
    union all
    select f.date_id, f.hour_id, f.train_type_id,
           0,
           f.arrivals_count + f.cancelled_count
      from gold.f_train_stop_daily f
     where f.station_id = 60103
    union all
    select f.date_id, f.hour_id, f.train_type_id,
           0,
           f.departures_count + f.cancelled_count
      from gold.f_train_dep_daily f
      join gold.d_route r on r.id = f.route_id
     where f.station_id = 60103
       and r.from_station_id = 60103            -- tylko pociagi rozpoczynajace bieg we Wroclawiu
)
select d.year * 100 + d.month                                   as month,
       to_char(d.full_date, 'YYYY-MM')                          as month_txt,
       trunc(d.full_date) - trunc(d.full_date, 'IW') + 1        as dzien_tyg,
       case when z.hour_id between  0 and  5 then 'NOC'
            when z.hour_id between  6 and  9 then 'RANO'
            when z.hour_id between 10 and 14 then 'DZIEN'
            when z.hour_id between 15 and 18 then 'POPOL'
            else 'WIECZ' end                                     as pora,
       t.carrier_code                                            as przewoznik_kod,
       t.carrier_name                                            as przewoznik,
       sum(z.kursy_razem)                                        as kursy_razem,
       sum(z.pociagi)                                            as pociagi
  from z
  join gold.d_date d       on d.id = z.date_id
  join gold.d_train_type t on t.id = z.train_type_id
 cross join okno o
 where z.date_id between o.d_od and o.d_do
   and z.date_id > o.d_start
 group by d.year * 100 + d.month,
          to_char(d.full_date, 'YYYY-MM'),
          trunc(d.full_date) - trunc(d.full_date, 'IW') + 1,
          case when z.hour_id between  0 and  5 then 'NOC'
               when z.hour_id between  6 and  9 then 'RANO'
               when z.hour_id between 10 and 14 then 'DZIEN'
               when z.hour_id between 15 and 18 then 'POPOL'
               else 'WIECZ' end,
          t.carrier_code, t.carrier_name;

grant select on gold.v_rep_wro_trend_utr_dt to DEV_APP;