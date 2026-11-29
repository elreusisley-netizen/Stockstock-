-- Objets fournis par Supabase, recréés à l'identique pour pouvoir
-- exécuter installation.sql sur un PostgreSQL nu.
create extension if not exists pgcrypto;

create schema if not exists auth;

create table if not exists auth.users (
  id                  uuid primary key default gen_random_uuid(),
  email               text unique,
  raw_user_meta_data  jsonb default '{}'::jsonb,
  created_at          timestamptz default now(),
  -- les colonnes que Supabase gère lui-même, reproduites ici pour que
  -- les fonctions qui les touchent soient réellement éprouvées
  encrypted_password  text,
  email_confirmed_at  timestamptz,
  updated_at          timestamptz default now()
);

-- Chez Supabase, pgcrypto vit dans le schéma « extensions ». Ici il est
-- déjà dans « public » : on expose les deux fonctions dont les
-- migrations se servent sous le même chemin, pour que le SQL éprouvé
-- soit exactement celui qui partira en production.
create schema if not exists extensions;
create extension if not exists pgcrypto;
create or replace function extensions.crypt(text, text) returns text
  language sql immutable as $$ select public.crypt($1, $2) $$;
create or replace function extensions.gen_salt(text) returns text
  language sql volatile as $$ select public.gen_salt($1) $$;

-- L'utilisateur courant du test, posé par set_config.
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('test.uid', true), '')::uuid;
$$;

create or replace function auth.jwt() returns jsonb language sql stable as $$
  select coalesce(nullif(current_setting('test.jwt', true), ''), '{}')::jsonb;
$$;

-- espace de stockage, réduit à ce que l'installation utilise
create schema if not exists storage;
create table if not exists storage.buckets (
  id text primary key, name text, public boolean default false,
  file_size_limit bigint, allowed_mime_types text[]
);
create table if not exists storage.objects (
  id uuid primary key default gen_random_uuid(),
  bucket_id text references storage.buckets, name text,
  owner uuid, created_at timestamptz default now()
);
alter table storage.objects enable row level security;

do $$ begin create publication supabase_realtime;
exception when duplicate_object then null; end $$;

do $$ begin create role anon nologin;          exception when duplicate_object then null; end $$;
do $$ begin create role authenticated nologin; exception when duplicate_object then null; end $$;
