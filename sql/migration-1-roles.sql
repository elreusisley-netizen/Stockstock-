-- =====================================================================
--  MIGRATION 1 — le rôle vendeur, et des prix d'achat réellement
--  inaccessibles
--
--  À exécuter sur une base déjà installée. Rejouable : la relancer ne
--  détruit rien et ne change rien une seconde fois.
--  Aucune donnée n'est modifiée, aucun accès existant n'est retiré :
--  les comptes « admin » et « membre » gardent exactement ce qu'ils ont.
--
--  Ce que ça apporte :
--   • un troisième rôle, « vendeur » ;
--   • la lecture de la table articles fermée aux vendeurs ;
--   • une vue articles_vendeur sans aucune colonne de coût ni de marge.
--
--  Pourquoi une vue et pas un simple filtre : la sécurité au niveau des
--  lignes (RLS) filtre des LIGNES, jamais des COLONNES. Autoriser un
--  vendeur à lire une ligne d'articles, c'est lui livrer « cout » dans
--  la réponse HTTP, quoi qu'affiche l'interface.
-- =====================================================================

-- ------------------------------------------------- 1. la valeur d'énumération
--  Hors bloc transactionnel et sans l'employer ailleurs dans ce script :
--  PostgreSQL refuse d'utiliser une valeur d'énumération dans la même
--  transaction que son ajout. Partout plus bas, on compare donc
--  « role::text = 'vendeur' » et jamais la valeur typée.
alter type role_membre add value if not exists 'vendeur';

-- ---------------------------------------------------- 2. savoir qui est qui
create or replace function est_vendeur(org uuid)
returns boolean language sql stable security definer
set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org
                    and m.profil_id = auth.uid()
                    and m.role::text = 'vendeur');
$$;

-- Tout sauf vendeur : c'est la condition de lecture des données sensibles.
create or replace function voit_les_couts(org uuid)
returns boolean language sql stable security definer
set search_path = public, pg_temp as $$
  select est_membre(org) and not est_vendeur(org);
$$;

-- --------------------------------- 3. fermer la table articles aux vendeurs
drop policy if exists articles_lecture on articles;
create policy articles_lecture on articles for select
  using (voit_les_couts(organisation_id));

-- L'écriture directe reste ouverte aux membres non vendeurs. Les ventes
-- saisies par un vendeur passeront par une fonction dédiée (migration 2) :
-- d'ici là, le vendeur ne peut tout simplement pas écrire ici.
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

-- Le journal expose les anciennes et nouvelles valeurs, donc les coûts.
drop policy if exists journal_lecture on journal;
create policy journal_lecture on journal for select
  using (voit_les_couts(organisation_id));

-- Les sauvegardes contiennent le catalogue complet, coûts compris.
drop policy if exists sauvegardes_lecture on sauvegardes;
create policy sauvegardes_lecture on sauvegardes for select
  using (voit_les_couts(organisation_id));

-- ------------------------------------------ 4. ce que le vendeur peut lire
--  Une vue, pas une table : les colonnes absentes ne peuvent pas fuir,
--  puisqu'elles n'existent pas dans le résultat.
--
--  La vue s'exécute avec les droits de son propriétaire et contourne donc
--  la politique ci-dessus — c'est voulu, et c'est pourquoi elle porte sa
--  propre clause d'isolation par organisation. Rien d'autre ne la protège :
--  ne jamais retirer le « where est_membre ».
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

-- ------------------------------------------------------- 5. contrôle
select 'migration 1 terminée' as resultat,
       (select count(*) from pg_enum e join pg_type t on t.oid = e.enumtypid
         where t.typname = 'role_membre' and e.enumlabel = 'vendeur') as role_vendeur_1,
       (select count(*) from pg_views where viewname = 'articles_vendeur') as vue_1,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname in ('est_vendeur', 'voit_les_couts')) as fonctions_2,
       (select count(*) from information_schema.columns
         where table_name = 'articles_vendeur'
           and column_name in ('cout', 'frais_achat', 'fournisseur')) as colonnes_sensibles_0;
