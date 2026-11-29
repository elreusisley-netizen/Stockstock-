-- =====================================================================
--  Essais des écritures rejouables (migration 8).
--
--  Le cas que ces essais doivent couvrir est celui du brief : une
--  vendeuse saisit hors connexion, le réseau revient, la file se rejoue.
--  Rien ne doit être créé deux fois, rien ne doit disparaître.
-- =====================================================================
\set ON_ERROR_STOP on

do $$ begin create role cli nologin; exception when duplicate_object then null; end $$;
grant usage on schema public, auth to cli;
grant select, insert, update, delete on all tables in schema public to cli;
grant usage, select on all sequences in schema public to cli;
grant execute on all functions in schema public, auth to cli;
grant select on articles_vendeur, produits_vendeur to cli;

insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'patron@client.fr'),
  ('44444444-4444-4444-4444-444444444444', 'vendeuse@boutique.cd')
on conflict (id) do nothing;

create or replace function essai(libelle text, reussi boolean)
returns void language plpgsql as $$
begin
  if reussi then raise notice 'ok    %', libelle;
  else raise exception 'ÉCHEC %', libelle; end if;
end $$;

-- --------------------------------------------- mise en place
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
select creer_organisation('Boutique Kinshasa');
set role cli;
insert into produits (organisation_id, nom, echelle, prix_vente)
select id, 'Riz parfumé', 'poids', 50000 from organisations limit 1;
reset role;

-- =====================================================================
--  1. l'arrivage crée le bon nombre d'exemplaires
-- =====================================================================
do $$
declare org uuid; prod uuid; r jsonb;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;

  perform essai('aucun article au départ',
                (select count(*) from articles where organisation_id = org) = 0);

  r := enregistrer_arrivage('d0000000-0000-0000-0000-000000000001', org, prod,
                            null, '1 kg', 12, 20000, 500, 'Grossiste Matadi');

  perform essai('douze exemplaires sont créés',
                (select count(*) from articles where organisation_id = org) = 12);
  perform essai('la fonction rend douze identifiants',
                jsonb_array_length(r -> 'articles') = 12);
  perform essai('le coût unitaire est posé',
                (select count(*) from articles where cout = 20000) = 12);
  perform essai('les frais d''achat aussi',
                (select count(*) from articles where frais_achat = 500) = 12);
  perform essai('le fournisseur est enregistré',
                (select count(*) from articles where fournisseur = 'Grossiste Matadi') = 12);
  perform essai('ils sont tous en stock',
                (select count(*) from articles where statut = 'stock') = 12);
  perform essai('l''opération est inscrite au registre',
                (select type from operations
                  where id = 'd0000000-0000-0000-0000-000000000001') = 'arrivage');
end $$;

-- =====================================================================
--  2. rejouer l'arrivage ne crée rien de plus  — le cœur du sujet
-- =====================================================================
do $$
declare org uuid; prod uuid; r1 jsonb; r2 jsonb;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;

  r1 := enregistrer_arrivage('d0000000-0000-0000-0000-000000000001', org, prod,
                             null, '1 kg', 12, 20000, 500, 'Grossiste Matadi');
  perform essai('rejoué, l''arrivage ne crée aucun exemplaire de plus',
                (select count(*) from articles where organisation_id = org) = 12);
  perform essai('et il rend exactement les mêmes identifiants',
                r1 -> 'articles' =
                (select resultat -> 'articles' from operations
                  where id = 'd0000000-0000-0000-0000-000000000001'));

  --  rejoué dix fois, comme une file qui s'emballe
  for i in 1..10 loop
    perform enregistrer_arrivage('d0000000-0000-0000-0000-000000000001', org, prod,
                                 null, '1 kg', 12, 20000, 500, 'Grossiste Matadi');
  end loop;
  perform essai('rejoué dix fois, toujours douze exemplaires',
                (select count(*) from articles where organisation_id = org) = 12);
  perform essai('une seule opération au registre',
                (select count(*) from operations where type = 'arrivage') = 1);

  --  un autre identifiant, lui, crée vraiment
  r2 := enregistrer_arrivage('d0000000-0000-0000-0000-000000000002', org, prod,
                             null, '1 kg', 3, 20000, 0, null);
  perform essai('un nouvel identifiant crée bien un nouvel arrivage',
                (select count(*) from articles where organisation_id = org) = 15);
  perform essai('et les identifiants rendus sont différents',
                (r2 -> 'articles') <> (r1 -> 'articles'));
end $$;

-- =====================================================================
--  3. ce que l'arrivage refuse
-- =====================================================================
do $$
declare org uuid; prod uuid;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;

  begin
    perform enregistrer_arrivage(null, org, prod, null, '1 kg', 1);
    raise exception 'ÉCHEC un arrivage sans identifiant est passé';
  exception when others then
    if sqlerrm like '%Identifiant%' then raise notice 'ok    un arrivage sans identifiant est refusé';
    else raise; end if;
  end;

  begin
    perform enregistrer_arrivage('d0000000-0000-0000-0000-00000000000a', org, prod,
                                 null, '1 kg', 0);
    raise exception 'ÉCHEC une quantité nulle est passée';
  exception when others then
    if sqlerrm like '%Quantité invalide%' then raise notice 'ok    une quantité nulle est refusée';
    else raise; end if;
  end;

  begin
    perform enregistrer_arrivage('d0000000-0000-0000-0000-00000000000b', org,
                                 '00000000-0000-0000-0000-000000000000',
                                 null, '1 kg', 1);
    raise exception 'ÉCHEC un produit inconnu est passé';
  exception when others then
    if sqlerrm like '%Produit inconnu%' then raise notice 'ok    un produit inconnu est refusé';
    else raise; end if;
  end;

  perform essai('aucun de ces refus n''a créé d''article',
                (select count(*) from articles where organisation_id = org) = 15);
end $$;

-- =====================================================================
--  4. la réservation prend bien le stock, et pas deux fois
-- =====================================================================
do $$
declare org uuid; prod uuid; r jsonb;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;

  r := enregistrer_reservation('e0000000-0000-0000-0000-000000000001', org, prod,
                               null, '1 kg', 4, 'RES-001', 'Mme Nkosi');

  perform essai('quatre exemplaires passent en réservé',
                (select count(*) from articles where statut = 'reserve') = 4);
  perform essai('ils portent la référence',
                (select count(*) from articles where reservation_id = 'RES-001') = 4);
  perform essai('l''acheteur est noté',
                (select count(*) from articles
                  where reservation_id = 'RES-001' and acheteur = 'Mme Nkosi') = 4);
  perform essai('la date de réservation est posée',
                (select count(*) from articles
                  where reservation_id = 'RES-001' and date_reservation = current_date) = 4);
  perform essai('il reste onze exemplaires en stock',
                (select count(*) from articles where statut = 'stock') = 11);

  --  rejeu
  perform enregistrer_reservation('e0000000-0000-0000-0000-000000000001', org, prod,
                                  null, '1 kg', 4, 'RES-001', 'Mme Nkosi');
  perform essai('rejouée, la réservation ne prend pas quatre de plus',
                (select count(*) from articles where statut = 'reserve') = 4);
  perform essai('le stock n''a pas bougé',
                (select count(*) from articles where statut = 'stock') = 11);
end $$;

-- =====================================================================
--  5. on ne réserve pas plus que ce qu'on a
-- =====================================================================
do $$
declare org uuid; prod uuid;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;

  begin
    perform enregistrer_reservation('e0000000-0000-0000-0000-000000000002', org, prod,
                                    null, '1 kg', 99, 'RES-TROP');
    raise exception 'ÉCHEC une réservation au-delà du stock est passée';
  exception when others then
    if sqlerrm like '%Stock insuffisant%' then raise notice 'ok    on ne réserve pas plus que le stock';
    else raise; end if;
  end;

  perform essai('le refus n''a rien réservé',
                (select count(*) from articles where reservation_id = 'RES-TROP') = 0);
  perform essai('le stock est intact après le refus',
                (select count(*) from articles where statut = 'stock') = 11);
  perform essai('aucune opération n''a été inscrite pour ce refus',
                (select count(*) from operations
                  where id = 'e0000000-0000-0000-0000-000000000002') = 0);
end $$;

-- =====================================================================
--  6. libérer une réservation
-- =====================================================================
do $$
declare org uuid; r jsonb;
begin
  select id into org from organisations limit 1;

  r := liberer_reservation('f1000000-0000-0000-0000-000000000001', org, 'RES-001');

  perform essai('les quatre exemplaires reviennent en stock',
                (select count(*) from articles where statut = 'stock') = 15);
  perform essai('plus rien n''est réservé',
                (select count(*) from articles where statut = 'reserve') = 0);
  perform essai('la référence est effacée',
                (select count(*) from articles where reservation_id = 'RES-001') = 0);
  perform essai('la fonction rend les quatre identifiants',
                (r ->> 'quantite')::integer = 4);

  --  rejeu : rien ne doit bouger
  perform liberer_reservation('f1000000-0000-0000-0000-000000000001', org, 'RES-001');
  perform essai('rejouée, la libération ne change rien',
                (select count(*) from articles where statut = 'stock') = 15);
end $$;

-- =====================================================================
--  7. une réservation vendue ne ressuscite pas
--     (le cas qui fait mal : la file rejoue une libération en retard)
-- =====================================================================
do $$
declare org uuid; prod uuid; vendus integer;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;

  perform enregistrer_reservation('e0000000-0000-0000-0000-000000000003', org, prod,
                                  null, '1 kg', 2, 'RES-002');
  --  la cliente paie : les deux exemplaires sont vendus
  update articles set statut = 'vendu', prix = 50000, date_vente = current_date
   where reservation_id = 'RES-002';
  vendus := (select count(*) from articles where statut = 'vendu');
  perform essai('les deux exemplaires sont vendus', vendus = 2);

  --  la libération arrive en retard, depuis la file hors connexion
  perform liberer_reservation('f1000000-0000-0000-0000-000000000002', org, 'RES-002');

  perform essai('une libération tardive ne ressuscite pas du stock vendu',
                (select count(*) from articles where statut = 'vendu') = 2);
  perform essai('et elle ne remet rien en stock',
                (select count(*) from articles where statut = 'stock') = 13);
end $$;

-- =====================================================================
--  8. savoir ce que la base a déjà reçu
-- =====================================================================
do $$
declare org uuid; connues uuid[];
begin
  select id into org from organisations limit 1;

  connues := operations_connues(org, array[
    'd0000000-0000-0000-0000-000000000001'::uuid,   -- passée
    'e0000000-0000-0000-0000-000000000002'::uuid,   -- refusée, donc jamais inscrite
    '99999999-9999-9999-9999-999999999999'::uuid]); -- inconnue

  perform essai('l''opération déjà passée est reconnue',
                'd0000000-0000-0000-0000-000000000001' = any(connues));
  perform essai('celle qui a échoué n''est pas reconnue',
                not ('e0000000-0000-0000-0000-000000000002' = any(connues)));
  perform essai('une inconnue n''est pas reconnue',
                not ('99999999-9999-9999-9999-999999999999' = any(connues)));
  perform essai('la liste vide ne casse rien',
                operations_connues(org, '{}'::uuid[]) = '{}'::uuid[]);
  perform essai('null ne casse rien non plus',
                operations_connues(org, null) = '{}'::uuid[]);
end $$;

-- =====================================================================
--  9. une vendeuse n'enregistre pas d'arrivage
-- =====================================================================
do $$ declare org uuid; begin
  select id into org from organisations limit 1;
  perform inviter(org, 'vendeuse@boutique.cd', 'vendeur');
end $$;
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"vendeuse@boutique.cd"}', false);
select rejoindre_par_invitation();

do $$
declare org uuid; prod uuid; avant integer;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;
  avant := (select count(*) from articles where organisation_id = org);

  begin
    perform enregistrer_arrivage('d0000000-0000-0000-0000-00000000000c', org, prod,
                                 null, '1 kg', 5, 20000);
    raise exception 'ÉCHEC une vendeuse a pu enregistrer un arrivage';
  exception when others then
    if sqlerrm like '%vendeur%' then raise notice 'ok    une vendeuse ne peut pas enregistrer un arrivage';
    else raise; end if;
  end;

  perform essai('et aucun article n''a été créé',
                (select count(*) from articles where organisation_id = org) = avant);

  --  en revanche elle peut réserver : c'est son métier
  perform enregistrer_reservation('e0000000-0000-0000-0000-000000000004', org, prod,
                                  null, '1 kg', 1, 'RES-003');
  perform essai('mais elle peut poser une réservation',
                (select count(*) from articles where reservation_id = 'RES-003') = 1);
end $$;

-- =====================================================================
-- 10. rien n'a été perdu en chemin
-- =====================================================================
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  perform essai('quinze exemplaires en tout, comme créés',
                (select count(*) from articles where organisation_id = org
                   and supprime_le is null) = 15);
  perform essai('aucun article supprimé',
                (select count(*) from articles where supprime_le is not null) = 0);
  perform essai('les deux ventes tiennent toujours',
                (select count(*) from articles where statut = 'vendu') = 2);
  perform essai('les opérations inscrites sont toutes distinctes',
                (select count(*) from operations) =
                (select count(distinct id) from operations));
end $$;

select 'essais rejeu terminés' as resultat,
       (select count(*) from articles) as articles,
       (select count(*) from operations) as operations;
