-- =========================================================================
-- POZZOLI MELÓDICO NO BOLSO - MIGRAÇÃO SEGURA (SEM PERDER ASSINANTES)
-- Cole e execute no SQL Editor do projeto:
-- https://supabase.com/dashboard/project/ejjemzuvyzmxyjteeonz/sql/new
-- =========================================================================

-- 1. Garantir os dois planos padrão ('anual' e 'vitalicio') em public.planos
insert into public.planos (nome, titulo, duracao_dias)
values
  ('vitalicio', 'Plano Vitalício', null),
  ('anual', 'Plano Anual', 365)
on conflict (nome) do update
set titulo = excluded.titulo,
    duracao_dias = excluded.duracao_dias;

-- 2. Remover fallback automático para 'vitalicio' ao criar usuário manual em auth.users
alter table public.profiles alter column plan set default null;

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

-- 3. Criar enum tipo_plano ('anual' | 'vitalicio') e tabela public.user_plans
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

-- 4. Migrar todos os assinantes existentes de users_plano -> user_plans sem perder ninguém
insert into public.user_plans (user_id, plano_id, data_inicio, data_final, status, created_at, updated_at)
select
  up.id as user_id,
  (case
    when lower(coalesce(p.nome, pr.plan, '')) = 'anual' then 'anual'::public.tipo_plano
    else 'vitalicio'::public.tipo_plano
  end) as plano_id,
  coalesce(up.data_inicio, up.created_at, timezone('utc'::text, now())) as data_inicio,
  case
    when lower(coalesce(p.nome, pr.plan, '')) = 'anual'
      then coalesce(up.data_final, coalesce(up.data_inicio, up.created_at, now()) + interval '1 year')
    else null
  end as data_final,
  coalesce(up.status, 'ativo') as status,
  coalesce(up.created_at, timezone('utc'::text, now())) as created_at,
  coalesce(up.updated_at, timezone('utc'::text, now())) as updated_at
from public.users_plano up
left join public.planos p on p.id = up.plano_id
left join public.profiles pr on pr.id = up.id
where exists (select 1 from auth.users u where u.id = up.id)
on conflict (user_id) do nothing;

-- 5. Ativar trigger de sincronização automática user_plans -> profiles e users_plano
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
