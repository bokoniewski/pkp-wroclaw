-- =============================================================================
-- gold.v_rep_wro_trend_pociagi
-- -----------------------------------------------------------------------------
-- Liczba pociagow na stacji Wroclaw Glowny (60103) w ostatnich 6 pelnych
-- miesiacach, kazdy pociag liczony raz: przyjazdy (w tym przelotowe i konczace
-- bieg) + odjazdy tras rozpoczynajacych sie we Wroclawiu; zrealizowane i odwolane.
-- Godzina: przyjazdu, a dla rozpoczynajacych bieg - odjazdu.
-- Grain: miesiac x typ dnia (WD/WE) x pora dnia x przewoznik.
-- Zrodla: f_train_stop_monthly, f_train_dep_monthly + d_route, d_train_type.
-- Okno i pory dnia jak w v_rep_wro_trend_utr.
-- =============================================================================

create or replace view gold.v_rep_wro_trend_pociagi as
with okno as (
    select to_number(to_char(add_months(trunc(maintenance.pkg_tool.f_now_warsaw, 'MM'), -6), 'YYYYMM')) as m_od,
           to_number(to_char(add_months(trunc(maintenance.pkg_tool.f_now_warsaw, 'MM'), -1), 'YYYYMM')) as m_do,
           (select min(month) from gold.f_train_stop_monthly)                                           as m_start
      from dual
),
z as (
    select f.month, f.day_type, f.hour_id, f.train_type_id,
           f.arrivals_count + f.cancelled_count as pociagi
      from gold.f_train_stop_monthly f
     where f.station_id = 60103
    union all
    select f.month, f.day_type, f.hour_id, f.train_type_id,
           f.departures_count + f.cancelled_count
      from gold.f_train_dep_monthly f
      join gold.d_route r on r.id = f.route_id
     where f.station_id = 60103
       and r.from_station_id = 60103            -- tylko pociagi rozpoczynajace bieg we Wroclawiu
)
select z.month,
       substr(to_char(z.month), 1, 4) || '-' || substr(to_char(z.month), 5, 2) as month_txt,
       z.day_type,
       case when z.hour_id between  0 and  5 then 'NOC'
            when z.hour_id between  6 and  9 then 'RANO'
            when z.hour_id between 10 and 14 then 'DZIEN'
            when z.hour_id between 15 and 18 then 'POPOL'
            else 'WIECZ' end                     as pora,
       t.carrier_code                            as przewoznik_kod,
       t.carrier_name                            as przewoznik,
       sum(z.pociagi)                            as pociagi
  from z
  join gold.d_train_type t on t.id = z.train_type_id
 cross join okno o
 where z.month between o.m_od and o.m_do
   and z.month > o.m_start
 group by z.month, z.day_type,
          case when z.hour_id between  0 and  5 then 'NOC'
               when z.hour_id between  6 and  9 then 'RANO'
               when z.hour_id between 10 and 14 then 'DZIEN'
               when z.hour_id between 15 and 18 then 'POPOL'
               else 'WIECZ' end,
          t.carrier_code, t.carrier_name;

grant select on gold.v_rep_wro_trend_pociagi to DEV_APP;