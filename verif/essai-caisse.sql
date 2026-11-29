-- =====================================================================
--  Essais de la caisse.
--  Le point qui compte : le montant théorique vient des ventes réelles,
--  l'écart est conservé tel quel, et aucune vente n'est retouchée pour
--  le faire disparaître.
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
insert into articles (organisation_id, produit_id, taille, statut, cout)
select p.organisation_id, p.id, '1 kg', 'stock', 20000 from produits p, generate_series(1, 10);
reset role;
do $$ declare org uuid; begin
  select id into org from organisations limit 1;
  perform inviter(org, 'vendeuse@boutique.cd', 'vendeur');
end $$;
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"vendeuse@boutique.cd"}', false);
select rejoindre_par_invitation();

-- ----------------------------------------------- ouvrir la caisse
do $$
declare org uuid; r jsonb;
begin
  select id into org from organisations limit 1;
  perform essai('aucune caisse ouverte au départ', caisse_ouverte(org) is null);
  r := ouvrir_caisse('f0000000-0000-0000-0000-000000000001', org, 20000);
  perform essai('la caisse s''ouvre', (r ->> 'caisse') is not null);
  perform essai('elle est bien ouverte', caisse_ouverte(org) is not null);
  perform essai('le fond initial est noté',
                (select fond_initial from caisses limit 1) = 20000);

  begin
    perform ouvrir_caisse('f0000000-0000-0000-0000-000000000002', org, 5000);
    raise exception 'ÉCHEC deux caisses ouvertes en même temps';
  exception when others then
    if sqlerrm like '%déjà ouverte%' then raise notice 'ok    on n''ouvre pas deux caisses à la fois';
    else raise; end if;
  end;

  -- rejouer l'ouverture ne crée pas de seconde caisse
  r := ouvrir_caisse('f0000000-0000-0000-0000-000000000001', org, 20000);
  perform essai('rejouer l''ouverture est sans effet', (select count(*) from caisses) = 1);
end $$;

-- ------------------------------------- trois ventes, deux moyens de paiement
do $$
declare org uuid; prod uuid;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;
  perform enregistrer_vente('a1000000-0000-0000-0000-000000000001', org, prod,
                            null, '1 kg', 2, 50000, 'Espèces', null);
  perform enregistrer_vente('a1000000-0000-0000-0000-000000000002', org, prod,
                            null, '1 kg', 1, 50000, 'Espèces', null);
  perform enregistrer_vente('a1000000-0000-0000-0000-000000000003', org, prod,
                            null, '1 kg', 3, 50000, 'Mobile Money', null);
end $$;

select essai('les trois ventes sont rattachées à la caisse',
             (select count(*) from operations where type = 'vente' and caisse_id is not null) = 3);

do $$
declare th jsonb; c uuid;
begin
  select id into c from caisses limit 1;
  th := theorique_caisse(c);
  perform essai('théorique espèces = 150 000', (th ->> 'Espèces')::numeric = 150000);
  perform essai('théorique mobile money = 150 000', (th ->> 'Mobile Money')::numeric = 150000);
end $$;

-- ------------------------------- clôture avec un manque de 10 000 en espèces
do $$
declare org uuid; c uuid; r jsonb;
begin
  select id into org from organisations limit 1;
  select id into c from caisses limit 1;
  -- attendu : 150 000 espèces + 20 000 de fond = 170 000, elle n'en a que 160 000
  r := cloturer_caisse('c0000000-0000-0000-0000-000000000001', c,
                       '{"Espèces": 160000, "Mobile Money": 150000}'::jsonb,
                       'Il manque 10 000, peut-être un rendu de monnaie');
  perform essai('le théorique inclut le fond initial', (r ->> 'theorique')::numeric = 320000);
  perform essai('le compté est juste', (r ->> 'compte')::numeric = 310000);
  perform essai('l''écart est de -10 000', (r ->> 'ecart')::numeric = -10000);
end $$;

select essai('la caisse est clôturée',
             (select cloturee_le from caisses limit 1) is not null);
select essai('le commentaire est conservé',
             (select commentaire from caisses limit 1) like '%rendu de monnaie%');
select essai('le détail théorique est conservé',
             (select (theorique ->> 'Espèces')::numeric from caisses limit 1) = 150000);

-- ---------- la règle absolue : aucune vente n'a été retouchée
select essai('les six articles vendus le sont toujours',
             (select count(*) from articles where statut = 'vendu') = 6);
select essai('le chiffre des ventes n''a pas bougé',
             (select sum((resultat ->> 'montant')::numeric) from operations where type = 'vente') = 300000);
select essai('aucune vente supprimée',
             (select count(*) from operations where type = 'vente') = 3);

-- ---------------------------------------- on ne clôture pas deux fois
do $$
declare c uuid;
begin
  select id into c from caisses limit 1;
  begin
    perform cloturer_caisse('c0000000-0000-0000-0000-000000000002', c,
                            '{"Espèces": 170000}'::jsonb, null);
    raise exception 'ÉCHEC double clôture acceptée';
  exception when others then
    if sqlerrm like '%déjà clôturée%' then raise notice 'ok    une caisse ne se clôture pas deux fois';
    else raise; end if;
  end;
end $$;

-- -------------------------- après clôture, on peut rouvrir une caisse
do $$
declare org uuid; r jsonb;
begin
  select id into org from organisations limit 1;
  perform essai('plus de caisse ouverte', caisse_ouverte(org) is null);
  r := ouvrir_caisse('f0000000-0000-0000-0000-000000000003', org, 0);
  perform essai('on peut rouvrir le lendemain', (r ->> 'caisse') is not null);
  perform essai('deux caisses dans l''historique', (select count(*) from caisses) = 2);
end $$;

-- ------------------------------- l'écart est visible par l'administrateur
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
set role cli;
select essai('le patron voit les deux caisses', (select count(*) from caisses) = 2);
select essai('le patron voit l''écart',
             (select ecart from caisses where ecart is not null) = -10000);
reset role;

-- --------------- une vendeuse ne voit pas la caisse d'une autre
insert into auth.users (id, email) values
  ('77777777-7777-7777-7777-777777777777', 'autre@boutique.cd') on conflict (id) do nothing;
do $$ declare org uuid; begin
  select id into org from organisations limit 1;
  perform inviter(org, 'autre@boutique.cd', 'vendeur');
end $$;
select set_config('test.uid', '77777777-7777-7777-7777-777777777777', false);
select set_config('test.jwt', '{"email":"autre@boutique.cd"}', false);
select rejoindre_par_invitation();
set role cli;
select essai('une autre vendeuse ne voit aucune caisse', (select count(*) from caisses) = 0);
reset role;

drop function essai(text, boolean);
select 'essais de caisse terminés' as resultat;
