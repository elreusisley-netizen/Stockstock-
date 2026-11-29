-- =====================================================================
--  MIGRATION 8 — les écritures rejouables, pour le hors-connexion
--
--  À exécuter après la migration 7. Rejouable, additive.
--
--  Pourquoi maintenant. La vente est déjà une opération rejouable
--  depuis la phase 1 : elle porte un identifiant fourni par le
--  téléphone, et la base renvoie le résultat déjà enregistré si on la
--  rejoue. L'arrivage, la réservation et sa libération, eux, passent
--  encore par l'ancien chemin — l'application envoie l'état complet.
--  Une file hors-connexion qui rejouerait ce chemin créerait les
--  articles en double au retour du réseau.
--
--  Cette migration leur donne le même traitement qu'à la vente. Rien
--  n'est retiré : l'ancien chemin continue de fonctionner tel quel,
--  c'est une porte supplémentaire, pas un remplacement.
--
--  La règle, identique partout : un identifiant d'opération fourni par
--  le client, et la base qui rend le résultat conservé plutôt que de
--  refaire le travail.
-- =====================================================================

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

-- ------------------------------------------------------------ 5. contrôle
select 'migration 8 terminée' as resultat,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname in ('enregistrer_arrivage','enregistrer_reservation',
                         'liberer_reservation','operations_connues')) as fonctions_4,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname = 'enregistrer_vente') as une_seule_vente_1,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname = 'enregistrer_arrivage') as un_seul_arrivage_1;
