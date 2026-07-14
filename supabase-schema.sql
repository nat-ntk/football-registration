-- ============================================================
-- Football Event Registration — Supabase Schema
-- รัน SQL นี้ใน Supabase SQL Editor ทั้งหมด
-- ============================================================

-- ==================== TABLES ====================

create table if not exists app_config (
  key   text primary key,
  value text not null
);

-- เปลี่ยน CHANGE_ME_MASTER_PASSWORD เป็นรหัสผ่านของคุณ
insert into app_config (key, value) values
  ('master_password', 'CHANGE_ME_MASTER_PASSWORD')
on conflict (key) do nothing;

create table if not exists events (
  id               uuid primary key default gen_random_uuid(),
  slug             text unique not null,
  name             text not null,
  description      text    default '',
  event_date       text    default '',
  venue            text    default '',
  price_per_seat   int     not null default 0,
  capacity         int     not null default 100,
  promptpay_number text    default '',
  admin_pin        text    not null,
  google_sheet_url text    default '',
  created_at       timestamptz default now()
);

create table if not exists registrations (
  id           uuid primary key default gen_random_uuid(),
  event_id     uuid not null references events(id) on delete cascade,
  reg_code     text not null,
  full_name    text not null,
  seats        int  not null default 1,
  total_amount int  not null default 0,
  status       text not null default 'pending', -- pending | confirmed | checked_in
  slip_path    text default '',
  created_at   timestamptz default now(),
  confirmed_at timestamptz,
  checked_in_at timestamptz,
  unique(event_id, reg_code)
);

-- ==================== PERMISSIONS ====================

alter table app_config    disable row level security;
alter table events        disable row level security;
alter table registrations disable row level security;

grant usage  on schema public to anon;
grant all    on all tables    in schema public to anon;
grant all    on all sequences in schema public to anon;
grant execute on all functions in schema public to anon;

-- ==================== STORAGE ====================
-- รัน 2 คำสั่งนี้ใน SQL Editor เพื่อสร้าง bucket สำหรับเก็บสลิป

insert into storage.buckets (id, name, public)
values ('slips', 'slips', true)
on conflict (id) do nothing;

create policy "allow anon upload slips"
  on storage.objects for insert to anon
  with check (bucket_id = 'slips');

create policy "allow public read slips"
  on storage.objects for select to anon
  using (bucket_id = 'slips');

-- ==================== RPC FUNCTIONS ====================

-- สร้างงานใหม่ (ต้องใช้ master password)
create or replace function create_event(
  p_master_password text,
  p_slug             text,
  p_name             text,
  p_description      text,
  p_event_date       text,
  p_venue            text,
  p_price_per_seat   int,
  p_capacity         int,
  p_promptpay_number text,
  p_admin_pin        text
) returns json language plpgsql security definer as $$
declare
  v_master text;
begin
  select value into v_master from app_config where key = 'master_password';
  if p_master_password is distinct from v_master then
    return json_build_object('success', false, 'error', 'รหัสผ่านหลักไม่ถูกต้อง');
  end if;
  if exists(select 1 from events where slug = p_slug) then
    return json_build_object('success', false, 'error', 'slug นี้ถูกใช้งานแล้ว');
  end if;
  insert into events (slug, name, description, event_date, venue, price_per_seat, capacity, promptpay_number, admin_pin)
  values (p_slug, p_name, p_description, p_event_date, p_venue, p_price_per_seat, p_capacity, p_promptpay_number, p_admin_pin);
  return json_build_object('success', true);
end; $$;

-- ดึงข้อมูลงาน (public)
create or replace function get_event(p_slug text)
returns json language plpgsql security definer as $$
declare v_ev events; v_all int; v_conf int;
begin
  select * into v_ev from events where slug = p_slug;
  if not found then return json_build_object('success', false, 'error', 'ไม่พบงานนี้'); end if;
  select coalesce(sum(seats),0) into v_all  from registrations where event_id = v_ev.id;
  select coalesce(sum(seats),0) into v_conf from registrations where event_id = v_ev.id and status in ('confirmed','checked_in');
  return json_build_object(
    'success', true,
    'id', v_ev.id, 'slug', v_ev.slug, 'name', v_ev.name,
    'description', v_ev.description, 'event_date', v_ev.event_date,
    'venue', v_ev.venue, 'price_per_seat', v_ev.price_per_seat,
    'capacity', v_ev.capacity, 'promptpay_number', v_ev.promptpay_number,
    'all_seats', v_all, 'confirmed_seats', v_conf,
    'available_seats', v_ev.capacity - v_all
  );
end; $$;

-- ลงทะเบียน (มี row lock กัน race condition)
create or replace function register_attendee(
  p_slug      text,
  p_full_name text,
  p_seats     int
) returns json language plpgsql security definer as $$
declare v_ev events; v_taken int; v_code text; v_total int;
begin
  select * into v_ev from events where slug = p_slug for update;
  if not found then return json_build_object('success', false, 'error', 'ไม่พบงานนี้'); end if;
  select coalesce(sum(seats),0) into v_taken from registrations where event_id = v_ev.id;
  if v_taken + p_seats > v_ev.capacity then
    return json_build_object('success', false, 'error', 'ที่นั่งไม่เพียงพอ เหลือ ' || (v_ev.capacity - v_taken) || ' ที่');
  end if;
  loop
    v_code := upper(substring(md5(random()::text || clock_timestamp()::text), 1, 6));
    v_code := translate(v_code, '01IOL', 'ABCDE');
    exit when not exists(select 1 from registrations where event_id = v_ev.id and reg_code = v_code);
  end loop;
  v_total := v_ev.price_per_seat * p_seats;
  insert into registrations (event_id, reg_code, full_name, seats, total_amount)
  values (v_ev.id, v_code, p_full_name, p_seats, v_total);
  return json_build_object(
    'success', true,
    'reg_code', v_code, 'total_amount', v_total,
    'promptpay_number', v_ev.promptpay_number
  );
end; $$;

-- เช็คสถานะ (public)
create or replace function get_registration_status(p_slug text, p_reg_code text)
returns json language plpgsql security definer as $$
declare v_ev events; v_reg registrations;
begin
  select * into v_ev from events where slug = p_slug;
  if not found then return json_build_object('success', false, 'error', 'ไม่พบงานนี้'); end if;
  select * into v_reg from registrations where event_id = v_ev.id and upper(reg_code) = upper(p_reg_code);
  if not found then return json_build_object('success', false, 'error', 'ไม่พบรหัสนี้'); end if;
  return json_build_object(
    'success', true,
    'reg_code', v_reg.reg_code, 'full_name', v_reg.full_name,
    'seats', v_reg.seats, 'total_amount', v_reg.total_amount,
    'status', v_reg.status, 'created_at', v_reg.created_at
  );
end; $$;

-- อัพเดตสลิป
create or replace function update_slip(p_slug text, p_reg_code text, p_slip_path text)
returns json language plpgsql security definer as $$
declare v_ev events;
begin
  select * into v_ev from events where slug = p_slug;
  if not found then return json_build_object('success', false, 'error', 'ไม่พบงานนี้'); end if;
  update registrations set slip_path = p_slip_path
  where event_id = v_ev.id and upper(reg_code) = upper(p_reg_code);
  return json_build_object('success', true);
end; $$;

-- Admin: login check
create or replace function admin_login(p_slug text, p_pin text)
returns json language plpgsql security definer as $$
declare v_ev events;
begin
  select * into v_ev from events where slug = p_slug;
  if not found then return json_build_object('success', false, 'error', 'ไม่พบงานนี้'); end if;
  if v_ev.admin_pin <> p_pin then return json_build_object('success', false, 'error', 'PIN ไม่ถูกต้อง'); end if;
  return json_build_object('success', true, 'event_name', v_ev.name);
end; $$;

-- Admin: ดึงรายชื่อทั้งหมด + สถิติ
create or replace function admin_get_registrations(p_slug text, p_pin text)
returns json language plpgsql security definer as $$
declare
  v_ev   events;
  v_rows json;
  v_s    record;
begin
  select * into v_ev from events where slug = p_slug;
  if not found then return json_build_object('success', false, 'error', 'ไม่พบงานนี้'); end if;
  if v_ev.admin_pin <> p_pin then return json_build_object('success', false, 'error', 'PIN ไม่ถูกต้อง'); end if;

  select json_agg(r order by r.created_at desc) into v_rows
  from (select reg_code, full_name, seats, total_amount, status, slip_path,
               created_at, confirmed_at, checked_in_at
        from registrations where event_id = v_ev.id) r;

  select
    count(*)                                                          as total_regs,
    coalesce(sum(seats), 0)                                           as total_seats,
    count(*) filter (where status = 'pending')                        as pending_count,
    count(*) filter (where status = 'confirmed')                      as confirmed_count,
    count(*) filter (where status = 'checked_in')                     as checkedin_count,
    coalesce(sum(seats) filter (where status in ('confirmed','checked_in')), 0) as confirmed_seats,
    coalesce(sum(total_amount) filter (where status in ('confirmed','checked_in')), 0) as confirmed_amount,
    coalesce(sum(total_amount) filter (where status = 'pending'), 0)  as pending_amount
  into v_s
  from registrations where event_id = v_ev.id;

  return json_build_object(
    'success', true,
    'event', row_to_json(v_ev),
    'registrations', coalesce(v_rows, '[]'::json),
    'stats', json_build_object(
      'total_regs', v_s.total_regs, 'total_seats', v_s.total_seats,
      'capacity', v_ev.capacity,
      'pending_count', v_s.pending_count, 'confirmed_count', v_s.confirmed_count,
      'checkedin_count', v_s.checkedin_count, 'confirmed_seats', v_s.confirmed_seats,
      'confirmed_amount', v_s.confirmed_amount, 'pending_amount', v_s.pending_amount
    )
  );
end; $$;

-- Admin: ยืนยันจ่ายเงิน
create or replace function admin_confirm_payment(p_slug text, p_pin text, p_reg_code text)
returns json language plpgsql security definer as $$
declare v_ev events; v_reg registrations;
begin
  select * into v_ev from events where slug = p_slug;
  if not found then return json_build_object('success', false, 'error', 'ไม่พบงานนี้'); end if;
  if v_ev.admin_pin <> p_pin then return json_build_object('success', false, 'error', 'PIN ไม่ถูกต้อง'); end if;
  select * into v_reg from registrations where event_id = v_ev.id and upper(reg_code) = upper(p_reg_code);
  if not found then return json_build_object('success', false, 'error', 'ไม่พบรหัสนี้'); end if;
  if v_reg.status <> 'pending' then return json_build_object('success', false, 'error', 'สถานะไม่ใช่ pending'); end if;
  update registrations set status = 'confirmed', confirmed_at = now() where id = v_reg.id;
  return json_build_object('success', true, 'full_name', v_reg.full_name, 'seats', v_reg.seats);
end; $$;

-- Admin: เช็คอิน
create or replace function admin_check_in(p_slug text, p_pin text, p_reg_code text)
returns json language plpgsql security definer as $$
declare v_ev events; v_reg registrations;
begin
  select * into v_ev from events where slug = p_slug;
  if not found then return json_build_object('success', false, 'error', 'ไม่พบงานนี้'); end if;
  if v_ev.admin_pin <> p_pin then return json_build_object('success', false, 'error', 'PIN ไม่ถูกต้อง'); end if;
  select * into v_reg from registrations where event_id = v_ev.id and upper(reg_code) = upper(p_reg_code);
  if not found then return json_build_object('success', false, 'error', 'ไม่พบรหัสนี้'); end if;
  if v_reg.status = 'checked_in' then
    return json_build_object('success', false, 'error', 'เช็คอินแล้ว (' || to_char(v_reg.checked_in_at at time zone 'Asia/Bangkok', 'HH24:MI') || ' น.)');
  end if;
  if v_reg.status = 'pending' then
    return json_build_object('success', false, 'warning', 'not_paid', 'full_name', v_reg.full_name, 'seats', v_reg.seats, 'reg_code', v_reg.reg_code);
  end if;
  update registrations set status = 'checked_in', checked_in_at = now() where id = v_reg.id;
  return json_build_object('success', true, 'full_name', v_reg.full_name, 'seats', v_reg.seats);
end; $$;

-- Admin: บันทึก Google Sheet URL
create or replace function admin_update_sheet_url(p_slug text, p_pin text, p_sheet_url text)
returns json language plpgsql security definer as $$
declare v_ev events;
begin
  select * into v_ev from events where slug = p_slug;
  if not found then return json_build_object('success', false, 'error', 'ไม่พบงานนี้'); end if;
  if v_ev.admin_pin <> p_pin then return json_build_object('success', false, 'error', 'PIN ไม่ถูกต้อง'); end if;
  update events set google_sheet_url = p_sheet_url where id = v_ev.id;
  return json_build_object('success', true);
end; $$;
