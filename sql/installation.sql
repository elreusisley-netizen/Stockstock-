-- =====================================================================
--  INSTALLATION — base de données d'un nouveau client
--
--  À exécuter UNE SEULE FOIS, sur un projet Supabase vide :
--  SQL Editor → New query → tout coller → Run.
--
--  Le script est rejouable : le relancer ne détruit rien.
--  Il ne contient aucune adresse email ni aucun nom en dur : le premier
--  compte qui se connecte devient propriétaire de l'espace, et tout le
--  paramétrage (enseigne, tailles, canaux, devise) se fait depuis
--  l'application elle-même.
-- =====================================================================

create extension if not exists pg_trgm;

-- ------------------------------------------------------------- 1. types
-- admin   : toute la gestion, sauf les actes liés à la propriété
-- membre  : même visibilité, sans la gestion des accès
-- vendeur : interface de vente, sans aucun accès aux coûts ni aux marges
do $$ begin
  create type role_membre as enum ('admin', 'membre', 'vendeur');
exception when duplicate_object then null; end $$;
-- base créée avant l'arrivée du rôle vendeur
alter type role_membre add value if not exists 'vendeur';

do $$ begin
  create type statut_article as enum ('commande', 'stock', 'reserve', 'vendu', 'sorti');
exception when duplicate_object then null; end $$;

do $$ begin
  create type motif_sortie as enum ('erreur', 'rembourse', 'perdu', 'offert');
exception when duplicate_object then null; end $$;

-- --------------------------------------------------------- 2. l'instance
--  Une ligne unique qui décrit ce déploiement.
--  ouverte = false : une seule organisation, celle du client (cas normal).
--  ouverte = true  : chaque nouveau compte crée la sienne (mode SaaS).
--  Passer en mode SaaS plus tard tient donc en un UPDATE, sans migration.
create table if not exists instance (
  id       boolean primary key default true check (id),
  ouverte  boolean not null default false,
  cree_le  timestamptz not null default now()
);
insert into instance (id) values (true) on conflict (id) do nothing;

-- ---------------------------------------------------------- 3. les gens
create table if not exists profils (
  id      uuid primary key references auth.users on delete cascade,
  email   text,
  nom     text,
  cree_le timestamptz not null default now()
);

create or replace function creer_profil()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into profils (id, email, nom)
  values (new.id, new.email,
          coalesce(new.raw_user_meta_data->>'name', split_part(new.email, '@', 1)))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists trg_creer_profil on auth.users;
create trigger trg_creer_profil after insert on auth.users
  for each row execute function creer_profil();

-- -------------------------------------------------- 4. les organisations
create table if not exists organisations (
  id           uuid primary key default gen_random_uuid(),
  nom          text not null,
  proprietaire uuid references profils on delete set null,
  fuseau       text not null default 'Europe/Paris',
  cree_le      timestamptz not null default now()
);
-- rejouabilité : la colonne peut manquer sur une base créée avant
alter table organisations add column if not exists proprietaire uuid references profils on delete set null;

create table if not exists membres (
  organisation_id uuid not null references organisations on delete cascade,
  profil_id       uuid not null references profils on delete cascade,
  role            role_membre not null default 'membre',
  cree_le         timestamptz not null default now(),
  primary key (organisation_id, profil_id)
);

create or replace function est_membre(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org and m.profil_id = auth.uid());
$$;

create or replace function est_admin(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org and m.profil_id = auth.uid()
                    and m.role = 'admin');
$$;

create or replace function est_proprietaire(org uuid, profil uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from organisations o
                  where o.id = org and o.proprietaire = profil);
$$;

create or replace function est_vendeur(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org and m.profil_id = auth.uid()
                    and m.role::text = 'vendeur');
$$;

-- Tout sauf vendeur. C'est la condition de lecture des données sensibles :
-- coûts d'achat, marges, journal des modifications, sauvegardes.
create or replace function voit_les_couts(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select est_membre(org) and not est_vendeur(org);
$$;

create table if not exists invitations (
  id              uuid primary key default gen_random_uuid(),
  organisation_id uuid not null references organisations on delete cascade,
  email           text not null,
  role            role_membre not null default 'membre',
  jeton           uuid not null unique default gen_random_uuid(),
  expire_le       timestamptz not null default now() + interval '72 hours',
  accepte_le      timestamptz,
  cree_par        uuid references profils,
  cree_le         timestamptz not null default now()
);
create index if not exists idx_invitations_email on invitations (lower(email))
  where accepte_le is null;

-- ------------------------------------------------------- 5. le catalogue
--  « echelle » est un simple identifiant libre : il renvoie à une échelle
--  définie par le client dans les réglages (pointures, contenances,
--  capacités…). Aucune contrainte de valeur, donc aucune migration à
--  faire quand le client ajoute une échelle.
create table if not exists produits (
  id              uuid primary key default gen_random_uuid(),
  organisation_id uuid not null references organisations on delete cascade,
  nom             text not null,
  echelle         text not null default 'aucune',
  cree_par        uuid references profils,
  cree_le         timestamptz not null default now(),
  supprime_le     timestamptz
);
create index if not exists idx_produits_org on produits (organisation_id) where supprime_le is null;
create index if not exists idx_produits_nom_trgm on produits using gin (nom gin_trgm_ops);

-- adresse publique de la photo, dans l'espace de stockage ci-dessous
alter table produits add column if not exists photo text;

create table if not exists articles (
  id               uuid primary key default gen_random_uuid(),
  organisation_id  uuid not null references organisations on delete cascade,
  produit_id       uuid not null references produits on delete cascade,

  -- les deux axes qui distinguent deux exemplaires d'un même produit
  couleur          text,
  taille           text,

  statut           statut_article not null default 'stock',
  motif            motif_sortie,

  cout             numeric(12,2),
  frais_achat      numeric(12,2) not null default 0,
  prix             numeric(12,2),
  frais_vente      numeric(12,2) not null default 0,

  acheteur         text,
  canal            text,
  fournisseur      text,
  notes            text,

  date_achat       date default current_date,
  date_vente       date,
  date_remise      date,
  reservation_id   text,
  date_reservation date,

  cree_par         uuid references profils,
  cree_le          timestamptz not null default now(),
  modifie_le       timestamptz not null default now(),
  supprime_le      timestamptz,

  constraint motif_si_sorti check (statut <> 'sorti' or motif is not null)
);
create index if not exists idx_articles_liste
  on articles (organisation_id, statut, produit_id) where supprime_le is null;
create index if not exists idx_articles_reservation
  on articles (organisation_id, reservation_id) where statut = 'reserve';

create or replace function toucher_modifie_le()
returns trigger language plpgsql as $$
begin new.modifie_le = now(); return new; end $$;

drop trigger if exists trg_articles_modifie on articles;
create trigger trg_articles_modifie before update on articles
  for each row execute function toucher_modifie_le();

-- --------------------------------------------------------- 6. réglages
--  L'enseigne, le vocabulaire des axes, les échelles, les canaux et la
--  devise. En base et non dans le navigateur : toute l'équipe partage
--  donc la même configuration, et un changement se propage aussitôt.
create table if not exists reglages (
  organisation_id uuid primary key references organisations on delete cascade,
  valeurs         jsonb not null default '{}'::jsonb,
  maj_le          timestamptz not null default now(),
  maj_par         uuid references profils
);

create or replace function toucher_reglages()
returns trigger language plpgsql as $$
begin new.maj_le = now(); new.maj_par = auth.uid(); return new; end $$;

drop trigger if exists trg_reglages_maj on reglages;
create trigger trg_reglages_maj before insert or update on reglages
  for each row execute function toucher_reglages();

-- --------------------------------------------------------- 7. historique
create table if not exists journal (
  id              bigserial primary key,
  organisation_id uuid not null references organisations on delete cascade,
  entite          text not null,
  entite_id       uuid,
  action          text not null,          -- creation | modification | suppression
  diff            jsonb,
  acteur_id       uuid references profils,
  cree_le         timestamptz not null default now()
);
create index if not exists idx_journal_org on journal (organisation_id, cree_le desc);

create or replace function journaliser()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  d jsonb := '{}'::jsonb;
  cle text;
  techniques text[] := array['modifie_le', 'cree_le'];
begin
  if tg_op = 'UPDATE' then
    for cle in select jsonb_object_keys(to_jsonb(new)) loop
      if cle = any(techniques) then continue; end if;
      if to_jsonb(new) -> cle is distinct from to_jsonb(old) -> cle then
        d := d || jsonb_build_object(cle,
                 jsonb_build_array(to_jsonb(old) -> cle, to_jsonb(new) -> cle));
      end if;
    end loop;
    if d = '{}'::jsonb then return new; end if;   -- rien de notable : pas de bruit
  end if;

  insert into journal (organisation_id, entite, entite_id, action, diff, acteur_id)
  values (
    (to_jsonb(coalesce(new, old)) ->> 'organisation_id')::uuid,
    tg_table_name,
    (to_jsonb(coalesce(new, old)) ->> 'id')::uuid,
    case tg_op when 'INSERT' then 'creation'
               when 'UPDATE' then 'modification'
               else 'suppression' end,
    case when tg_op = 'UPDATE' then d else to_jsonb(coalesce(new, old)) end,
    auth.uid()
  );
  return coalesce(new, old);
end $$;

drop trigger if exists trg_journal_articles on articles;
create trigger trg_journal_articles after insert or update or delete on articles
  for each row execute function journaliser();

drop trigger if exists trg_journal_produits on produits;
create trigger trg_journal_produits after insert or update or delete on produits
  for each row execute function journaliser();

-- -------------------------------------------------------- 8. sauvegardes
create table if not exists sauvegardes (
  id              bigserial primary key,
  organisation_id uuid not null references organisations on delete cascade,
  contenu         jsonb not null,
  nb_produits     integer not null default 0,
  nb_articles     integer not null default 0,
  origine         text not null default 'automatique',
  cree_le         timestamptz not null default now()
);
create index if not exists idx_sauvegardes_org on sauvegardes (organisation_id, cree_le desc);

create or replace function faire_sauvegarde(p_org uuid default null,
                                            p_origine text default 'automatique')
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare o record; n integer := 0;
begin
  if p_org is not null and not est_membre(p_org) then
    raise exception 'Accès refusé';
  end if;

  for o in select id from organisations where p_org is null or id = p_org loop
    insert into sauvegardes (organisation_id, contenu, nb_produits, nb_articles, origine)
    select o.id,
           jsonb_build_object(
             'produits', coalesce((select jsonb_agg(to_jsonb(p)) from produits p
                                    where p.organisation_id = o.id and p.supprime_le is null), '[]'::jsonb),
             'articles', coalesce((select jsonb_agg(to_jsonb(a)) from articles a
                                    where a.organisation_id = o.id and a.supprime_le is null), '[]'::jsonb),
             'reglages', coalesce((select valeurs from reglages r
                                    where r.organisation_id = o.id), '{}'::jsonb)
           ),
           (select count(*) from produits p where p.organisation_id = o.id and p.supprime_le is null),
           (select count(*) from articles a where a.organisation_id = o.id and a.supprime_le is null),
           p_origine;
    n := n + 1;

    delete from sauvegardes s
     where s.organisation_id = o.id
       and s.id not in (select id from sauvegardes
                         where organisation_id = o.id
                         order by cree_le desc limit 12);
  end loop;
  return n;
end $$;

-- ------------------------------------------------------ 9. ouvrir l'espace
--  Premier compte connecté = propriétaire. Ensuite, la porte est fermée :
--  on n'entre plus que sur invitation. En mode SaaS (instance.ouverte),
--  chaque nouveau compte obtient au contraire son propre espace.
create or replace function creer_organisation(p_nom text)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare org uuid; ouvert boolean; deja integer;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;

  -- déjà membre quelque part : on renvoie son espace, sans rien créer
  select organisation_id into org from membres where profil_id = auth.uid() limit 1;
  if org is not null then return org; end if;

  select ouverte into ouvert from instance where id;
  select count(*) into deja from organisations;

  if not coalesce(ouvert, false) and deja > 0 then
    raise exception 'Accès refusé : demande une invitation.';
  end if;

  insert into profils (id, email, nom)
  values (auth.uid(), auth.jwt() ->> 'email',
          split_part(coalesce(auth.jwt() ->> 'email', ''), '@', 1))
  on conflict (id) do nothing;

  insert into organisations (nom, proprietaire)
  values (coalesce(nullif(trim(p_nom), ''), 'Mon stock'), auth.uid())
  returning id into org;

  insert into membres (organisation_id, profil_id, role)
  values (org, auth.uid(), 'admin');

  return org;
end $$;

create or replace function rejoindre_par_invitation()
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare inv invitations; mail text;
begin
  mail := lower(coalesce(auth.jwt() ->> 'email', ''));
  if mail = '' then return null; end if;

  select * into inv from invitations
   where lower(email) = mail and accepte_le is null and expire_le > now()
   order by cree_le desc limit 1;

  if inv is null then return null; end if;

  insert into membres (organisation_id, profil_id, role)
  values (inv.organisation_id, auth.uid(), inv.role)
  on conflict (organisation_id, profil_id) do nothing;

  update invitations set accepte_le = now() where id = inv.id;
  return inv.organisation_id;
end $$;

-- ------------------------------------------------------- 10. les accès
create or replace function retirer_membre(p_org uuid, p_profil uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare mail text;
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut gérer les accès.';
  end if;
  if p_profil = auth.uid() then
    raise exception 'Tu ne peux pas retirer ton propre accès.';
  end if;
  if est_proprietaire(p_org, p_profil) then
    raise exception 'Le propriétaire de l''espace ne peut pas être retiré.';
  end if;

  select lower(email) into mail from profils where id = p_profil;

  delete from membres where organisation_id = p_org and profil_id = p_profil;
  delete from invitations
   where organisation_id = p_org and lower(email) = mail and accepte_le is null;
end $$;

create or replace function changer_role(p_org uuid, p_profil uuid, p_role text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut gérer les accès.';
  end if;
  if p_role not in ('admin', 'membre') then
    raise exception 'Rôle inconnu.';
  end if;
  if est_proprietaire(p_org, p_profil) and p_role <> 'admin' then
    raise exception 'Le propriétaire reste administrateur.';
  end if;
  if p_profil = auth.uid() and p_role <> 'admin' then
    raise exception 'Tu ne peux pas retirer tes propres droits d''administrateur.';
  end if;

  update membres set role = p_role::role_membre
   where organisation_id = p_org and profil_id = p_profil;
end $$;

-- ----------------------------- 10 bis. gestion de l'équipe
alter table membres add column if not exists actif boolean not null default true;
alter table membres add column if not exists desactive_le timestamptz;
alter table profils add column if not exists derniere_connexion timestamptz;

-- ------------------------------------- 2. un compte désactivé n'est plus membre
--  C'est la seule modification de comportement de cette migration, et
--  elle ne touche personne : tous les membres existants ont actif = true.
create or replace function est_membre(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org and m.profil_id = auth.uid()
                    and m.actif);
$$;

create or replace function est_admin(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org and m.profil_id = auth.uid()
                    and m.actif and m.role = 'admin');
$$;

create or replace function est_vendeur(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org and m.profil_id = auth.uid()
                    and m.actif and m.role::text = 'vendeur');
$$;

-- --------------------------------------------- 3. activer et désactiver
create or replace function definir_actif(p_org uuid, p_profil uuid, p_actif boolean)
returns void language plpgsql security definer
set search_path = public, pg_temp as $$
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut gérer les accès.';
  end if;
  if p_profil = auth.uid() then
    raise exception 'Tu ne peux pas désactiver ton propre compte.';
  end if;
  if est_proprietaire(p_org, p_profil) and not p_actif then
    raise exception 'Le propriétaire de l''espace ne peut pas être désactivé.';
  end if;

  update membres
     set actif = p_actif,
         desactive_le = case when p_actif then null else now() end
   where organisation_id = p_org and profil_id = p_profil;
end $$;

-- ----------------------------------------- 4. le rôle vendeur est accepté
create or replace function changer_role(p_org uuid, p_profil uuid, p_role text)
returns void language plpgsql security definer
set search_path = public, pg_temp as $$
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut gérer les accès.';
  end if;
  if p_role not in ('admin', 'membre', 'vendeur') then
    raise exception 'Rôle inconnu.';
  end if;
  if est_proprietaire(p_org, p_profil) and p_role <> 'admin' then
    raise exception 'Le propriétaire reste administrateur.';
  end if;
  if p_profil = auth.uid() and p_role <> 'admin' then
    raise exception 'Tu ne peux pas retirer tes propres droits d''administrateur.';
  end if;

  update membres set role = p_role::role_membre
   where organisation_id = p_org and profil_id = p_profil;
end $$;

-- ------------------------------------- 5. inviter en choisissant le rôle
--  L'insertion directe dans invitations reste possible pour un admin,
--  mais elle ne contrôlait pas le rôle demandé. On passe par une
--  fonction, et on refuse tout rôle inventé.
create or replace function inviter(p_org uuid, p_email text, p_role text default 'membre')
returns uuid language plpgsql security definer
set search_path = public, pg_temp as $$
declare mail text; id_inv uuid;
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut inviter.';
  end if;
  if p_role not in ('admin', 'membre', 'vendeur') then
    raise exception 'Rôle inconnu.';
  end if;

  mail := lower(trim(coalesce(p_email, '')));
  if mail = '' or mail not like '%_@_%.__%' then
    raise exception 'Adresse e-mail invalide.';
  end if;

  if exists (select 1 from membres m join profils p on p.id = m.profil_id
              where m.organisation_id = p_org and lower(p.email) = mail) then
    raise exception 'Cette personne fait déjà partie de l''équipe.';
  end if;

  -- une invitation en attente par adresse : la nouvelle remplace l'ancienne
  delete from invitations
   where organisation_id = p_org and lower(email) = mail and accepte_le is null;

  insert into invitations (organisation_id, email, role, cree_par)
  values (p_org, mail, p_role::role_membre, auth.uid())
  returning id into id_inv;

  return id_inv;
end $$;

-- --------------------------------------------- 6. noter la connexion
--  Appelée par l'application à l'ouverture de session.
create or replace function noter_connexion()
returns void language plpgsql security definer
set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return; end if;
  update profils set derniere_connexion = now() where id = auth.uid();
end $$;

-- ---------------------------------- 11. isolation entre organisations
--  La seule barrière qui empêche une organisation de voir les données
--  d'une autre. Sans elle, la clé publique du navigateur suffirait à
--  tout lire : rien ici n'est facultatif.
alter table instance      enable row level security;
alter table organisations enable row level security;
alter table profils       enable row level security;
alter table membres       enable row level security;
alter table invitations   enable row level security;
alter table produits      enable row level security;
alter table articles      enable row level security;
alter table reglages      enable row level security;
alter table journal       enable row level security;
alter table sauvegardes   enable row level security;

drop policy if exists instance_lecture on instance;
create policy instance_lecture on instance for select using (auth.uid() is not null);

drop policy if exists org_lecture on organisations;
create policy org_lecture on organisations for select using (est_membre(id));
drop policy if exists org_modif on organisations;
create policy org_modif on organisations for update using (est_admin(id));

drop policy if exists profils_lecture on profils;
create policy profils_lecture on profils for select using (
  id = auth.uid() or exists (
    select 1 from membres a join membres b using (organisation_id)
     where a.profil_id = auth.uid() and b.profil_id = profils.id));
drop policy if exists profils_modif on profils;
create policy profils_modif on profils for update using (id = auth.uid());
drop policy if exists profils_insert on profils;
create policy profils_insert on profils for insert with check (id = auth.uid());

drop policy if exists membres_lecture on membres;
create policy membres_lecture on membres for select using (est_membre(organisation_id));
drop policy if exists membres_admin on membres;
create policy membres_admin on membres for all using (est_admin(organisation_id))
  with check (est_admin(organisation_id));

drop policy if exists invit_admin on invitations;
create policy invit_admin on invitations for all using (est_admin(organisation_id))
  with check (est_admin(organisation_id));

-- produits, articles, reglages : lecture et écriture pour les membres,
-- suppression définitive réservée aux administrateurs.
do $$ declare t text;
begin
  foreach t in array array['produits', 'reglages'] loop
    execute format('drop policy if exists %1$s_lecture on %1$s', t);
    execute format('create policy %1$s_lecture on %1$s for select using (est_membre(organisation_id))', t);
    execute format('drop policy if exists %1$s_insert on %1$s', t);
    execute format('create policy %1$s_insert on %1$s for insert with check (est_membre(organisation_id))', t);
    execute format('drop policy if exists %1$s_update on %1$s', t);
    execute format('create policy %1$s_update on %1$s for update using (est_membre(organisation_id)) with check (est_membre(organisation_id))', t);
    execute format('drop policy if exists %1$s_delete on %1$s', t);
    execute format('create policy %1$s_delete on %1$s for delete using (est_admin(organisation_id))', t);
  end loop;
end $$;

-- articles : la sécurité au niveau des lignes filtre des LIGNES, jamais
-- des COLONNES. Laisser un vendeur lire une ligne, c'est lui livrer
-- « cout » dans la réponse HTTP, quoi qu'affiche l'interface. On lui
-- ferme donc la table, et on lui sert une vue sans ces colonnes.
drop policy if exists articles_lecture on articles;
create policy articles_lecture on articles for select
  using (voit_les_couts(organisation_id));
drop policy if exists articles_insert on articles;
create policy articles_insert on articles for insert
  with check (voit_les_couts(organisation_id));
drop policy if exists articles_update on articles;
create policy articles_update on articles for update
  using (voit_les_couts(organisation_id))
  with check (voit_les_couts(organisation_id));
drop policy if exists articles_delete on articles;
create policy articles_delete on articles for delete
  using (est_admin(organisation_id));

-- La vue s'exécute avec les droits de son propriétaire et contourne donc
-- la politique ci-dessus — c'est voulu, et c'est pourquoi elle porte sa
-- propre isolation par organisation. Ne jamais retirer le « where ».
drop view if exists articles_vendeur;
create view articles_vendeur as
  select a.id, a.organisation_id, a.produit_id,
         a.couleur, a.taille, a.statut, a.motif,
         a.prix, a.frais_vente,
         a.acheteur, a.canal, a.notes,
         a.date_achat, a.date_vente, a.date_remise,
         a.reservation_id, a.date_reservation,
         a.cree_le, a.modifie_le, a.supprime_le
    from articles a
   where est_membre(a.organisation_id);
--  absentes volontairement : cout, frais_achat, fournisseur, cree_par.
revoke all on articles_vendeur from anon;
grant select on articles_vendeur to authenticated;

drop policy if exists journal_lecture on journal;
create policy journal_lecture on journal for select using (voit_les_couts(organisation_id));

drop policy if exists sauvegardes_lecture on sauvegardes;
create policy sauvegardes_lecture on sauvegardes for select using (voit_les_couts(organisation_id));
-- aucune politique d'écriture sur sauvegardes : seule faire_sauvegarde écrit.

-- -------------------------------------------- 11 bis. photos produit
--  Les images vivent dans le stockage, pas dans une table : une photo
--  rangée en base serait relue à chaque ouverture d'écran, par toute
--  l'équipe. Le premier dossier du chemin est l'identifiant de
--  l'organisation, et c'est lui qui sert de clé d'isolation en écriture.
--
--  ⚠️ Le seau est public EN LECTURE : qui possède l'adresse exacte d'une
--  photo peut l'ouvrir sans être connecté. Les adresses ne sont devinables
--  que de l'intérieur de l'application, mais ce n'est pas un secret. Pour
--  un stock de marchandises c'est le compromis habituel ; si un client a
--  besoin de davantage, passer le seau en privé et servir des adresses
--  signées (plus de code côté application).
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('photos', 'photos', true, 3145728,
        array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
  set public = true,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- membre de l'organisation nommée par le premier dossier du chemin
create or replace function photo_de_mon_organisation(chemin text)
returns boolean language plpgsql stable security definer
set search_path = public, pg_temp as $$
declare premier text;
begin
  premier := split_part(chemin, '/', 1);
  if premier !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    then return false; end if;
  return est_membre(premier::uuid);
end $$;

drop policy if exists photos_lecture on storage.objects;
create policy photos_lecture on storage.objects
  for select using (bucket_id = 'photos');

drop policy if exists photos_ajout on storage.objects;
create policy photos_ajout on storage.objects for insert to authenticated
  with check (bucket_id = 'photos' and photo_de_mon_organisation(name));

drop policy if exists photos_remplacement on storage.objects;
create policy photos_remplacement on storage.objects for update to authenticated
  using (bucket_id = 'photos' and photo_de_mon_organisation(name))
  with check (bucket_id = 'photos' and photo_de_mon_organisation(name));

drop policy if exists photos_retrait on storage.objects;
create policy photos_retrait on storage.objects for delete to authenticated
  using (bucket_id = 'photos' and photo_de_mon_organisation(name));

-- ------------------------------ 11 ter. la vente comme opération
--  Jusqu'ici le prix n'existait qu'au moment de la vente, saisi à la main.
--  Une vendeuse n'a pas à fixer les prix : elle les lit.
alter table produits add column if not exists prix_vente numeric(12,2);

-- -------------------------------------------- 2. le registre des opérations
create table if not exists operations (
  id              uuid primary key,          -- fourni par le client, pas par la base
  organisation_id uuid not null references organisations on delete cascade,
  type            text not null,             -- vente | annulation
  charge          jsonb not null default '{}'::jsonb,
  resultat        jsonb,
  auteur          uuid references profils,
  cree_le         timestamptz not null default now()
);
create index if not exists idx_operations_org on operations (organisation_id, cree_le desc);

alter table operations enable row level security;

drop policy if exists operations_lecture on operations;
-- Un vendeur ne lit que ses propres opérations : laisser passer celles
-- des autres lui donnerait les performances de toute l'équipe.
create policy operations_lecture on operations for select
  using (voit_les_couts(organisation_id) or auteur = auth.uid());
--  Aucune politique d'écriture : seules les fonctions ci-dessous écrivent ici,
--  et elles s'exécutent avec les droits de leur définisseur.

-- --------------------------------------------------- 3. enregistrer une vente
create or replace function enregistrer_vente(
    p_op        uuid,
    p_org       uuid,
    p_produit   uuid,
    p_couleur   text,
    p_taille    text,
    p_quantite  integer,
    p_prix      numeric,
    p_canal     text,
    p_acheteur  text)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; ids uuid[]; n integer;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;
  if p_quantite is null or p_quantite < 1 then raise exception 'Quantité invalide'; end if;
  if p_prix is null or p_prix < 0 then raise exception 'Prix invalide'; end if;

  -- Rejouer la même opération ne vend pas une seconde fois.
  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  -- « for update skip locked » : si deux vendeuses encaissent le même
  -- article au même instant, la seconde passe au suivant au lieu
  -- d'attendre, puis se heurte au contrôle de stock ci-dessous.
  select array_agg(x.id) into ids from (
    select a.id from articles a
     where a.organisation_id = p_org
       and a.produit_id = p_produit
       and a.statut = 'stock'
       and a.supprime_le is null
       and coalesce(a.couleur, '') = coalesce(p_couleur, '')
       and coalesce(a.taille, '')  = coalesce(p_taille, '')
     order by a.date_achat nulls last, a.cree_le
     limit p_quantite
     for update skip locked
  ) x;

  n := coalesce(array_length(ids, 1), 0);
  if n < p_quantite then
    raise exception 'Stock insuffisant : % disponible(s) pour % demandé(s)', n, p_quantite;
  end if;

  update articles
     set statut = 'vendu', prix = p_prix, canal = p_canal,
         acheteur = nullif(trim(coalesce(p_acheteur, '')), ''),
         date_vente = current_date, date_remise = current_date
   where id = any(ids);

  deja := jsonb_build_object('articles', to_jsonb(ids),
                             'quantite', n, 'montant', p_prix * n);

  insert into operations (id, organisation_id, type, charge, resultat, auteur)
  values (p_op, p_org, 'vente',
          jsonb_build_object('produit', p_produit, 'couleur', p_couleur,
                             'taille', p_taille, 'quantite', p_quantite,
                             'prix', p_prix, 'canal', p_canal, 'acheteur', p_acheteur),
          deja, auth.uid());

  return deja;
end $$;

-- ------------------------------------------------------ 4. annuler une vente
--  La vente n'est pas effacée : les articles retournent en stock et
--  l'annulation laisse sa propre trace. Réservée aux administrateurs,
--  comme le demande le cahier des charges.
create or replace function annuler_vente(
    p_op uuid, p_org uuid, p_vente uuid, p_motif text default null)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; v operations; ids uuid[]; n integer;
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut annuler une vente.';
  end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  select * into v from operations
   where id = p_vente and organisation_id = p_org and type = 'vente';
  if v is null then raise exception 'Vente introuvable'; end if;

  if exists (select 1 from operations
              where organisation_id = p_org and type = 'annulation'
                and charge ->> 'vente' = p_vente::text) then
    raise exception 'Cette vente a déjà été annulée.';
  end if;

  select array_agg(value::uuid) into ids
    from jsonb_array_elements_text(v.resultat -> 'articles');

  update articles
     set statut = 'stock', prix = null, canal = null, acheteur = null,
         date_vente = null, date_remise = null
   where id = any(ids) and organisation_id = p_org;
  get diagnostics n = row_count;

  deja := jsonb_build_object('articles', to_jsonb(ids), 'remis', n);

  insert into operations (id, organisation_id, type, charge, resultat, auteur)
  values (p_op, p_org, 'annulation',
          jsonb_build_object('vente', p_vente, 'motif', p_motif),
          deja, auth.uid());

  return deja;
end $$;

-- ------------------------------------------- 5. ce que la vendeuse voit
--  La vue des articles ne porte pas le prix au catalogue : il vit sur le
--  produit. On expose donc aussi un catalogue allégé, sans aucun coût.
drop view if exists produits_vendeur;
create view produits_vendeur as
  select p.id, p.organisation_id, p.nom, p.echelle, p.photo,
         p.prix_vente, p.cree_le, p.supprime_le
    from produits p
   where est_membre(p.organisation_id);
revoke all on produits_vendeur from anon;
grant select on produits_vendeur to authenticated;

-- ------------------------------ 11 quater. plusieurs boutiques
create table if not exists boutiques (
  id              uuid primary key default gen_random_uuid(),
  organisation_id uuid not null references organisations on delete cascade,
  nom             text not null,
  adresse         text,
  actif           boolean not null default true,
  cree_le         timestamptz not null default now()
);
create index if not exists idx_boutiques_org on boutiques (organisation_id) where actif;

alter table boutiques enable row level security;

drop policy if exists boutiques_lecture on boutiques;
create policy boutiques_lecture on boutiques for select
  using (est_membre(organisation_id));
drop policy if exists boutiques_admin on boutiques;
create policy boutiques_admin on boutiques for all
  using (est_admin(organisation_id)) with check (est_admin(organisation_id));

-- ------------------------------------------------------ 2. rattachements
--  Nullable des deux côtés, et c'est voulu : le stock déjà saisi n'a pas
--  de boutique, et il doit continuer de fonctionner tel quel.
alter table articles add column if not exists boutique_id uuid references boutiques on delete set null;
alter table membres  add column if not exists boutique_id uuid references boutiques on delete set null;
create index if not exists idx_articles_boutique
  on articles (organisation_id, boutique_id) where supprime_le is null;

-- --------------------------------------------- 3. la boutique d'un membre
create or replace function ma_boutique(org uuid)
returns uuid language sql stable security definer
set search_path = public, pg_temp as $$
  select m.boutique_id from membres m
   where m.organisation_id = org and m.profil_id = auth.uid() and m.actif
   limit 1;
$$;

--  Vrai si l'article est visible par la personne connectée. Un membre
--  sans rattachement voit tout : c'est le cas de l'entreprise à une
--  seule boutique, et celui des administrateurs.
create or replace function dans_ma_boutique(org uuid, boutique uuid)
returns boolean language sql stable security definer
set search_path = public, pg_temp as $$
  select ma_boutique(org) is null or boutique is not distinct from ma_boutique(org);
$$;

-- ------------------------------------- 4. les vues suivent le rattachement
drop view if exists articles_vendeur;
create view articles_vendeur as
  select a.id, a.organisation_id, a.produit_id, a.boutique_id,
         a.couleur, a.taille, a.statut, a.motif,
         a.prix, a.frais_vente,
         a.acheteur, a.canal, a.notes,
         a.date_achat, a.date_vente, a.date_remise,
         a.reservation_id, a.date_reservation,
         a.cree_le, a.modifie_le, a.supprime_le
    from articles a
   where est_membre(a.organisation_id)
     and dans_ma_boutique(a.organisation_id, a.boutique_id);
--  absentes volontairement : cout, frais_achat, fournisseur, cree_par.
revoke all on articles_vendeur from anon;
grant select on articles_vendeur to authenticated;

-- ------------------------------- 5. la vente puise dans sa boutique
-- L'ancienne signature à neuf paramètres doit disparaître : sans cela
-- PostgreSQL se retrouve avec deux fonctions du même nom et refuse de
-- choisir, ce qui casse l'enregistrement des ventes.
drop function if exists enregistrer_vente(uuid, uuid, uuid, text, text, integer, numeric, text, text);

create or replace function enregistrer_vente(
    p_op        uuid,
    p_org       uuid,
    p_produit   uuid,
    p_couleur   text,
    p_taille    text,
    p_quantite  integer,
    p_prix      numeric,
    p_canal     text,
    p_acheteur  text,
    p_boutique  uuid default null)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; ids uuid[]; n integer; cible uuid; caisse uuid;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;
  if p_quantite is null or p_quantite < 1 then raise exception 'Quantité invalide'; end if;
  if p_prix is null or p_prix < 0 then raise exception 'Prix invalide'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  cible := coalesce(ma_boutique(p_org), p_boutique);
  -- Pas de caisse ouverte : la vente passe quand même. Refuser ici
  -- bloquerait une vendeuse qui a oublié d'ouvrir, au pire moment.
  caisse := caisse_ouverte(p_org, cible);

  select array_agg(x.id) into ids from (
    select a.id from articles a
     where a.organisation_id = p_org
       and a.produit_id = p_produit
       and a.statut = 'stock'
       and a.supprime_le is null
       and coalesce(a.couleur, '') = coalesce(p_couleur, '')
       and coalesce(a.taille, '')  = coalesce(p_taille, '')
       and (cible is null or a.boutique_id is not distinct from cible)
     order by a.date_achat nulls last, a.cree_le
     limit p_quantite
     for update skip locked
  ) x;

  n := coalesce(array_length(ids, 1), 0);
  if n < p_quantite then
    raise exception 'Stock insuffisant : % disponible(s) pour % demandé(s)', n, p_quantite;
  end if;

  update articles
     set statut = 'vendu', prix = p_prix, canal = p_canal,
         acheteur = nullif(trim(coalesce(p_acheteur, '')), ''),
         date_vente = current_date, date_remise = current_date
   where id = any(ids);

  deja := jsonb_build_object('articles', to_jsonb(ids), 'quantite', n,
                             'montant', p_prix * n, 'boutique', cible,
                             'caisse', caisse);

  insert into operations (id, organisation_id, type, charge, resultat, auteur, caisse_id)
  values (p_op, p_org, 'vente',
          jsonb_build_object('produit', p_produit, 'couleur', p_couleur,
                             'taille', p_taille, 'quantite', p_quantite,
                             'prix', p_prix, 'canal', p_canal,
                             'acheteur', p_acheteur, 'boutique', cible),
          deja, auth.uid(), caisse);

  return deja;
end $$;

-- ------------------------------- 6. rattacher un membre à une boutique
create or replace function affecter_boutique(p_org uuid, p_profil uuid, p_boutique uuid)
returns void language plpgsql security definer
set search_path = public, pg_temp as $$
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut rattacher un collaborateur.';
  end if;
  if p_boutique is not null and not exists (
      select 1 from boutiques where id = p_boutique and organisation_id = p_org) then
    raise exception 'Boutique inconnue.';
  end if;
  update membres set boutique_id = p_boutique
   where organisation_id = p_org and profil_id = p_profil;
end $$;

-- ------------- 7. ranger le stock existant dans une boutique
--  Proposé au moment où l'on crée sa première boutique : sans cela, le
--  stock déjà saisi resterait invisible aux vendeurs rattachés.
create or replace function ranger_stock_sans_boutique(p_org uuid, p_boutique uuid)
returns integer language plpgsql security definer
set search_path = public, pg_temp as $$
declare n integer;
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut ranger le stock.';
  end if;
  if not exists (select 1 from boutiques where id = p_boutique and organisation_id = p_org) then
    raise exception 'Boutique inconnue.';
  end if;
  update articles set boutique_id = p_boutique
   where organisation_id = p_org and boutique_id is null;
  get diagnostics n = row_count;
  return n;
end $$;

-- ------------------------------------ 11 quinquies. la caisse
--  Ouverte le matin avec son fond, clôturée le soir en comptant ce
--  qu'on a réellement. Le théorique vient des ventes enregistrées ;
--  l'écart se constate et se commente, il ne se maquille jamais en
--  retouchant une vente.
--
--  Écrit après enregistrer_vente, qui s'en sert : PostgreSQL ne résout
--  ces appels qu'à l'exécution, et tout est en place bien avant le
--  premier usage.

-- ---------------------------------------------------------- 1. la table
create table if not exists caisses (
  id              uuid primary key default gen_random_uuid(),
  organisation_id uuid not null references organisations on delete cascade,
  boutique_id     uuid references boutiques on delete set null,

  ouverte_par     uuid references profils,
  ouverte_le      timestamptz not null default now(),
  fond_initial    numeric(12,2) not null default 0,

  cloturee_par    uuid references profils,
  cloturee_le     timestamptz,
  theorique       jsonb,      -- { "Espèces": 200000, "Mobile Money": 150000 }
  compte          jsonb,      -- ce que la personne a réellement trouvé
  ecart           numeric(12,2),
  commentaire     text
);
create index if not exists idx_caisses_ouverte
  on caisses (organisation_id, boutique_id, ouverte_par) where cloturee_le is null;
create index if not exists idx_caisses_org on caisses (organisation_id, ouverte_le desc);

alter table caisses enable row level security;

--  Un vendeur ne voit que ses propres caisses ; les autres voient tout.
drop policy if exists caisses_lecture on caisses;
create policy caisses_lecture on caisses for select
  using (voit_les_couts(organisation_id) or ouverte_par = auth.uid());
--  Aucune écriture directe : seules les fonctions ci-dessous écrivent.

-- --------------------------------------- 2. rattacher les ventes à la caisse
alter table operations add column if not exists caisse_id uuid references caisses on delete set null;
create index if not exists idx_operations_caisse on operations (caisse_id);

create or replace function caisse_ouverte(p_org uuid, p_boutique uuid default null)
returns uuid language sql stable security definer
set search_path = public, pg_temp as $$
  select c.id from caisses c
   where c.organisation_id = p_org
     and c.ouverte_par = auth.uid()
     and c.cloturee_le is null
     and c.boutique_id is not distinct from coalesce(p_boutique, ma_boutique(p_org))
   order by c.ouverte_le desc
   limit 1;
$$;

-- ------------------------------------------------------ 3. ouvrir la caisse
create or replace function ouvrir_caisse(p_op uuid, p_org uuid,
                                         p_fond numeric default 0,
                                         p_boutique uuid default null)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; cible uuid; id_caisse uuid;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  cible := coalesce(ma_boutique(p_org), p_boutique);

  if caisse_ouverte(p_org, cible) is not null then
    raise exception 'Une caisse est déjà ouverte. Clôture-la avant d''en ouvrir une autre.';
  end if;

  insert into caisses (organisation_id, boutique_id, ouverte_par, fond_initial)
  values (p_org, cible, auth.uid(), coalesce(p_fond, 0))
  returning id into id_caisse;

  deja := jsonb_build_object('caisse', id_caisse, 'fond', coalesce(p_fond, 0));
  insert into operations (id, organisation_id, type, charge, resultat, auteur, caisse_id)
  values (p_op, p_org, 'ouverture_caisse',
          jsonb_build_object('fond', p_fond, 'boutique', cible),
          deja, auth.uid(), id_caisse);
  return deja;
end $$;

-- ------------------------- 4. ce que la caisse devrait contenir
--  Calculé depuis les ventes réellement enregistrées, jamais saisi.
create or replace function theorique_caisse(p_caisse uuid)
returns jsonb language sql stable security definer
set search_path = public, pg_temp as $$
  select coalesce(jsonb_object_agg(canal, montant), '{}'::jsonb)
    from (
      select coalesce(nullif(trim(o.charge ->> 'canal'), ''), 'Non précisé') as canal,
             sum((o.resultat ->> 'montant')::numeric) as montant
        from operations o
       where o.caisse_id = p_caisse and o.type = 'vente'
       group by 1
    ) s;
$$;

-- ----------------------------------------------------- 5. clôturer la caisse
create or replace function cloturer_caisse(p_op uuid, p_caisse uuid,
                                           p_compte jsonb,
                                           p_commentaire text default null)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; c caisses; th jsonb; tot_th numeric; tot_cp numeric; e numeric;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  select * into c from caisses where id = p_caisse;
  if c is null then raise exception 'Caisse introuvable'; end if;
  if not est_membre(c.organisation_id) then raise exception 'Accès refusé'; end if;
  if c.ouverte_par <> auth.uid() and not est_admin(c.organisation_id) then
    raise exception 'Seule la personne qui a ouvert cette caisse, ou un administrateur, peut la clôturer.';
  end if;
  if c.cloturee_le is not null then
    raise exception 'Cette caisse est déjà clôturée.';
  end if;

  th := theorique_caisse(p_caisse);

  select coalesce(sum(value::numeric), 0) into tot_th from jsonb_each_text(th);
  select coalesce(sum(value::numeric), 0) into tot_cp
    from jsonb_each_text(coalesce(p_compte, '{}'::jsonb));

  -- Le fond initial fait partie de ce qu'on doit retrouver en espèces.
  tot_th := tot_th + coalesce(c.fond_initial, 0);
  e := tot_cp - tot_th;

  update caisses
     set cloturee_par = auth.uid(), cloturee_le = now(),
         theorique = th, compte = coalesce(p_compte, '{}'::jsonb),
         ecart = e, commentaire = nullif(trim(coalesce(p_commentaire, '')), '')
   where id = p_caisse;

  deja := jsonb_build_object('caisse', p_caisse, 'theorique', tot_th,
                             'compte', tot_cp, 'ecart', e, 'detail', th);

  insert into operations (id, organisation_id, type, charge, resultat, auteur, caisse_id)
  values (p_op, c.organisation_id, 'cloture_caisse',
          jsonb_build_object('compte', p_compte, 'commentaire', p_commentaire),
          deja, auth.uid(), p_caisse);

  return deja;
end $$;

-- ---------------------------- 11 sexies. notifications et rapport
--  Des notifications nées de faits réels — un écart à la clôture, un
--  stock qui tombe au seuil, une vente annulée par quelqu'un d'autre —
--  et un rapport du jour calculé en base, pour que l'écran de pilotage
--  et le rapport du soir ne puissent pas donner deux chiffres
--  différents.

-- ---------------------------------------------------------- 1. la table
create table if not exists notifications (
  id              uuid primary key default gen_random_uuid(),
  organisation_id uuid not null references organisations on delete cascade,

  --  null = pour tous ceux qui voient les coûts (patron, administrateurs)
  destinataire    uuid references profils on delete cascade,

  type            text not null,     -- ecart_caisse | stock_faible | annulation | rapport
  titre           text not null,
  corps           text,
  donnees         jsonb not null default '{}'::jsonb,

  lu_le           timestamptz,
  cree_le         timestamptz not null default now()
);
create index if not exists idx_notifications_org
  on notifications (organisation_id, cree_le desc);
create index if not exists idx_notifications_non_lues
  on notifications (organisation_id, destinataire) where lu_le is null;

alter table notifications enable row level security;

drop policy if exists notifications_lecture on notifications;
create policy notifications_lecture on notifications for select
  using (est_membre(organisation_id)
         and (destinataire = auth.uid()
              or (destinataire is null and voit_les_couts(organisation_id))));

--  Marquer comme lu est la seule écriture permise, et seulement sur ce
--  qu'on a le droit de lire. Le reste passe par les fonctions.
drop policy if exists notifications_marquage on notifications;
create policy notifications_marquage on notifications for update
  using (est_membre(organisation_id)
         and (destinataire = auth.uid()
              or (destinataire is null and voit_les_couts(organisation_id))))
  with check (est_membre(organisation_id)
         and (destinataire = auth.uid()
              or (destinataire is null and voit_les_couts(organisation_id))));

-- ------------------------------------------------- 2. poser une notification
--  Dédoublonnée : la même chose, le même jour, pour le même destinataire,
--  n'est posée qu'une fois. Sans cela, dix ventes d'affilée sur un
--  produit en fin de stock produiraient dix alertes identiques.
create or replace function notifier(
    p_org         uuid,
    p_destinataire uuid,
    p_type        text,
    p_titre       text,
    p_corps       text default null,
    p_donnees     jsonb default '{}'::jsonb,
    p_cle         text default null)
returns uuid language plpgsql security definer
set search_path = public, pg_temp as $$
declare existante uuid; cle text;
begin
  cle := coalesce(p_cle, p_type || '|' || p_titre);

  select n.id into existante from notifications n
   where n.organisation_id = p_org
     and n.destinataire is not distinct from p_destinataire
     and n.type = p_type
     and coalesce(n.donnees ->> 'cle', n.type || '|' || n.titre) = cle
     and n.cree_le >= date_trunc('day', now())
   limit 1;
  if existante is not null then
    return existante;
  end if;

  insert into notifications (organisation_id, destinataire, type, titre, corps, donnees)
  values (p_org, p_destinataire, p_type, p_titre, p_corps,
          coalesce(p_donnees, '{}'::jsonb) || jsonb_build_object('cle', cle))
  returning id into existante;
  return existante;
end $$;

-- ------------------------------------------------------ 3. marquer comme lu
create or replace function marquer_lu(p_org uuid, p_notification uuid default null)
returns integer language plpgsql security definer
set search_path = public, pg_temp as $$
declare n integer;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;

  update notifications
     set lu_le = now()
   where organisation_id = p_org
     and lu_le is null
     and (p_notification is null or id = p_notification)
     and (destinataire = auth.uid()
          or (destinataire is null and voit_les_couts(p_org)));
  get diagnostics n = row_count;
  return n;
end $$;

-- ------------------------------------------- 3 bis. écrire un montant
--  to_char dépend de la locale du serveur : sur une base en « C » il
--  rend « -5,000. », avec un séparateur anglais et un point qui traîne.
--  On écrit donc les montants nous-mêmes, en séparant les milliers par
--  une espace, sans décimales quand il n'y en a pas.
--
--  La devise n'est pas ajoutée ici : elle appartient aux réglages, et
--  l'application la connaît. Le montant brut reste dans « donnees »
--  pour qu'elle puisse réécrire la ligne à sa façon.
create or replace function montant_texte(m numeric)
returns text language sql immutable as $$
  select case when m is null then ''
              when m < 0 then '-' else '' end ||
         replace(
           regexp_replace(
             case when m = trunc(m) then trunc(abs(m))::text
                  else trim(to_char(abs(m), 'FM9999999990.00')) end,
             '(\d)(?=(\d{3})+(\D|$))', '\1 ', 'g'),
           '.', ',');   -- virgule décimale, comme dans l'interface
$$;

-- --------------------------------------- 4. un écart de caisse se signale
--  Déclenché par la clôture elle-même, pas par l'interface : une caisse
--  clôturée depuis n'importe où produit l'alerte.
create or replace function signaler_ecart()
returns trigger language plpgsql security definer
set search_path = public, pg_temp as $$
declare nom text;
begin
  if new.cloturee_le is null or coalesce(new.ecart, 0) = 0 then
    return new;
  end if;
  if old.cloturee_le is not null then
    return new;   -- déjà clôturée, rien de neuf
  end if;

  select p.email into nom from profils p where p.id = new.ouverte_par;

  perform notifier(
    new.organisation_id, null, 'ecart_caisse',
    case when new.ecart < 0 then 'Manque en caisse' else 'Excédent en caisse' end,
    coalesce(split_part(nom, '@', 1), 'Une caisse') || ' a clôturé avec un écart de '
      || montant_texte(new.ecart) || '.'
      || coalesce(' « ' || new.commentaire || ' »', ''),
    jsonb_build_object('caisse', new.id, 'ecart', new.ecart,
                       'par', new.ouverte_par),
    'ecart|' || new.id::text);
  return new;
end $$;

drop trigger if exists trg_caisse_ecart on caisses;
create trigger trg_caisse_ecart after update on caisses
  for each row execute function signaler_ecart();

-- ------------------------------------- 5. un stock qui tombe au seuil
--  Le seuil vit dans les réglages de l'entreprise ; à défaut, 2.
create or replace function seuil_stock_faible(p_org uuid)
returns integer language sql stable
set search_path = public, pg_temp as $$
  select coalesce((select (valeurs ->> 'seuilStockFaible')::integer
                     from reglages where organisation_id = p_org), 2);
$$;

create or replace function signaler_stock_faible()
returns trigger language plpgsql security definer
set search_path = public, pg_temp as $$
declare reste integer; seuil integer; nom text;
begin
  --  Seule une sortie de stock peut faire tomber sous le seuil.
  if new.statut = 'stock' or old.statut <> 'stock' then
    return new;
  end if;

  seuil := seuil_stock_faible(new.organisation_id);

  select count(*) into reste from articles a
   where a.organisation_id = new.organisation_id
     and a.produit_id = new.produit_id
     and a.statut = 'stock'
     and a.supprime_le is null;

  if reste > seuil then
    return new;
  end if;

  select p.nom into nom from produits p where p.id = new.produit_id;

  perform notifier(
    new.organisation_id, null, 'stock_faible',
    coalesce(nom, 'Un produit') || ' : ' || reste || ' en stock',
    case when reste = 0 then 'Il n''en reste plus un seul.'
         else 'Le seuil d''alerte est à ' || seuil || '.' end,
    jsonb_build_object('produit', new.produit_id, 'reste', reste),
    'stock|' || new.produit_id::text || '|' || reste::text);
  return new;
end $$;

drop trigger if exists trg_stock_faible on articles;
create trigger trg_stock_faible after update of statut on articles
  for each row execute function signaler_stock_faible();

-- --------------------------- 6. une vente annulée par quelqu'un d'autre
--  La vendeuse doit l'apprendre : son chiffre du jour vient de changer.
create or replace function signaler_annulation()
returns trigger language plpgsql security definer
set search_path = public, pg_temp as $$
declare auteur_vente uuid; montant numeric;
begin
  if new.type <> 'annulation' then
    return new;
  end if;

  select o.auteur, (o.resultat ->> 'montant')::numeric
    into auteur_vente, montant
    from operations o
   where o.id = (new.charge ->> 'vente')::uuid;

  if auteur_vente is null or auteur_vente = new.auteur then
    return new;   -- elle l'a annulée elle-même
  end if;

  perform notifier(
    new.organisation_id, auteur_vente, 'annulation',
    'Une de tes ventes a été annulée',
    case when montant is null then null
         else 'Vente de ' || montant_texte(montant) || ' annulée.' end,
    jsonb_build_object('vente', new.charge ->> 'vente'),
    'annul|' || (new.charge ->> 'vente'));
  return new;
end $$;

drop trigger if exists trg_annulation on operations;
create trigger trg_annulation after insert on operations
  for each row execute function signaler_annulation();

-- ------------------------------------------------- 7. le rapport du jour
--  Calculé en base, à partir des ventes réellement enregistrées. Sert à
--  l'écran de pilotage comme au rapport du soir, pour que les deux ne
--  puissent pas donner deux chiffres différents.
create or replace function rapport_jour(p_org uuid, p_jour date default current_date)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare r jsonb;
begin
  if auth.uid() is not null and not est_membre(p_org) then
    raise exception 'Accès refusé';
  end if;

  select jsonb_build_object(
    'jour', p_jour,
    'ventes', coalesce(v.n, 0),
    'montant', coalesce(v.montant, 0),
    'par_canal', coalesce(c.detail, '{}'::jsonb),
    'caisses', coalesce(k.n, 0),
    'ecart', coalesce(k.ecart, 0),
    'stock_faible', coalesce(s.n, 0))
  into r
  from (select count(*) n, coalesce(sum(a.prix), 0) montant
          from articles a
         where a.organisation_id = p_org and a.statut = 'vendu'
           and a.supprime_le is null and a.date_vente = p_jour) v
  left join (select jsonb_object_agg(canal, montant) detail
               from (select coalesce(a.canal, 'Non précisé') canal,
                            coalesce(sum(a.prix), 0) montant
                       from articles a
                      where a.organisation_id = p_org and a.statut = 'vendu'
                        and a.supprime_le is null and a.date_vente = p_jour
                      group by 1) x) c on true
  left join (select count(*) n, coalesce(sum(ca.ecart), 0) ecart
               from caisses ca
              where ca.organisation_id = p_org
                and ca.cloturee_le::date = p_jour) k on true
  left join (select count(*) n from (
               select a.produit_id
                 from articles a
                where a.organisation_id = p_org and a.statut = 'stock'
                  and a.supprime_le is null
                group by a.produit_id
               having count(*) <= seuil_stock_faible(p_org)) y) s on true;

  return r;
end $$;

-- ------------------------------------------- 8. poser le rapport du soir
--  Appelée sans utilisateur connecté par la planification : elle ne
--  vérifie donc pas est_membre, mais n'écrit qu'une notification
--  adressée à ceux qui voient les coûts.
--
--  Une journée sans vente ni clôture ne produit rien.
create or replace function poser_rapports(p_jour date default current_date)
returns integer language plpgsql security definer
set search_path = public, pg_temp as $$
declare o record; r jsonb; n integer := 0;
begin
  for o in select id from organisations loop
    r := rapport_jour(o.id, p_jour);
    continue when (r ->> 'ventes')::integer = 0 and (r ->> 'caisses')::integer = 0;

    perform notifier(
      o.id, null, 'rapport',
      'Rapport du ' || to_char(p_jour, 'DD/MM'),
      (r ->> 'ventes') || ' vente(s) pour ' ||
        montant_texte((r ->> 'montant')::numeric) ||
        case when (r ->> 'caisses')::integer > 0
             then ' · écart de caisse ' || montant_texte((r ->> 'ecart')::numeric)
             else '' end ||
        case when (r ->> 'stock_faible')::integer > 0
             then ' · ' || (r ->> 'stock_faible') || ' produit(s) en stock faible'
             else '' end,
      r, 'rapport|' || p_jour::text);
    n := n + 1;
  end loop;
  return n;
end $$;

-- --------------------------------- 9. la planification du soir (si possible)
--  Comme pour la sauvegarde hebdomadaire : si pg_cron n'est pas
--  disponible, l'installation reste valide et le rapport se demande à la
--  main depuis l'application.
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule('rapport-quotidien')
    where exists (select 1 from cron.job where jobname = 'rapport-quotidien');
  perform cron.schedule('rapport-quotidien', '0 21 * * *',
                        $job$select poser_rapports()$job$);
exception when others then
  raise notice 'pg_cron indisponible : rapport quotidien non planifié (%).', sqlerrm;
end $$;

-- --------------------------- 11 septies. les écritures rejouables
--  L'arrivage, la réservation et sa libération reçoivent le même
--  traitement que la vente : un identifiant d'opération fourni par le
--  client, et la base qui rend le résultat conservé plutôt que de
--  refaire le travail. C'est ce qui rendra la file hors connexion sûre.
--
--  L'ancien chemin d'écriture n'est pas retiré : ceci est une porte de
--  plus, pas un remplacement.

-- ------------------------------------------------- 1. entrer un arrivage
--  Crée p_quantite exemplaires d'un même produit, en une opération.
--  Rejouée, elle ne recrée rien : elle rend les identifiants déjà émis.
create or replace function enregistrer_arrivage(
    p_op          uuid,
    p_org         uuid,
    p_produit     uuid,
    p_couleur     text,
    p_taille      text,
    p_quantite    integer,
    p_cout        numeric default null,
    p_frais_achat numeric default 0,
    p_fournisseur text default null,
    p_date_achat  date default null,
    p_boutique    uuid default null,
    p_statut      text default 'stock')
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; ids uuid[]; cible uuid; st statut_article;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;
  if p_quantite is null or p_quantite < 1 then raise exception 'Quantité invalide'; end if;
  if p_quantite > 500 then raise exception 'Arrivage trop grand : % exemplaires', p_quantite; end if;

  --  Un vendeur ne décide pas des coûts d'achat : il ne les voit même pas.
  if not voit_les_couts(p_org) then
    raise exception 'Un vendeur ne peut pas enregistrer un arrivage.';
  end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  if not exists (select 1 from produits
                  where id = p_produit and organisation_id = p_org
                    and supprime_le is null) then
    raise exception 'Produit inconnu.';
  end if;

  st := case when p_statut = 'commande' then 'commande'::statut_article
             else 'stock'::statut_article end;
  cible := coalesce(ma_boutique(p_org), p_boutique);

  --  « returning into » ne garderait que la dernière ligne : on passe
  --  par une expression commune pour récupérer les identifiants émis.
  with nouveaux as (
    insert into articles (organisation_id, produit_id, couleur, taille, statut,
                          cout, frais_achat, fournisseur, date_achat,
                          boutique_id, cree_par)
    select p_org, p_produit, nullif(p_couleur, ''), nullif(p_taille, ''), st,
           p_cout, coalesce(p_frais_achat, 0),
           nullif(trim(coalesce(p_fournisseur, '')), ''),
           coalesce(p_date_achat, current_date),
           cible, auth.uid()
      from generate_series(1, p_quantite)
    returning id)
  select array_agg(id) into ids from nouveaux;

  deja := jsonb_build_object('articles', to_jsonb(ids), 'quantite', p_quantite,
                             'boutique', cible, 'statut', st);

  insert into operations (id, organisation_id, type, charge, resultat, auteur)
  values (p_op, p_org, 'arrivage',
          jsonb_build_object('produit', p_produit, 'couleur', p_couleur,
                             'taille', p_taille, 'quantite', p_quantite,
                             'cout', p_cout, 'fournisseur', p_fournisseur,
                             'boutique', cible),
          deja, auth.uid());

  return deja;
end $$;

-- -------------------------------------------------- 2. poser une réservation
--  Même mécanique que la vente : on prend les plus anciens exemplaires
--  disponibles, avec « skip locked » pour que deux téléphones qui
--  réservent en même temps ne se disputent pas les mêmes lignes.
create or replace function enregistrer_reservation(
    p_op         uuid,
    p_org        uuid,
    p_produit    uuid,
    p_couleur    text,
    p_taille     text,
    p_quantite   integer,
    p_reference  text,
    p_acheteur   text default null,
    p_boutique   uuid default null)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; ids uuid[]; n integer; cible uuid; ref text;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;
  if p_quantite is null or p_quantite < 1 then raise exception 'Quantité invalide'; end if;

  ref := nullif(trim(coalesce(p_reference, '')), '');
  if ref is null then raise exception 'Référence de réservation manquante'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  cible := coalesce(ma_boutique(p_org), p_boutique);

  select array_agg(x.id) into ids from (
    select a.id from articles a
     where a.organisation_id = p_org
       and a.produit_id = p_produit
       and a.statut = 'stock'
       and a.supprime_le is null
       and coalesce(a.couleur, '') = coalesce(p_couleur, '')
       and coalesce(a.taille, '')  = coalesce(p_taille, '')
       and (cible is null or a.boutique_id is not distinct from cible)
     order by a.date_achat nulls last, a.cree_le
     limit p_quantite
     for update skip locked
  ) x;

  n := coalesce(array_length(ids, 1), 0);
  if n < p_quantite then
    raise exception 'Stock insuffisant : % disponible(s) pour % demandé(s)', n, p_quantite;
  end if;

  update articles
     set statut = 'reserve', reservation_id = ref,
         date_reservation = current_date,
         acheteur = coalesce(nullif(trim(coalesce(p_acheteur, '')), ''), acheteur)
   where id = any(ids);

  deja := jsonb_build_object('articles', to_jsonb(ids), 'quantite', n,
                             'reference', ref, 'boutique', cible);

  insert into operations (id, organisation_id, type, charge, resultat, auteur)
  values (p_op, p_org, 'reservation',
          jsonb_build_object('produit', p_produit, 'couleur', p_couleur,
                             'taille', p_taille, 'quantite', p_quantite,
                             'reference', ref, 'acheteur', p_acheteur,
                             'boutique', cible),
          deja, auth.uid());

  return deja;
end $$;

-- ----------------------------------------------- 3. libérer une réservation
--  Remet en stock les exemplaires d'une référence. Ne touche jamais un
--  article déjà vendu : une réservation libérée après la vente ne doit
--  pas ressusciter du stock qui n'existe plus.
create or replace function liberer_reservation(
    p_op        uuid,
    p_org       uuid,
    p_reference text)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; ids uuid[]; ref text;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;

  ref := nullif(trim(coalesce(p_reference, '')), '');
  if ref is null then raise exception 'Référence de réservation manquante'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  select array_agg(a.id) into ids from articles a
   where a.organisation_id = p_org
     and a.reservation_id = ref
     and a.statut = 'reserve'
     and a.supprime_le is null
     and dans_ma_boutique(a.organisation_id, a.boutique_id);

  update articles
     set statut = 'stock', reservation_id = null, date_reservation = null
   where id = any(coalesce(ids, '{}'::uuid[]));

  deja := jsonb_build_object('articles', to_jsonb(coalesce(ids, '{}'::uuid[])),
                             'quantite', coalesce(array_length(ids, 1), 0),
                             'reference', ref);

  insert into operations (id, organisation_id, type, charge, resultat, auteur)
  values (p_op, p_org, 'liberation',
          jsonb_build_object('reference', ref), deja, auth.uid());

  return deja;
end $$;

-- ------------------------------- 4. savoir ce que la base a déjà reçu
--  Au retour du réseau, le téléphone demande lesquelles de ses
--  opérations en attente sont déjà passées. Plus sûr que de les rejouer
--  toutes en espérant que l'idempotence tienne : elle tient, mais
--  autant ne pas refaire le voyage.
create or replace function operations_connues(p_org uuid, p_ids uuid[])
returns uuid[] language sql stable security definer
set search_path = public, pg_temp as $$
  select coalesce(array_agg(o.id), '{}'::uuid[])
    from operations o
   where o.organisation_id = p_org
     and est_membre(p_org)
     and o.id = any(coalesce(p_ids, '{}'::uuid[]));
$$;

-- ------------------------ 11 octies. dépanner un mot de passe
--  Depuis que l'entrée se fait par mot de passe, deux situations
--  laissent quelqu'un dehors : le compte sans mot de passe, et l'oubli.
--  Il n'y a pas de réinitialisation par email ici — c'est justement ce
--  qui ne marchait pas. L'administrateur dépanne donc depuis
--  l'application, sans jamais ouvrir l'éditeur SQL.
--
--  Et jamais sur le propriétaire : sans cette règle, un administrateur
--  prendrait sa place. La propriété ne se retire pas, elle ne se vole
--  pas non plus.

-- ------------------------------------------------- 1. la fonction
create or replace function definir_mot_de_passe(p_profil uuid, p_mdp text)
returns void language plpgsql security definer
set search_path = public, auth, extensions, pg_temp as $$
declare v_org uuid; v_proprio uuid; v_mail text;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if p_mdp is null or length(p_mdp) < 8 then
    raise exception 'Le mot de passe doit faire au moins 8 caractères.';
  end if;

  --  L'entreprise où l'appelant est administrateur ET où la personne
  --  visée est membre. S'il n'y en a aucune, il n'a rien à y faire.
  select m.organisation_id into v_org
    from membres m
   where m.profil_id = p_profil
     and est_admin(m.organisation_id)
   limit 1;

  if v_org is null then
    raise exception 'Cette personne ne fait pas partie d''une entreprise que tu administres.';
  end if;

  select o.proprietaire into v_proprio from organisations o where o.id = v_org;
  if v_proprio = p_profil and p_profil <> auth.uid() then
    raise exception 'Le mot de passe du propriétaire ne peut être changé que par lui-même.';
  end if;

  select u.email into v_mail from auth.users u where u.id = p_profil;
  if v_mail is null then
    raise exception 'Compte introuvable.';
  end if;

  update auth.users
     set encrypted_password = extensions.crypt(p_mdp, extensions.gen_salt('bf')),
         --  Un compte né d'un lien magique peut n'avoir jamais été
         --  confirmé : sans cela la connexion par mot de passe échoue.
         email_confirmed_at = coalesce(email_confirmed_at, now()),
         updated_at = now()
   where id = p_profil;

  --  Trace : qui, pour qui, quand. Jamais le mot de passe lui-même.
  insert into journal (organisation_id, entite, entite_id, action, diff, acteur_id)
  values (v_org, 'acces', p_profil, 'modification',
          jsonb_build_object('mot_de_passe', 'défini par un administrateur',
                             'compte', v_mail),
          auth.uid());
end $$;

revoke all on function definir_mot_de_passe(uuid, text) from public;
grant execute on function definir_mot_de_passe(uuid, text) to authenticated;

-- --------------------------------- 2. qui peut déjà entrer, et qui non
--  L'écran d'équipe doit pouvoir le dire sans lire auth.users, qui
--  reste fermée. Une fonction, pas une vue : on ne rend qu'un booléen
--  par membre de son entreprise, rien d'autre.
create or replace function acces_etablis(p_org uuid)
returns table (profil_id uuid, a_un_mot_de_passe boolean)
language sql security definer
set search_path = public, auth, pg_temp as $$
  select m.profil_id,
         (u.encrypted_password is not null and u.encrypted_password <> '')
    from membres m
    join auth.users u on u.id = m.profil_id
   where m.organisation_id = p_org
     and est_admin(p_org);
$$;

revoke all on function acces_etablis(uuid) from public;
grant execute on function acces_etablis(uuid) to authenticated;

-- ------------------------------------------------------- 12. temps réel
do $$ begin alter publication supabase_realtime add table articles;
exception when duplicate_object then null; end $$;
do $$ begin alter publication supabase_realtime add table produits;
exception when duplicate_object then null; end $$;
do $$ begin alter publication supabase_realtime add table membres;
exception when duplicate_object then null; end $$;
do $$ begin alter publication supabase_realtime add table reglages;
exception when duplicate_object then null; end $$;

-- ------------------------- 13. sauvegarde hebdomadaire (si disponible)
--  pg_cron n'existe pas sur tous les forfaits. S'il manque, le reste de
--  l'installation est valide : la sauvegarde se déclenche alors à la main
--  depuis Réglages → Sauvegardes.
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule('sauvegarde-hebdomadaire')
    where exists (select 1 from cron.job where jobname = 'sauvegarde-hebdomadaire');
  perform cron.schedule('sauvegarde-hebdomadaire', '0 3 * * 1',
                        $job$select faire_sauvegarde(null, 'automatique')$job$);
exception when others then
  raise notice 'pg_cron indisponible : sauvegarde automatique non planifiée (%).', sqlerrm;
end $$;

-- ---------------------------------------------------------- 14. contrôle
select 'installation terminée' as resultat,
       (select count(*) from information_schema.tables
         where table_schema = 'public'
           and table_name in ('instance','organisations','profils','membres','invitations',
                              'produits','articles','reglages','journal','sauvegardes',
                              'operations','boutiques','caisses',
                              'notifications')) as tables_attendues_14,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname in ('est_membre','est_admin','est_proprietaire','creer_organisation',
                         'rejoindre_par_invitation','retirer_membre','changer_role',
                         'faire_sauvegarde','journaliser','creer_profil',
                         'enregistrer_vente','annuler_vente',
                         'definir_actif','inviter','noter_connexion',
                         'ma_boutique','dans_ma_boutique','affecter_boutique',
                         'ranger_stock_sans_boutique',
                         'caisse_ouverte','ouvrir_caisse','theorique_caisse',
                         'cloturer_caisse',
                         'definir_mot_de_passe','acces_etablis',
                         'notifier','marquer_lu','montant_texte','seuil_stock_faible',
                         'rapport_jour','poser_rapports',
                         'enregistrer_arrivage','enregistrer_reservation',
                         'liberer_reservation','operations_connues'))
         as fonctions_attendues_35,
       (select count(*) from pg_views where viewname in ('articles_vendeur','produits_vendeur')) as vues_vendeur_2,
       (select count(*) from pg_policies where schemaname = 'public') as politiques;
