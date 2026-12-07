-- =========================================================================
-- POZZOLI MELÓDICO NO BOLSO - LIMPEZA FINAL DA TABELA ANTIGA (users_plano)
-- Execute SOMENTE após fazer o deploy do app (Vercel) e das Edge Functions
-- (clever-action e super-worker).
-- =========================================================================

-- 1. Garantir que qualquer registro restante em users_plano esteja em user_plans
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

-- 2. Atualizar handle_new_user() para usar somente public.user_plans
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
declare
  v_plano_nome text;
  v_valid_plano public.tipo_plano;
begin
  v_plano_nome := lower(nullif(trim(coalesce(new.raw_user_meta_data->>'plan', '')), ''));

  if v_plano_nome in ('anual', 'vitalicio') then
    v_valid_plano := v_plano_nome::public.tipo_plano;
  end if;

  insert into public.profiles (id, email, name, photo_url, plan)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name', split_part(new.email, '@', 1)),
    new.raw_user_meta_data->>'avatar_url',
    case when v_valid_plano is not null then v_valid_plano::text else null end
  )
  on conflict (id) do nothing;

  if v_valid_plano is not null then
    insert into public.user_plans (user_id, plano_id, data_inicio, data_final, status)
    values (
      new.id,
      v_valid_plano,
      timezone('utc'::text, now()),
      case when v_valid_plano = 'anual'::public.tipo_plano then timezone('utc'::text, now()) + interval '1 year' else null end,
      'primeiro-acesso'
    )
    on conflict (user_id) do nothing;
  end if;

  return new;
end;
$$;

-- 3. Atualizar handle_user_plans_sync() para não depender mais de users_plano
create or replace function public.handle_user_plans_sync()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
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

  update public.profiles
  set plan = new.plano_id::text,
      updated_at = now()
  where id = new.user_id;

  return new;
end;
$$;

-- 4. Excluir a tabela antiga users_plano com segurança
drop table if exists public.users_plano cascade;
