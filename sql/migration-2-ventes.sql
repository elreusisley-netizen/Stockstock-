-- =====================================================================
--  MIGRATION 2 — la vente comme opération
--
--  À exécuter après la migration 1. Rejouable, additive, aucune donnée
--  existante n'est modifiée.
--
--  Ce que ça apporte :
--   • un prix de vente au catalogue, que la vendeuse lit sans pouvoir
--     le changer ;
--   • une table « operations » : chaque vente porte un identifiant
--     fourni par le téléphone, ce qui rend le rejeu inoffensif ;
--   • enregistrer_vente(), seul chemin d'écriture ouvert aux vendeurs ;
--   • annuler_vente(), qui remet le stock sans effacer l'histoire.
--
--  Pourquoi un identifiant d'opération : sans lui, un téléphone qui perd
--  le réseau au mauvais moment ne sait pas si sa vente est passée. S'il
--  réessaie, il vend deux fois. Avec lui, le serveur reconnaît la vente
--  déjà appliquée et renvoie simplement le même résultat.
-- =====================================================================

-- ----------------------------------------------- 1. prix de vente affiché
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
create policy operations_lecture on operations for select
  using (est_membre(organisation_id));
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

-- ------------------------------------------------------------ 6. contrôle
select 'migration 2 terminée' as resultat,
       (select count(*) from information_schema.columns
         where table_name = 'produits' and column_name = 'prix_vente') as prix_vente_1,
       (select count(*) from information_schema.tables
         where table_name = 'operations') as table_operations_1,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname in ('enregistrer_vente', 'annuler_vente')) as fonctions_2,
       (select count(*) from pg_views where viewname = 'produits_vendeur') as vue_1;
