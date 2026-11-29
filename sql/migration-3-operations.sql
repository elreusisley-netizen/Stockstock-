-- =====================================================================
--  MIGRATION 3 — un vendeur ne lit que ses propres opérations
--
--  Jusqu'ici la politique laissait tout membre lire toutes les
--  opérations de l'entreprise. L'application filtrait côté téléphone,
--  ce qui ne protège rien : la réponse du serveur contenait déjà les
--  ventes des autres, donc les performances de chacun.
--
--  Rejouable, additive, aucune donnée modifiée.
-- =====================================================================

drop policy if exists operations_lecture on operations;
create policy operations_lecture on operations for select
  using (voit_les_couts(organisation_id) or auteur = auth.uid());

select 'migration 3 terminée' as resultat,
       (select count(*) from pg_policies
         where tablename = 'operations' and policyname = 'operations_lecture') as politique_1;
