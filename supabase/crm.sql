-- CRM interne Groupe Joly Rénovation — initialisation Supabase
-- À exécuter une seule fois dans Supabase > SQL Editor, après sauvegarde.
-- Ce script crée une zone CRM privée et un miroir des nouveaux leads.
-- Il ne rend PAS les données accessibles au public : seul un membre CRM connecté peut lire/modifier.

create extension if not exists pgcrypto;

create table if not exists public.crm_members (
  user_id uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create or replace function public.is_crm_member()
returns boolean
language sql
stable
security definer
set search_path = public, auth
as $$
  select exists (select 1 from public.crm_members m where m.user_id = auth.uid());
$$;

revoke all on function public.is_crm_member() from public;
grant execute on function public.is_crm_member() to authenticated;

create table if not exists public.crm_leads (
  id uuid primary key default gen_random_uuid(),
  source_lead_id text unique,
  tunnel text not null default 'pv',
  type_client text not null default 'particulier',
  nom text not null default 'Sans nom',
  telephone text,
  email text,
  adresse text,
  code_postal text,
  ville text,
  source text,
  details jsonb not null default '{}'::jsonb,
  consentement boolean not null default false,
  stage text not null default 'nouveau' check (stage in ('nouveau','a_qualifier','rendez_vous','devis','gagne','perdu')),
  priority text not null default 'normale' check (priority in ('normale','haute','urgent')),
  assigned_to uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists crm_leads_stage_created_idx on public.crm_leads(stage, created_at desc);
create index if not exists crm_leads_postcode_idx on public.crm_leads(code_postal);

create table if not exists public.crm_tasks (
  id uuid primary key default gen_random_uuid(),
  lead_id uuid not null references public.crm_leads(id) on delete cascade,
  title text not null,
  due_at timestamptz not null default (now() + interval '2 hours'),
  completed boolean not null default false,
  assigned_to uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  completed_at timestamptz
);
create index if not exists crm_tasks_due_idx on public.crm_tasks(completed, due_at);

alter table public.crm_members enable row level security;
alter table public.crm_leads enable row level security;
alter table public.crm_tasks enable row level security;

drop policy if exists "CRM members can read own membership" on public.crm_members;
create policy "CRM members can read own membership" on public.crm_members for select to authenticated using (user_id = auth.uid());
drop policy if exists "CRM members can read leads" on public.crm_leads;
create policy "CRM members can read leads" on public.crm_leads for select to authenticated using (public.is_crm_member());
drop policy if exists "CRM members can update leads" on public.crm_leads;
create policy "CRM members can update leads" on public.crm_leads for update to authenticated using (public.is_crm_member()) with check (public.is_crm_member());
drop policy if exists "CRM members can read tasks" on public.crm_tasks;
create policy "CRM members can read tasks" on public.crm_tasks for select to authenticated using (public.is_crm_member());
drop policy if exists "CRM members can update tasks" on public.crm_tasks;
create policy "CRM members can update tasks" on public.crm_tasks for update to authenticated using (public.is_crm_member()) with check (public.is_crm_member());

revoke all on public.crm_members, public.crm_leads, public.crm_tasks from anon, public;
grant select on public.crm_members to authenticated;
grant select, update on public.crm_leads to authenticated;
grant select, update on public.crm_tasks to authenticated;

-- Seuls les nouveaux leads reçus après installation sont synchronisés.
-- Lecture générique via to_jsonb(NEW), afin de tolérer les colonnes facultatives du formulaire.
create or replace function public.crm_capture_new_lead()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  payload jsonb := to_jsonb(new);
  crm_id uuid;
  lead_key text;
  full_name text;
begin
  lead_key := coalesce(payload->>'id', gen_random_uuid()::text);
  full_name := nullif(trim(concat_ws(' ', nullif(payload->>'prenom',''), nullif(payload->>'nom',''))), '');
  insert into public.crm_leads (
    source_lead_id, tunnel, type_client, nom, telephone, email, adresse,
    code_postal, ville, source, details, consentement
  ) values (
    lead_key,
    coalesce(nullif(payload->>'tunnel',''), 'pv'),
    coalesce(nullif(payload->>'type_client',''), 'particulier'),
    coalesce(full_name, 'Sans nom'),
    nullif(payload->>'telephone',''),
    nullif(payload->>'email',''),
    nullif(payload->>'adresse',''),
    nullif(payload->>'code_postal',''),
    nullif(payload->>'ville',''),
    nullif(payload->>'source',''),
    coalesce(payload->'details','{}'::jsonb),
    coalesce((payload->>'consentement')::boolean, false)
  ) on conflict (source_lead_id) do nothing
  returning id into crm_id;

  if crm_id is not null then
    insert into public.crm_tasks(lead_id, title, due_at)
    values (crm_id, 'Premier contact : qualifier le projet et confirmer les consommations', now() + interval '2 hours');
  end if;
  return new;
end;
$$;

-- Remplace le déclencheur du même nom si le script est réexécuté.
drop trigger if exists crm_capture_new_lead on public.leads;
create trigger crm_capture_new_lead
after insert on public.leads
for each row execute function public.crm_capture_new_lead();

-- Ajout manuel d’un utilisateur au CRM, à faire par l’administrateur après création
-- de son compte Supabase Auth (copier son UUID depuis Authentication > Users) :
-- insert into public.crm_members(user_id) values ('UUID-DE-L-UTILISATEUR');
