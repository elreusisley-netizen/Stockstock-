-- =====================================================================
--  Essais du cloisonnement entre boutiques.
--  Le point décisif : une vendeuse de Kinshasa ne doit ni voir ni
--  pouvoir vendre le stock de Brazzaville.
--  Et, tout aussi important : une entreprise sans boutique doit
--  continuer de fonctionner exactement comme avant.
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
  ('44444444-4444-4444-4444-444444444444', 'kin@boutique.cd'),
  ('66666666-6666-6666-6666-666666666666', 'braz@boutique.cd')
on conflict (id) do nothing;

create or replace function essai(libelle text, reussi boolean)
returns void language plpgsql as $$
begin
  if reussi then raise notice 'ok    %', libelle;
  else raise exception 'ÉCHEC %', libelle; end if;
end $$;

-- ------------------------------------------- une entreprise, du stock
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
select creer_organisation('Maison Centrale');
set role cli;
insert into produits (organisation_id, nom, echelle, prix_vente)
select id, 'Riz parfumé', 'poids', 3000 from organisations limit 1;
insert into articles (organisation_id, produit_id, taille, statut, cout)
select p.organisation_id, p.id, '1 kg', 'stock', 1500 from produits p, generate_series(1, 6);
reset role;

-- ------------------------------ avant toute boutique : rien ne change
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"kin@boutique.cd"}', false);
do $$ declare org uuid; begin
  select id into org from organisations limit 1;
  perform set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
  perform inviter(org, 'kin@boutique.cd', 'vendeur');
  perform inviter(org, 'braz@boutique.cd', 'vendeur');
end $$;
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"kin@boutique.cd"}', false);
select essai('la vendeuse de Kinshasa entre', rejoindre_par_invitation() is not null);
set role cli;
select essai('sans boutique, elle voit tout le stock',
             (select count(*) from articles_vendeur) = 6);
reset role;

-- --------------------------------------------- deux boutiques, du stock
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
set role cli;
insert into boutiques (organisation_id, nom) select id, 'Kinshasa' from organisations limit 1;
insert into boutiques (organisation_id, nom) select id, 'Brazzaville' from organisations limit 1;
reset role;
select essai('deux boutiques existent', (select count(*) from boutiques) = 2);

-- on range le stock existant dans Kinshasa, puis on en ajoute à Brazzaville
do $$ declare org uuid; kin uuid; braz uuid; n integer; prod uuid; begin
  select id into org from organisations limit 1;
  select id into kin from boutiques where nom = 'Kinshasa';
  select id into braz from boutiques where nom = 'Brazzaville';
  select id into prod from produits limit 1;
  n := ranger_stock_sans_boutique(org, kin);
  perform essai('les six articles rejoignent Kinshasa', n = 6);
  insert into articles (organisation_id, produit_id, taille, statut, cout, boutique_id)
  select org, prod, '1 kg', 'stock', 1500, braz from generate_series(1, 4);
  perform affecter_boutique(org, '44444444-4444-4444-4444-444444444444', kin);
end $$;
select essai('dix articles au total', (select count(*) from articles) = 10);

-- ----------------------------------- la vendeuse de Kinshasa, cloisonnée
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
set role cli;
select essai('elle ne voit que les six de Kinshasa',
             (select count(*) from articles_vendeur) = 6);
select essai('aucun article de Brazzaville dans sa vue',
             (select count(*) from articles_vendeur av
               join boutiques b on b.id = av.boutique_id where b.nom = 'Brazzaville') = 0);
reset role;

-- elle ne peut pas vendre le stock de l'autre boutique, même en le demandant
do $$
declare org uuid; prod uuid; braz uuid; r jsonb;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;
  select id into braz from boutiques where nom = 'Brazzaville';
  -- elle demande explicitement Brazzaville : sa propre boutique l'emporte
  r := enregistrer_vente('eeeeeeee-0000-0000-0000-000000000001', org, prod,
                         null, '1 kg', 2, 3000, 'Espèces', null, braz);
  perform essai('sa vente part bien de SA boutique',
                (r ->> 'boutique')::uuid = (select id from boutiques where nom = 'Kinshasa'));
end $$;
select essai('Kinshasa est descendue à quatre',
             (select count(*) from articles a join boutiques b on b.id = a.boutique_id
               where b.nom = 'Kinshasa' and a.statut = 'stock') = 4);
select essai('Brazzaville est intacte',
             (select count(*) from articles a join boutiques b on b.id = a.boutique_id
               where b.nom = 'Brazzaville' and a.statut = 'stock') = 4);

-- et elle ne peut pas vider une boutique qui n'est pas la sienne
do $$
declare org uuid; prod uuid;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;
  begin
    perform enregistrer_vente('eeeeeeee-0000-0000-0000-000000000002', org, prod,
                              null, '1 kg', 5, 3000, 'Espèces', null, null);
    raise exception 'ÉCHEC elle a vendu au-delà de sa boutique';
  exception when others then
    if sqlerrm like '%Stock insuffisant%' then
      raise notice 'ok    elle ne peut pas puiser dans l''autre boutique';
    else raise; end if;
  end;
end $$;

-- ------------------------------------ la vendeuse de Brazzaville
select set_config('test.uid', '66666666-6666-6666-6666-666666666666', false);
select set_config('test.jwt', '{"email":"braz@boutique.cd"}', false);
select essai('la vendeuse de Brazzaville entre', rejoindre_par_invitation() is not null);
do $$ declare org uuid; braz uuid; begin
  select id into org from organisations limit 1;
  select id into braz from boutiques where nom = 'Brazzaville';
  perform set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
  perform affecter_boutique(org, '66666666-6666-6666-6666-666666666666', braz);
end $$;
select set_config('test.uid', '66666666-6666-6666-6666-666666666666', false);
set role cli;
select essai('elle ne voit que les quatre de Brazzaville',
             (select count(*) from articles_vendeur) = 4);
reset role;

-- ----------------------------------------- l'administrateur voit tout
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
set role cli;
select essai('le patron voit les dix articles', (select count(*) from articles) = 10);
select essai('le patron voit les deux boutiques', (select count(*) from boutiques) = 2);
reset role;

-- --------------------------- une vendeuse ne crée pas de boutique
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
do $$ declare org uuid; begin
  select id into org from organisations limit 1;
  set role cli;
  begin
    insert into boutiques (organisation_id, nom) values (org, 'Ma boutique à moi');
    reset role;
    raise exception 'ÉCHEC une vendeuse a créé une boutique';
  exception when insufficient_privilege then
    reset role;
    raise notice 'ok    une vendeuse ne peut pas créer de boutique';
  end;
end $$;

do $$ declare org uuid; braz uuid; begin
  select id into org from organisations limit 1;
  select id into braz from boutiques where nom = 'Brazzaville';
  begin
    perform affecter_boutique(org, '44444444-4444-4444-4444-444444444444', braz);
    raise exception 'ÉCHEC une vendeuse s''est rattachée ailleurs';
  exception when others then
    if sqlerrm like '%administrateur%' then
      raise notice 'ok    une vendeuse ne se rattache pas elle-même';
    else raise; end if;
  end;
end $$;

drop function essai(text, boolean);
select 'essais de boutiques terminés' as resultat;
