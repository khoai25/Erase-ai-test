-- K-Erase AI - Supabase initial schema
-- Run once in Supabase Dashboard > SQL Editor > New query.
-- This creates the database structure and server-side RPCs. It does NOT migrate old Firebase users.

begin;

-- 1) Settings shared by index.html and admin.html
create table if not exists public.app_settings (
  id boolean primary key default true check (id = true),
  price_per_10k_vnd integer not null default 10 check (price_per_10k_vnd > 0),
  vnd_per_bolt integer not null default 1000 check (vnd_per_bolt > 0),
  daily_free_limit integer not null default 3 check (daily_free_limit >= 0),
  bonus_percent integer not null default 0 check (bonus_percent between 0 and 200),
  min_topup_vnd integer not null default 10000 check (min_topup_vnd > 0),
  packages jsonb not null default '[
    {"id":"pkg1","name":"Gói Cơ Bản","amountVnd":10000,"bolts":10,"popular":false},
    {"id":"pkg2","name":"Gói Phổ Biến","amountVnd":50000,"bolts":55,"popular":true},
    {"id":"pkg3","name":"Gói Chuyên Nghiệp","amountVnd":100000,"bolts":120,"popular":false}
  ]'::jsonb,
  active_payment_method text not null default 'momo',
  allow_multiple_gateways boolean not null default false,
  payment_config jsonb not null default '{
    "momo":{"phone":"0338994627","name":"ADMIN K-ERASE","qrUrl":""},
    "vietqr":{"bankCode":"MB","accountNumber":"0338994627","accountName":"ADMIN K ERASE"},
    "zalopay":{"phone":"0338994627","name":"ADMIN K-ERASE","qrUrl":""},
    "custom":{"name":"Cổng Tùy Chỉnh","info":"Chuyển khoản theo hướng dẫn","qrBase64":""}
  }'::jsonb,
  transfer_prefix text not null default 'KERASE',
  -- User-initiated "I have paid" is never proof of payment. Keep approval manual.
  auto_approve boolean not null default false,
  support_zalo text not null default '0338994627',
  announcement_banner text not null default '',
  maintenance_mode boolean not null default false,
  updated_at timestamptz not null default now(),
  updated_by uuid null references auth.users(id) on delete set null
);

insert into public.app_settings (id) values (true)
on conflict (id) do nothing;

-- 2) User profiles. Passwords are NEVER stored in this table.
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique
    check (username = lower(username) and username ~ '^[a-z0-9_]{3,24}$'),
  role text not null default 'user' check (role in ('user','admin')),
  free_bolts integer not null default 3 check (free_bolts >= 0),
  paid_bolts integer not null default 0 check (paid_bolts >= 0),
  daily_limit_used integer not null default 0 check (daily_limit_used >= 0),
  last_reset_date date not null default ((now() at time zone 'Asia/Ho_Chi_Minh')::date),
  total_erases integer not null default 0 check (total_erases >= 0),
  status text not null default 'active' check (status in ('active','banned')),
  note text not null default '',
  created_at timestamptz not null default now()
);

create index if not exists profiles_username_idx on public.profiles (username);
create index if not exists profiles_created_at_idx on public.profiles (created_at desc);

-- 3) Top-up transactions
create table if not exists public.transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid null references auth.users(id) on delete set null,
  username text not null,
  amount_vnd integer not null check (amount_vnd > 0),
  bolts integer not null check (bolts > 0),
  provider text not null default 'MoMo',
  payment_method text not null default 'momo',
  note text not null default '',
  transfer_note text not null default '',
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  processed_at timestamptz null,
  processed_by uuid null references auth.users(id) on delete set null
);

create index if not exists transactions_user_created_idx on public.transactions (user_id, created_at desc);
create index if not exists transactions_status_created_idx on public.transactions (status, created_at desc);

-- 4) Image-processing usage history
create table if not exists public.usage_logs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid null references auth.users(id) on delete set null,
  username text not null,
  prompt text not null default '',
  source text not null check (source in ('free','paid')),
  remaining_total integer not null default 0 check (remaining_total >= 0),
  timestamp timestamptz not null default now()
);

create index if not exists usage_logs_user_timestamp_idx on public.usage_logs (user_id, timestamp desc);

-- 5) Admin audit trail
create table if not exists public.audit_logs (
  id uuid primary key default gen_random_uuid(),
  admin_user_id uuid null references auth.users(id) on delete set null,
  admin_username text not null default '',
  action text not null,
  detail text not null default '',
  timestamp timestamptz not null default now()
);

create index if not exists audit_logs_timestamp_idx on public.audit_logs (timestamp desc);

-- 6) Profile is created automatically when a Supabase Auth user is created.
create or replace function public.handle_new_auth_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_username text;
  v_daily_limit integer;
begin
  v_username := lower(coalesce(new.raw_user_meta_data ->> 'username', split_part(coalesce(new.email, ''), '@', 1)));

  if v_username !~ '^[a-z0-9_]{3,24}$' then
    raise exception 'Username must be 3-24 lowercase letters, numbers or underscores';
  end if;

  select s.daily_free_limit into v_daily_limit
  from public.app_settings s
  where s.id = true;

  insert into public.profiles (
    id, username, free_bolts, paid_bolts, daily_limit_used,
    last_reset_date, total_erases, status, role
  ) values (
    new.id, v_username, coalesce(v_daily_limit, 3), 0, 0,
    (now() at time zone 'Asia/Ho_Chi_Minh')::date, 0, 'active', 'user'
  );

  return new;
end;
$$;

 revoke all on function public.handle_new_auth_user() from public, anon, authenticated;

drop trigger if exists on_auth_user_created_k_erase on auth.users;
create trigger on_auth_user_created_k_erase
after insert on auth.users
for each row execute function public.handle_new_auth_user();

-- 7) Admin role checker. The function is owned by the database owner and has a pinned empty search_path.
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.profiles p
    where p.id = (select auth.uid())
      and p.role = 'admin'
      and p.status = 'active'
  );
$$;

-- 8) RLS on every table in the exposed public schema.
alter table public.app_settings enable row level security;
alter table public.profiles enable row level security;
alter table public.transactions enable row level security;
alter table public.usage_logs enable row level security;
alter table public.audit_logs enable row level security;

-- Explicit grants are required because this project was created with automatic API grants disabled.
grant usage on schema public to anon, authenticated;
revoke all on public.app_settings, public.profiles, public.transactions, public.usage_logs, public.audit_logs from anon, authenticated;
grant select on public.app_settings to anon, authenticated;
grant select on public.profiles, public.transactions, public.usage_logs, public.audit_logs to authenticated;
grant update (
  price_per_10k_vnd, vnd_per_bolt, daily_free_limit, bonus_percent, min_topup_vnd,
  packages, active_payment_method, allow_multiple_gateways, payment_config,
  transfer_prefix, auto_approve, support_zalo, announcement_banner,
  maintenance_mode, updated_at, updated_by
) on public.app_settings to authenticated;
grant update (
  free_bolts, paid_bolts, daily_limit_used, last_reset_date,
  total_erases, status, note
) on public.profiles to authenticated;
grant insert on public.audit_logs to authenticated;

-- Recreate policies safely if this setup script is rerun.
drop policy if exists app_settings_read_public on public.app_settings;
drop policy if exists app_settings_update_admin on public.app_settings;
drop policy if exists profiles_read_self_or_admin on public.profiles;
drop policy if exists profiles_update_admin on public.profiles;
drop policy if exists transactions_read_owner_or_admin on public.transactions;
drop policy if exists usage_logs_read_owner_or_admin on public.usage_logs;
drop policy if exists audit_logs_read_admin on public.audit_logs;
drop policy if exists audit_logs_insert_admin on public.audit_logs;

create policy app_settings_read_public
on public.app_settings for select to anon, authenticated
using (id = true);

create policy app_settings_update_admin
on public.app_settings for update to authenticated
using ((select public.is_admin()))
with check ((select public.is_admin()));

create policy profiles_read_self_or_admin
on public.profiles for select to authenticated
using (id = (select auth.uid()) or (select public.is_admin()));

create policy profiles_update_admin
on public.profiles for update to authenticated
using ((select public.is_admin()))
with check ((select public.is_admin()));

create policy transactions_read_owner_or_admin
on public.transactions for select to authenticated
using (user_id = (select auth.uid()) or (select public.is_admin()));

create policy usage_logs_read_owner_or_admin
on public.usage_logs for select to authenticated
using (user_id = (select auth.uid()) or (select public.is_admin()));

create policy audit_logs_read_admin
on public.audit_logs for select to authenticated
using ((select public.is_admin()));

create policy audit_logs_insert_admin
on public.audit_logs for insert to authenticated
with check ((select public.is_admin()) and admin_user_id = (select auth.uid()));


-- Direct table inserts are admin-only. Customers must use create_topup_request(),
-- which calculates the amount/bolts/note on the server and always creates a pending order.
drop policy if exists transactions_insert_owner_or_admin on public.transactions;
drop policy if exists transactions_insert_admin_only on public.transactions;
create policy transactions_insert_admin_only on public.transactions for insert to authenticated
with check ((select public.is_admin()));
grant insert on public.transactions to authenticated;

-- 9) Return the current user's profile and reset free daily bolts on the Vietnam calendar day.
create or replace function public.get_my_profile()
returns setof public.profiles
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_today date := (now() at time zone 'Asia/Ho_Chi_Minh')::date;
  v_daily_limit integer;
begin
  if (select auth.uid()) is null then
    raise exception 'Not authenticated';
  end if;

  select s.daily_free_limit into v_daily_limit
  from public.app_settings s where s.id = true;

  update public.profiles p
  set free_bolts = coalesce(v_daily_limit, 3),
      daily_limit_used = 0,
      last_reset_date = v_today
  where p.id = (select auth.uid())
    and p.last_reset_date < v_today;

  return query
  select p.* from public.profiles p where p.id = (select auth.uid());
end;
$$;

-- 10) Atomically consume one bolt after an image operation succeeds.
create or replace function public.consume_bolt(p_prompt text default '')
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user public.profiles%rowtype;
  v_daily_limit integer;
  v_today date := (now() at time zone 'Asia/Ho_Chi_Minh')::date;
  v_source text;
  v_usage_log_id uuid;
begin
  if (select auth.uid()) is null then
    raise exception 'Not authenticated';
  end if;

  select s.daily_free_limit into v_daily_limit
  from public.app_settings s where s.id = true;

  select p.* into v_user
  from public.profiles p
  where p.id = (select auth.uid())
  for update;

  if not found then raise exception 'Profile not found'; end if;
  if v_user.status <> 'active' then raise exception 'Account is disabled'; end if;

  if v_user.last_reset_date < v_today then
    v_user.free_bolts := coalesce(v_daily_limit, 3);
    v_user.daily_limit_used := 0;
    v_user.last_reset_date := v_today;
  end if;

  if v_user.free_bolts > 0 then
    v_user.free_bolts := v_user.free_bolts - 1;
    v_user.daily_limit_used := v_user.daily_limit_used + 1;
    v_source := 'free';
  elsif v_user.paid_bolts > 0 then
    v_user.paid_bolts := v_user.paid_bolts - 1;
    v_source := 'paid';
  else
    raise exception 'Not enough bolts';
  end if;

  v_user.total_erases := v_user.total_erases + 1;
  update public.profiles p
  set free_bolts = v_user.free_bolts,
      paid_bolts = v_user.paid_bolts,
      daily_limit_used = v_user.daily_limit_used,
      last_reset_date = v_user.last_reset_date,
      total_erases = v_user.total_erases
  where p.id = v_user.id;

  insert into public.usage_logs (user_id, username, prompt, source, remaining_total)
  values (v_user.id, v_user.username, coalesce(p_prompt, ''), v_source, v_user.free_bolts + v_user.paid_bolts)
  returning id into v_usage_log_id;

  return jsonb_build_object(
    'username', v_user.username,
    'free_bolts', v_user.free_bolts,
    'paid_bolts', v_user.paid_bolts,
    'remaining_total', v_user.free_bolts + v_user.paid_bolts,
    'source', v_source,
    'usage_log_id', v_usage_log_id,
    'total_erases', v_user.total_erases
  );
end;
$$;



-- Only server-side Edge Functions (service_role) may refund a failed AI operation.
-- Deleting the matching usage row makes refunds idempotent: the same debit cannot be refunded twice.
create or replace function public.refund_bolt_for_user(
  p_user_id uuid,
  p_source text,
  p_usage_log_id uuid
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_log public.usage_logs%rowtype;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Server-only function';
  end if;
  if p_source not in ('free', 'paid') then
    raise exception 'Invalid refund source';
  end if;

  select l.* into v_log
  from public.usage_logs l
  where l.id = p_usage_log_id and l.user_id = p_user_id
  for update;
  if not found then return; end if;

  update public.profiles p
  set free_bolts = case when p_source = 'free' then p.free_bolts + 1 else p.free_bolts end,
      paid_bolts = case when p_source = 'paid' then p.paid_bolts + 1 else p.paid_bolts end,
      daily_limit_used = case when p_source = 'free' then greatest(p.daily_limit_used - 1, 0) else p.daily_limit_used end,
      total_erases = greatest(p.total_erases - 1, 0)
  where p.id = p_user_id;

  delete from public.usage_logs l where l.id = p_usage_log_id and l.user_id = p_user_id;
end;
$$;

-- 11) Create a pending top-up request. This never credits a balance by itself.
create or replace function public.create_topup_request(
  p_amount_vnd integer,
  p_provider text default null,
  p_payment_method text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user public.profiles%rowtype;
  v_settings public.app_settings%rowtype;
  v_bolts integer;
  v_code text;
  v_note text;
  v_tx public.transactions%rowtype;
begin
  if (select auth.uid()) is null then raise exception 'Not authenticated'; end if;

  select p.* into v_user from public.profiles p where p.id = (select auth.uid());
  if not found then raise exception 'Profile not found'; end if;
  if v_user.status <> 'active' then raise exception 'Account is disabled'; end if;

  select s.* into v_settings from public.app_settings s where s.id = true;
  if p_amount_vnd is null or p_amount_vnd < v_settings.min_topup_vnd then
    raise exception 'Minimum top-up is % VND', v_settings.min_topup_vnd;
  end if;

  v_bolts := floor(p_amount_vnd::numeric / v_settings.vnd_per_bolt)::integer;
  v_bolts := v_bolts + floor(v_bolts::numeric * v_settings.bonus_percent / 100)::integer;
  if v_bolts < 1 then raise exception 'Amount is too small'; end if;

  v_code := lpad((floor(random() * 900000) + 100000)::integer::text, 6, '0');
  v_note := upper(v_settings.transfer_prefix) || ' ' || upper(v_user.username) || ' ' || v_code;

  insert into public.transactions (
    user_id, username, amount_vnd, bolts, provider, payment_method,
    note, transfer_note, status
  ) values (
    v_user.id,
    v_user.username,
    p_amount_vnd,
    v_bolts,
    coalesce(nullif(p_provider, ''), v_settings.active_payment_method),
    coalesce(nullif(p_payment_method, ''), v_settings.active_payment_method),
    v_note,
    v_note,
    'pending'
  ) returning * into v_tx;

  return jsonb_build_object(
    'id', v_tx.id,
    'username', v_tx.username,
    'amount_vnd', v_tx.amount_vnd,
    'bolts', v_tx.bolts,
    'provider', v_tx.provider,
    'note', v_tx.note,
    'transfer_note', v_tx.transfer_note,
    'status', v_tx.status,
    'created_at', v_tx.created_at
  );
end;
$$;

-- 12) Approve/reject pending top-ups in a single database transaction.
create or replace function public.approve_topup(p_transaction_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_tx public.transactions%rowtype;
  v_admin public.profiles%rowtype;
begin
  if not (select public.is_admin()) then raise exception 'Admin access required'; end if;

  select p.* into v_admin from public.profiles p where p.id = (select auth.uid());
  select t.* into v_tx from public.transactions t
  where t.id = p_transaction_id and t.status = 'pending'
  for update;
  if not found then raise exception 'Pending transaction not found'; end if;
  if v_tx.user_id is null then raise exception 'Transaction has no linked user'; end if;

  update public.profiles p
  set paid_bolts = p.paid_bolts + v_tx.bolts
  where p.id = v_tx.user_id;

  update public.transactions t
  set status = 'approved', processed_at = now(), processed_by = (select auth.uid())
  where t.id = v_tx.id;

  insert into public.audit_logs (admin_user_id, admin_username, action, detail)
  values ((select auth.uid()), v_admin.username, 'Duyệt đơn nạp',
          'Duyệt đơn ' || v_tx.transfer_note || ' (+' || v_tx.bolts || ' bolts cho ' || v_tx.username || ')');

  return jsonb_build_object('id', v_tx.id, 'status', 'approved', 'bolts', v_tx.bolts, 'username', v_tx.username);
end;
$$;

create or replace function public.reject_topup(p_transaction_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_tx public.transactions%rowtype;
  v_admin public.profiles%rowtype;
begin
  if not (select public.is_admin()) then raise exception 'Admin access required'; end if;

  select p.* into v_admin from public.profiles p where p.id = (select auth.uid());
  select t.* into v_tx from public.transactions t
  where t.id = p_transaction_id and t.status = 'pending'
  for update;
  if not found then raise exception 'Pending transaction not found'; end if;

  update public.transactions t
  set status = 'rejected', processed_at = now(), processed_by = (select auth.uid())
  where t.id = v_tx.id;

  insert into public.audit_logs (admin_user_id, admin_username, action, detail)
  values ((select auth.uid()), v_admin.username, 'Từ chối đơn nạp',
          'Từ chối đơn ' || v_tx.transfer_note || ' của ' || v_tx.username);

  return jsonb_build_object('id', v_tx.id, 'status', 'rejected', 'username', v_tx.username);
end;
$$;


-- Compatibility RPC used by the browser to refresh/reset the daily free balance.
create or replace function public.ensure_daily_free_bolts()
returns setof public.profiles language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Ho_Chi_Minh')::date; v_limit integer;
begin
  if (select auth.uid()) is null then raise exception 'Not authenticated'; end if;
  select daily_free_limit into v_limit from public.app_settings where id=true;
  update public.profiles set free_bolts=coalesce(v_limit,3),daily_limit_used=0,last_reset_date=v_today
    where id=(select auth.uid()) and last_reset_date<v_today;
  return query select * from public.profiles where id=(select auth.uid());
end; $$;

create or replace function public.admin_adjust_bolts(p_username text,p_delta integer,p_reason text default 'Admin điều chỉnh')
returns public.profiles language plpgsql security definer set search_path = '' as $$
declare v_profile public.profiles%rowtype; v_admin public.profiles%rowtype;
begin
 if not (select public.is_admin()) then raise exception 'Admin access required'; end if;
 update public.profiles set paid_bolts=greatest(0,paid_bolts+p_delta),note=coalesce(p_reason,'') where username=p_username returning * into v_profile;
 if not found then raise exception 'User not found'; end if;
 select * into v_admin from public.profiles where id=(select auth.uid());
 insert into public.audit_logs(admin_user_id,admin_username,action,detail) values((select auth.uid()),v_admin.username,'Điều chỉnh Sấm Sét',p_username||' / '||coalesce(p_reason,'')||' / '||p_delta::text);
 return v_profile;
end; $$;

create or replace function public.admin_reset_user_daily(p_username text)
returns public.profiles language plpgsql security definer set search_path = '' as $$
declare v_profile public.profiles%rowtype; v_limit integer;
begin
 if not (select public.is_admin()) then raise exception 'Admin access required'; end if;
 select daily_free_limit into v_limit from public.app_settings where id=true;
 update public.profiles set free_bolts=coalesce(v_limit,3),daily_limit_used=0,last_reset_date=(now() at time zone 'Asia/Ho_Chi_Minh')::date
 where username=p_username returning * into v_profile;
 if not found then raise exception 'User not found'; end if;
 return v_profile;
end; $$;

create or replace function public.admin_set_user_status(p_username text,p_status text)
returns public.profiles language plpgsql security definer set search_path = '' as $$
declare v_profile public.profiles%rowtype;
begin
 if not (select public.is_admin()) then raise exception 'Admin access required'; end if;
 if p_status not in ('active','banned') then raise exception 'Invalid status'; end if;
 update public.profiles set status=p_status where username=p_username returning * into v_profile;
 if not found then raise exception 'User not found'; end if;
 return v_profile;
end; $$;

-- 13) Restrict function execution. SECURITY DEFINER functions must not be callable by anon.
revoke all on function public.is_admin() from public, anon;
revoke all on function public.get_my_profile() from public, anon;
revoke all on function public.consume_bolt(text) from public, anon;
revoke all on function public.refund_bolt_for_user(uuid,text,uuid) from public, anon, authenticated;
revoke all on function public.create_topup_request(integer, text, text) from public, anon;
revoke all on function public.approve_topup(uuid) from public, anon;
revoke all on function public.reject_topup(uuid) from public, anon;
grant execute on function public.is_admin() to authenticated;
grant execute on function public.get_my_profile() to authenticated;
grant execute on function public.consume_bolt(text) to authenticated;
grant execute on function public.refund_bolt_for_user(uuid,text,uuid) to service_role;
grant execute on function public.create_topup_request(integer, text, text) to authenticated;
grant execute on function public.approve_topup(uuid) to authenticated;
grant execute on function public.reject_topup(uuid) to authenticated;


grant execute on function public.ensure_daily_free_bolts() to authenticated;
grant execute on function public.admin_adjust_bolts(text,integer,text) to authenticated;
grant execute on function public.admin_reset_user_daily(text) to authenticated;
grant execute on function public.admin_set_user_status(text,text) to authenticated;
revoke all on function public.ensure_daily_free_bolts() from public, anon;
revoke all on function public.admin_adjust_bolts(text,integer,text) from public, anon;
revoke all on function public.admin_reset_user_daily(text) from public, anon;
revoke all on function public.admin_set_user_status(text,text) from public, anon;

-- Realtime listeners used by index.html and admin.html.
do $$ begin
  if exists(select 1 from pg_publication where pubname='supabase_realtime') then
    begin alter publication supabase_realtime add table public.profiles; exception when duplicate_object then null; when others then null; end;
    begin alter publication supabase_realtime add table public.app_settings; exception when duplicate_object then null; when others then null; end;
    begin alter publication supabase_realtime add table public.transactions; exception when duplicate_object then null; when others then null; end;
    begin alter publication supabase_realtime add table public.usage_logs; exception when duplicate_object then null; when others then null; end;
    begin alter publication supabase_realtime add table public.audit_logs; exception when duplicate_object then null; when others then null; end;
  end if;
end $$;

commit;

-- After creating your first account through the finished registration flow, promote it once:
-- update public.profiles set role = 'admin' where username = 'YOUR_USERNAME';
-- Do NOT promote an account before you have verified its identity.
