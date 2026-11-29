-- =====================================================================
--  MIGRATION 5 — plusieurs boutiques dans une même entreprise
--
--  À exécuter après la migration 4. Rejouable, additive.
--
--  Principe directeur : une entreprise qui n'a qu'une boutique ne doit
--  rien voir changer. Tant qu'aucune boutique n'est créée, les articles
--  n'en ont pas, les vues ne filtrent rien, et l'application n'affiche
--  aucun sélecteur. La complexité n'apparaît qu'au moment où elle
--  devient utile.
--
--  Rattachement :
--   • un article appartient à une boutique (ou à aucune) ;
--   • un membre peut être rattaché à une boutique ;
--   • un vendeur rattaché ne voit et ne vend que le stock de la sienne ;
--   • un administrateur voit tout, et filtre depuis l'application.
-- =====================================================================

-- --------------------------------------------------------- 1. la table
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
declare deja jsonb; ids uuid[]; n integer; cible uuid;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;
  if p_quantite is null or p_quantite < 1 then raise exception 'Quantité invalide'; end if;
  if p_prix is null or p_prix < 0 then raise exception 'Prix invalide'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  -- Une personne rattachée vend dans sa boutique, quoi qu'elle demande.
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
     set statut = 'vendu', prix = p_prix, canal = p_canal,
         acheteur = nullif(trim(coalesce(p_acheteur, '')), ''),
         date_vente = current_date, date_remise = current_date
   where id = any(ids);

  deja := jsonb_build_object('articles', to_jsonb(ids),
                             'quantite', n, 'montant', p_prix * n,
                             'boutique', cible);

  insert into operations (id, organisation_id, type, charge, resultat, auteur)
  values (p_op, p_org, 'vente',
          jsonb_build_object('produit', p_produit, 'couleur', p_couleur,
                             'taille', p_taille, 'quantite', p_quantite,
                             'prix', p_prix, 'canal', p_canal,
                             'acheteur', p_acheteur, 'boutique', cible),
          deja, auth.uid());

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

-- ------------------------------------------------------------ 8. contrôle
select 'migration 5 terminée' as resultat,
       (select count(*) from information_schema.tables where table_name = 'boutiques') as table_1,
       (select count(*) from information_schema.columns
         where (table_name = 'articles' or table_name = 'membres')
           and column_name = 'boutique_id') as rattachements_2,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname in ('ma_boutique','dans_ma_boutique','affecter_boutique',
                         'ranger_stock_sans_boutique')) as fonctions_4,
       (select count(*) from boutiques) as boutiques_existantes;
