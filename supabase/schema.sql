-- =========================================================================
-- POZZOLI MELÓDICO NO BOLSO - SCHEMA SUPABASE (PostgreSQL + RLS)
-- Cole este script no SQL Editor do painel Supabase:
-- https://supabase.com/dashboard/project/ejjemzuvyzmxyjteeonz/sql/new
-- =========================================================================

-- 1. Tabela de Planos (Anual e Vitalício)
create table if not exists public.planos (
  id uuid primary key default gen_random_uuid(),
  nome text not null unique,           -- 'anual' | 'vitalicio'
  titulo text not null,                -- 'Plano Anual' | 'Plano Vitalício'
  duracao_dias integer,                -- 365 para anual, NULL para vitalício
  created_at timestamptz not null default now()
);

alter table public.planos enable row level security;

drop policy if exists "Qualquer usuário lê os planos" on public.planos;
create policy "Qualquer usuário lê os planos"
  on public.planos for select
  to anon, authenticated
  using ( true );

-- Inserir os dois planos padrão (Anual e Vitalício)
insert into public.planos (nome, titulo, duracao_dias)
values
  ('vitalicio', 'Plano Vitalício', null),
  ('anual', 'Plano Anual', 365)
on conflict (nome) do update
set titulo = excluded.titulo,
    duracao_dias = excluded.duracao_dias;

-- 2. Tabela users_plano (idêntica ao modelo das imagens)
create table if not exists public.users_plano (
  id uuid primary key default gen_random_uuid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  updated_at timestamptz default now(),
  plano_id uuid references public.planos(id) on delete set null,
  data_inicio timestamptz,
  data_final timestamptz,
  status text default 'primeiro-acesso'::text
);

create index if not exists idx_users_plano_plano_id on public.users_plano(plano_id);

alter table public.users_plano enable row level security;

drop policy if exists "Usuário lê o próprio plano" on public.users_plano;
create policy "Usuário lê o próprio plano"
  on public.users_plano for select
  to authenticated
  using ( (select auth.uid()) = id );

drop policy if exists "Usuário insere o próprio plano" on public.users_plano;
drop policy if exists "Usuário atualiza o próprio plano" on public.users_plano;

-- Usuário autenticado só pode ler o próprio plano; apenas a transição
-- inicial de 'primeiro-acesso' -> 'ativo' é permitida no cliente, sem alterar
-- plano_id, data_inicio ou data_final.
revoke update on public.users_plano from authenticated;
grant update (status, updated_at) on public.users_plano to authenticated;

create policy "Usuário ativa o primeiro acesso do próprio plano"
  on public.users_plano for update
  to authenticated
  using ( (select auth.uid()) = id and status = 'primeiro-acesso' )
  with check ( (select auth.uid()) = id and status = 'ativo' );

-- Trigger para atualizar updated_at, impedir alteração indevida de plano/vigência
-- por clientes autenticados e calcular data_final automaticamente
create or replace function public.handle_users_plano_dates()
returns trigger
language plpgsql
security invoker set search_path = ''
as $$
declare
  v_nome_plano text;
  v_jwt_role text;
begin
  v_jwt_role := coalesce(
    current_setting('request.jwt.claim.role', true),
    (select auth.jwt() ->> 'role'),
    ''
  );

  if tg_op = 'UPDATE' and v_jwt_role = 'authenticated' then
    new.plano_id := old.plano_id;
    new.data_inicio := old.data_inicio;
    new.data_final := old.data_final;
    if old.status <> 'primeiro-acesso' then
      new.status := old.status;
    end if;
  end if;

  new.updated_at := now();

  if new.plano_id is not null then
    select p.nome into v_nome_plano
    from public.planos p
    where p.id = new.plano_id;

    if new.data_inicio is null and new.status = 'ativo' then
      new.data_inicio := now();
    end if;

    if v_nome_plano = 'anual' and new.data_inicio is not null and new.data_final is null then
      new.data_final := new.data_inicio + interval '1 year';
    elsif v_nome_plano = 'vitalicio' then
      new.data_final := null;
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists trg_users_plano_dates on public.users_plano;
create trigger trg_users_plano_dates
  before insert or update on public.users_plano
  for each row execute procedure public.handle_users_plano_dates();

-- 2B. Tabela user_plans (com enum tipo_plano 'anual' | 'vitalicio' e syncpay_transaction_id)
do $$
begin
  if not exists (
    select 1 from pg_type t
    join pg_namespace n on n.oid = t.typnamespace
    where n.nspname = 'public' and t.typname = 'tipo_plano'
  ) then
    create type public.tipo_plano as enum ('anual', 'vitalicio');
  end if;
end $$;

create table if not exists public.user_plans (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique references auth.users(id) on delete cascade,
  plano_id public.tipo_plano not null,
  data_inicio timestamptz not null default timezone('utc'::text, now()),
  data_final timestamptz,
  status text not null default 'ativo'::text,
  created_at timestamptz not null default timezone('utc'::text, now()),
  updated_at timestamptz not null default timezone('utc'::text, now()),
  syncpay_transaction_id text default null
);

create index if not exists idx_user_plans_user_id on public.user_plans(user_id);

alter table public.user_plans enable row level security;

drop policy if exists "Usuário lê o próprio user_plans" on public.user_plans;
create policy "Usuário lê o próprio user_plans"
  on public.user_plans for select
  to authenticated
  using ( (select auth.uid()) = user_id );

revoke update on public.user_plans from authenticated;
grant update (status, updated_at) on public.user_plans to authenticated;

drop policy if exists "Usuário ativa primeiro acesso em user_plans" on public.user_plans;
create policy "Usuário ativa primeiro acesso em user_plans"
  on public.user_plans for update
  to authenticated
  using ( (select auth.uid()) = user_id and status = 'primeiro-acesso' )
  with check ( (select auth.uid()) = user_id and status = 'ativo' );

create or replace function public.handle_user_plans_sync()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
declare
  v_plano_uuid uuid;
begin
  new.updated_at := timezone('utc'::text, now());

  if new.data_inicio is null then
    new.data_inicio := timezone('utc'::text, now());
  end if;

  if new.plano_id = 'anual'::public.tipo_plano and new.data_final is null then
    new.data_final := new.data_inicio + interval '1 year';
  elsif new.plano_id = 'vitalicio'::public.tipo_plano then
    new.data_final := null;
  end if;

  select id into v_plano_uuid
  from public.planos
  where nome = new.plano_id::text
  limit 1;

  update public.profiles
  set plan = new.plano_id::text,
      updated_at = now()
  where id = new.user_id;

  insert into public.users_plano (id, plano_id, data_inicio, data_final, status, updated_at)
  values (new.user_id, v_plano_uuid, new.data_inicio, new.data_final, new.status, now())
  on conflict (id) do update
  set plano_id = excluded.plano_id,
      data_inicio = excluded.data_inicio,
      data_final = excluded.data_final,
      status = excluded.status,
      updated_at = now();

  return new;
end;
$$;

drop trigger if exists trg_user_plans_sync on public.user_plans;
create trigger trg_user_plans_sync
  before insert or update on public.user_plans
  for each row execute procedure public.handle_user_plans_sync();

-- 3. Tabela de Perfis e Progresso do Aluno
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text,
  name text default 'Estudante de Música',
  instrument text default 'Voz / Solfejo',
  avatar text default '🎵',
  photo_url text,
  plan text default null,
  daily_goal_minutes integer default 15,
  streak_days integer default 1,
  last_practice_date date default current_date,
  favorites text[] default '{}',
  studied text[] default '{}',
  custom_series jsonb default '[]'::jsonb,
  stats jsonb default '{"totalPracticeMinutes": 0, "totalSessions": 0, "weeklyPractice": [0,0,0,0,0,0,0], "history": []}'::jsonb,
  updated_at timestamptz default now()
);

alter table public.profiles enable row level security;

drop policy if exists "Usuários leem o próprio perfil" on public.profiles;
create policy "Usuários leem o próprio perfil"
  on public.profiles for select
  to authenticated
  using ( (select auth.uid()) = id );

drop policy if exists "Usuários criam o próprio perfil" on public.profiles;
create policy "Usuários criam o próprio perfil"
  on public.profiles for insert
  to authenticated
  with check ( (select auth.uid()) = id );

drop policy if exists "Usuários atualizam o próprio perfil" on public.profiles;
create policy "Usuários atualizam o próprio perfil"
  on public.profiles for update
  to authenticated
  using ( (select auth.uid()) = id )
  with check ( (select auth.uid()) = id );

-- Trigger que protege campos críticos de cobrança/revogação em public.profiles
-- contra alterações diretas vindas de sessões authenticated do navegador
create or replace function public.protect_profile_billing_fields()
returns trigger
language plpgsql
security invoker set search_path = ''
as $$
declare
  v_jwt_role text;
begin
  v_jwt_role := coalesce(
    current_setting('request.jwt.claim.role', true),
    (select auth.jwt() ->> 'role'),
    ''
  );

  if v_jwt_role = 'authenticated' then
    new.plan := old.plan;
    if coalesce((old.stats ->> 'accessRevoked')::boolean, false) = true then
      new.stats := coalesce(new.stats, '{}'::jsonb) || jsonb_build_object(
        'accessRevoked', true,
        'revokedAt', old.stats -> 'revokedAt',
        'activeDeviceSession', null
      );
    elsif new.stats is not null and (new.stats ? 'accessRevoked' or new.stats ? 'revokedAt') then
      new.stats := (new.stats - 'accessRevoked' - 'revokedAt');
      if old.stats ? 'accessRevoked' then
        new.stats := new.stats || jsonb_build_object('accessRevoked', old.stats -> 'accessRevoked');
      end if;
      if old.stats ? 'revokedAt' then
        new.stats := new.stats || jsonb_build_object('revokedAt', old.stats -> 'revokedAt');
      end if;
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists trg_protect_profile_billing_fields on public.profiles;
create trigger trg_protect_profile_billing_fields
  before update on public.profiles
  for each row execute procedure public.protect_profile_billing_fields();

-- 4. Trigger para criar profile (+ users_plano somente quando um plano explícito vier no metadata, ex: webhooks)
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
declare
  v_plano_nome text;
  v_plano_id uuid;
begin
  v_plano_nome := nullif(trim(coalesce(new.raw_user_meta_data->>'plan', '')), '');

  if v_plano_nome is not null then
    select id into v_plano_id
    from public.planos
    where nome = v_plano_nome
    limit 1;
  end if;

  insert into public.profiles (id, email, name, photo_url, plan)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name', split_part(new.email, '@', 1)),
    new.raw_user_meta_data->>'avatar_url',
    case when v_plano_id is not null then v_plano_nome else null end
  )
  on conflict (id) do nothing;

  if v_plano_id is not null then
    insert into public.users_plano (id, plano_id, data_inicio, data_final, status)
    values (
      new.id,
      v_plano_id,
      now(),
      case when v_plano_nome = 'anual' then now() + interval '1 year' else null end,
      'primeiro-acesso'
    )
    on conflict (id) do nothing;
  end if;

  return new;
end;
$$;

revoke all on function public.handle_new_user() from public, anon, authenticated;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

-- 5. Tabela de Compras Autorizadas e Logs do Webhook SyncPay
create table if not exists public.authorized_purchases (
  id bigint generated always as identity primary key,
  email text unique not null,
  plan text default 'vitalicio',
  transaction_code text default 'SYNCPAY',
  created_at timestamptz default now()
);

alter table public.authorized_purchases enable row level security;

create index if not exists idx_authorized_purchases_email
  on public.authorized_purchases (lower(email));

drop policy if exists "Usuário autenticado lê a própria compra" on public.authorized_purchases;
create policy "Usuário autenticado lê a própria compra"
  on public.authorized_purchases for select
  to authenticated
  using ( lower(email) = lower((select auth.jwt() ->> 'email')) );

create table if not exists public.webhook_raw_events (
  id uuid primary key default gen_random_uuid(),
  provider text not null default 'syncpay',
  event_type text,
  transaction_id text,
  email text,
  status text,
  payload jsonb not null,
  created_at timestamptz not null default now()
);

alter table public.webhook_raw_events enable row level security;
revoke all on public.webhook_raw_events from public, anon, authenticated;
create index if not exists idx_webhook_raw_events_email on public.webhook_raw_events(lower(email));

-- 6. Tokens únicos com expiração (24h) para criação e redefinição de senha (/criar-senha)
create table if not exists public.password_reset_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  email text not null,
  token_hash text not null unique,
  purpose text not null default 'welcome', -- 'welcome' | 'recovery'
  expires_at timestamptz not null,
  used_at timestamptz,
  created_at timestamptz not null default now()
);

alter table public.password_reset_tokens enable row level security;
revoke all on public.password_reset_tokens from public, anon, authenticated;
create index if not exists idx_password_reset_tokens_email on public.password_reset_tokens(lower(email));
create index if not exists idx_password_reset_tokens_user_id on public.password_reset_tokens(user_id);

-- Habilita Realtime em public.profiles para desconexão instantânea ao entrar em outro aparelho
do $$
begin
  if not exists (
    select 1
    from pg_publication_tables
    where pubname = 'supabase_publication'
      and schemaname = 'public'
      and tablename = 'profiles'
  ) then
    -- Tenta publicação padrão do Supabase Realtime ('supabase_realtime')
    if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
       and not exists (
         select 1 from pg_publication_tables
         where pubname = 'supabase_realtime'
           and schemaname = 'public'
           and tablename = 'profiles'
       ) then
      alter publication supabase_realtime add table public.profiles;
    end if;
  end if;
end $$;

