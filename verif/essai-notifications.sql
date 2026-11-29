-- =====================================================================
--  Essais des notifications et du rapport quotidien.
--
--  Ce qui compte : une notification naît d'un fait réel, pas d'un appel
--  d'interface ; elle n'est pas adressée à qui ne doit pas la voir ; et
--  le rapport se calcule sur les ventes réellement enregistrées.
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
  ('44444444-4444-4444-4444-444444444444', 'vendeuse@boutique.cd'),
  ('55555555-5555-5555-5555-555555555555', 'didier@boutique.cd')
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
insert into produits (organisation_id, nom, echelle, prix_vente)
select id, 'Huile de palme', 'volume', 30000 from organisations limit 1;
insert into articles (organisation_id, produit_id, taille, statut, cout)
select p.organisation_id, p.id, '1 kg', 'stock', 20000
  from produits p, generate_series(1, 5) where p.nom = 'Riz parfumé';
insert into articles (organisation_id, produit_id, taille, statut, cout)
select p.organisation_id, p.id, '1 L', 'stock', 12000
  from produits p, generate_series(1, 20) where p.nom = 'Huile de palme';
reset role;

do $$ declare org uuid; begin
  select id into org from organisations limit 1;
  perform inviter(org, 'vendeuse@boutique.cd', 'vendeur');
end $$;
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"vendeuse@boutique.cd"}', false);
select rejoindre_par_invitation();

-- =====================================================================
--  1. l'écart de caisse se signale tout seul
-- =====================================================================
do $$
declare org uuid; prod uuid;
begin
  select id into org from organisations limit 1;
  select id into prod from produits where nom = 'Huile de palme';

  perform essai('aucune notification au départ',
                (select count(*) from notifications) = 0);

  perform ouvrir_caisse('f0000000-0000-0000-0000-000000000001', org, 10000);
  perform enregistrer_vente('a1000000-0000-0000-0000-000000000001', org, prod,
                            null, '1 L', 2, 30000, 'Espèces', null);

  --  clôture juste : rien à signaler
  perform cloturer_caisse('c0000000-0000-0000-0000-000000000001',
                          caisse_ouverte(org),
                          jsonb_build_object('Espèces', 70000));
  perform essai('une clôture sans écart ne notifie rien',
                (select count(*) from notifications where type = 'ecart_caisse') = 0);

  --  clôture avec un manque
  perform ouvrir_caisse('f0000000-0000-0000-0000-000000000002', org, 10000);
  perform enregistrer_vente('a1000000-0000-0000-0000-000000000002', org, prod,
                            null, '1 L', 2, 30000, 'Espèces', null);
  perform cloturer_caisse('c0000000-0000-0000-0000-000000000002',
                          caisse_ouverte(org),
                          jsonb_build_object('Espèces', 65000),
                          'un billet manquait dans le tiroir');

  perform essai('un manque en caisse produit une notification',
                (select count(*) from notifications where type = 'ecart_caisse') = 1);
  perform essai('le titre dit qu''il s''agit d''un manque',
                (select titre from notifications where type = 'ecart_caisse') = 'Manque en caisse');
  perform essai('le montant de l''écart y figure',
                (select corps from notifications where type = 'ecart_caisse') like '%-5 000%'
             or (select corps from notifications where type = 'ecart_caisse') like '%-5000%');
  perform essai('le commentaire de la vendeuse est repris',
                (select corps from notifications where type = 'ecart_caisse')
                  like '%un billet manquait dans le tiroir%');
  perform essai('elle est adressée à ceux qui voient les coûts',
                (select destinataire from notifications where type = 'ecart_caisse') is null);
  --  les deux clôtures ont lieu dans la même transaction, donc le même
  --  horodatage : on somme plutôt que de trier.
  perform essai('l''écart conservé vaut bien -5 000',
                (select coalesce(sum(ecart), 0) from caisses
                  where cloturee_le is not null) = -5000);
end $$;

-- =====================================================================
--  2. qui voit quoi
-- =====================================================================
set role cli;
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  --  la vendeuse est le rôle courant : elle ne doit pas voir l'écart
  perform essai('la vendeuse ne voit pas l''écart de sa caisse',
                (select count(*) from notifications) = 0);
end $$;
reset role;

select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
set role cli;
do $$
begin
  perform essai('le patron voit l''écart',
                (select count(*) from notifications where type = 'ecart_caisse') = 1);
  perform essai('elle est non lue',
                (select count(*) from notifications where lu_le is null) >= 1);
end $$;
reset role;

-- =====================================================================
--  3. le stock qui tombe au seuil
-- =====================================================================
do $$
declare org uuid; prod uuid; avant integer;
begin
  select id into org from organisations limit 1;
  select id into prod from produits where nom = 'Riz parfumé';

  perform essai('le seuil par défaut est 2', seuil_stock_faible(org) = 2);
  avant := (select count(*) from notifications where type = 'stock_faible');

  --  5 en stock : on en vend 2, il en reste 3, au-dessus du seuil
  perform enregistrer_vente('a2000000-0000-0000-0000-000000000001', org, prod,
                            null, '1 kg', 2, 50000, 'Espèces', null);
  perform essai('au-dessus du seuil, rien n''est signalé',
                (select count(*) from notifications where type = 'stock_faible') = avant);

  --  il en reste 3 : on en vend 1, il en reste 2, soit le seuil
  perform enregistrer_vente('a2000000-0000-0000-0000-000000000002', org, prod,
                            null, '1 kg', 1, 50000, 'Espèces', null);
  perform essai('au seuil, l''alerte part',
                (select count(*) from notifications where type = 'stock_faible') = avant + 1);
  perform essai('le nom du produit est dans le titre',
                exists (select 1 from notifications where type = 'stock_faible'
                         and titre like 'Riz parfumé%'));
  perform essai('le reste est juste',
                exists (select 1 from notifications where type = 'stock_faible'
                         and (donnees ->> 'reste')::integer = 2));

  --  encore une vente au même niveau de stock ne redouble pas l'alerte
  perform enregistrer_vente('a2000000-0000-0000-0000-000000000003', org, prod,
                            null, '1 kg', 1, 50000, 'Espèces', null);
  perform essai('un reste différent produit une alerte distincte',
                (select count(*) from notifications where type = 'stock_faible') = avant + 2);
  --  toutes ces alertes naissent dans la même transaction, donc au même
  --  horodatage : on vérifie leur contenu, pas leur ordre.
  perform essai('une alerte dit qu''il n''en reste qu''un',
                exists (select 1 from notifications where type = 'stock_faible'
                         and (donnees ->> 'reste')::integer = 1));
end $$;

-- =====================================================================
--  4. le dédoublonnage du jour
-- =====================================================================
do $$
declare org uuid; n integer; a uuid; b uuid;
begin
  select id into org from organisations limit 1;
  n := (select count(*) from notifications);
  a := notifier(org, null, 'essai', 'Deux fois la même chose', 'corps');
  b := notifier(org, null, 'essai', 'Deux fois la même chose', 'corps');
  perform essai('la même notification n''est posée qu''une fois',
                (select count(*) from notifications) = n + 1);
  perform essai('et c''est bien la même ligne qui est rendue', a = b);
end $$;

-- =====================================================================
--  5. une vente annulée par quelqu'un d'autre
-- =====================================================================
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"vendeuse@boutique.cd"}', false);
do $$
declare org uuid; prod uuid;
begin
  select id into org from organisations limit 1;
  select id into prod from produits where nom = 'Huile de palme';
  perform enregistrer_vente('a3000000-0000-0000-0000-000000000001', org, prod,
                            null, '1 L', 1, 30000, 'Espèces', 'Mme Nkosi');
end $$;

select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  perform annuler_vente('b3000000-0000-0000-0000-000000000001', org,
                        'a3000000-0000-0000-0000-000000000001', 'erreur de saisie');

  perform essai('la vendeuse est prévenue de l''annulation',
                (select count(*) from notifications
                  where type = 'annulation'
                    and destinataire = '44444444-4444-4444-4444-444444444444') = 1);
  perform essai('le montant annulé y figure',
                (select corps from notifications where type = 'annulation') like '%30 000%'
             or (select corps from notifications where type = 'annulation') like '%30000%');

  --  une vente annulée par son auteur ne se notifie pas à lui-même
  perform enregistrer_vente('a3000000-0000-0000-0000-000000000002', org,
                            (select id from produits where nom = 'Huile de palme'),
                            null, '1 L', 1, 30000, 'Espèces', null);
  perform annuler_vente('b3000000-0000-0000-0000-000000000002', org,
                        'a3000000-0000-0000-0000-000000000002', 'doublon');
  perform essai('s''annuler soi-même ne se notifie pas',
                (select count(*) from notifications where type = 'annulation') = 1);
end $$;

-- =====================================================================
--  6. le rapport du jour
-- =====================================================================
do $$
declare org uuid; r jsonb; attendu numeric;
begin
  select id into org from organisations limit 1;
  r := rapport_jour(org);

  select coalesce(sum(prix), 0) into attendu from articles
   where organisation_id = org and statut = 'vendu'
     and supprime_le is null and date_vente = current_date;

  perform essai('le rapport compte les ventes du jour',
                (r ->> 'ventes')::integer =
                  (select count(*) from articles where organisation_id = org
                     and statut = 'vendu' and supprime_le is null
                     and date_vente = current_date));
  perform essai('le montant du rapport est celui des ventes',
                (r ->> 'montant')::numeric = attendu);
  perform essai('le détail par moyen de paiement est présent',
                (r -> 'par_canal') ? 'Espèces');
  perform essai('les clôtures du jour sont comptées',
                (r ->> 'caisses')::integer = 2);
  perform essai('l''écart cumulé du jour vaut -5 000',
                (r ->> 'ecart')::numeric = -5000);
  perform essai('le stock faible est compté',
                (r ->> 'stock_faible')::integer >= 1);

  --  un jour sans rien
  r := rapport_jour(org, current_date - 30);
  perform essai('un jour sans vente rapporte zéro', (r ->> 'ventes')::integer = 0);
end $$;

-- =====================================================================
--  7. le rapport du soir ne se pose que s'il y a matière
-- =====================================================================
do $$
declare org uuid; n integer; posés integer;
begin
  select id into org from organisations limit 1;
  n := (select count(*) from notifications where type = 'rapport');
  posés := poser_rapports();
  perform essai('le rapport du jour est posé', posés = 1);
  perform essai('et il apparaît en notification',
                (select count(*) from notifications where type = 'rapport') = n + 1);

  --  rejoué, il ne se dédouble pas
  perform poser_rapports();
  perform essai('rejouer la pose ne dédouble pas le rapport',
                (select count(*) from notifications where type = 'rapport') = n + 1);

  --  un jour vide ne produit rien
  perform essai('un jour sans activité ne pose aucun rapport',
                poser_rapports(current_date - 30) = 0);
end $$;

-- =====================================================================
--  8. marquer comme lu
-- =====================================================================
set role cli;
do $$
declare org uuid; n integer;
begin
  select id into org from organisations limit 1;
  n := (select count(*) from notifications where lu_le is null);
  perform essai('il reste des non lues', n > 0);
  perform essai('marquer tout lu en marque bien le compte', marquer_lu(org) = n);
  perform essai('plus rien n''est non lu',
                (select count(*) from notifications where lu_le is null) = 0);
end $$;
reset role;

-- =====================================================================
--  9. aucune vente n'a été retouchée par tout cela
-- =====================================================================
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  perform essai('les ventes restent vendues',
                (select count(*) from articles where organisation_id = org
                   and statut = 'vendu' and supprime_le is null) =
                (select count(*) from articles where organisation_id = org
                   and statut = 'vendu' and supprime_le is null
                   and date_vente = current_date));
  perform essai('aucun article supprimé',
                (select count(*) from articles where supprime_le is not null) = 0);
  perform essai('les écarts de caisse sont intacts',
                (select coalesce(sum(ecart), 0) from caisses
                  where cloturee_le is not null) = -5000);
end $$;

select 'essais notifications terminés' as resultat,
       (select count(*) from notifications) as notifications,
       (select count(*) from caisses) as caisses;
