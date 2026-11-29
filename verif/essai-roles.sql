-- =====================================================================
--  Essais du rôle vendeur.
--  Le seul qui compte vraiment : une vendeuse qui interroge la table
--  articles directement, comme le ferait n'importe qui avec la clé
--  publique et un terminal, ne doit rien obtenir.
-- =====================================================================
\set ON_ERROR_STOP on

do $$ begin create role cli nologin; exception when duplicate_object then null; end $$;
grant usage on schema public, auth to cli;
grant select, insert, update, delete on all tables in schema public to cli;
grant usage, select on all sequences in schema public to cli;
grant execute on all functions in schema public, auth to cli;
grant select on articles_vendeur to cli;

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

-- --------------------------------------------- mise en place : un patron
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
select creer_organisation('Boutique Centrale');

set role cli;
insert into produits (organisation_id, nom, echelle)
select id, 'Savon de Marseille', 'poids' from organisations limit 1;
insert into articles (organisation_id, produit_id, couleur, taille, statut, cout, prix)
select p.organisation_id, p.id, 'Nature', '250 g', 'stock', 1200, 2500 from produits p;
insert into articles (organisation_id, produit_id, couleur, taille, statut, cout, prix)
select p.organisation_id, p.id, 'Nature', '500 g', 'stock', 2000, 4000 from produits p;
reset role;

select essai('deux articles en place', (select count(*) from articles) = 2);

-- ------------------------------------------- la vendeuse rejoint l'espace
insert into invitations (organisation_id, email, role, cree_par)
select id, 'vendeuse@boutique.cd', 'vendeur'::role_membre, proprietaire from organisations limit 1;

select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"vendeuse@boutique.cd"}', false);
select essai('la vendeuse entre par invitation', rejoindre_par_invitation() is not null);
select essai('son rôle est bien vendeur',
             (select role::text from membres
               where profil_id = '44444444-4444-4444-4444-444444444444') = 'vendeur');
select essai('est_vendeur la reconnaît',
             est_vendeur((select id from organisations limit 1)));
select essai('elle ne voit pas les coûts',
             not voit_les_couts((select id from organisations limit 1)));

-- ------------------------------------- le mur : lecture directe refusée
set role cli;
select essai('la table articles ne lui rend AUCUNE ligne',
             (select count(*) from articles) = 0);
select essai('le journal ne lui rend aucune ligne',
             (select count(*) from journal) = 0);
select essai('les sauvegardes ne lui rendent aucune ligne',
             (select count(*) from sauvegardes) = 0);

-- ------------------------------------- ce qu'elle peut lire : la vue
select essai('la vue lui rend bien les deux articles',
             (select count(*) from articles_vendeur) = 2);
select essai('elle y voit le prix de vente',
             (select sum(prix) from articles_vendeur) = 6500);
reset role;

do $$
declare n integer;
begin
  set role cli;
  begin
    execute 'select cout from articles_vendeur limit 1' into n;
    reset role;
    raise exception 'ÉCHEC la colonne cout est accessible par la vue';
  exception when undefined_column then
    reset role;
    raise notice 'ok    la colonne cout n''existe pas dans la vue';
  end;
end $$;

do $$
begin
  set role cli;
  begin
    execute 'select frais_achat from articles_vendeur limit 1';
    reset role;
    raise exception 'ÉCHEC frais_achat est accessible par la vue';
  exception when undefined_column then
    reset role;
    raise notice 'ok    frais_achat n''existe pas dans la vue';
  end;
end $$;

-- --------------------------------------- écriture directe refusée aussi
set role cli;
update articles set prix = 99999;
select essai('elle ne peut pas modifier un article',
             (select count(*) from articles_vendeur where prix = 99999) = 0);
reset role;

-- ------------------------- le patron, lui, garde tout
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
set role cli;
select essai('le patron lit toujours la table articles',
             (select count(*) from articles) = 2);
select essai('le patron voit les coûts',
             (select sum(cout) from articles) = 3200);
select essai('le patron lit aussi la vue',
             (select count(*) from articles_vendeur) = 2);
reset role;
select essai('voit_les_couts est vrai pour le patron',
             voit_les_couts((select id from organisations limit 1)));

-- ------------------- isolation : la vue ne traverse pas les entreprises
update instance set ouverte = true;
insert into auth.users (id, email)
values ('55555555-5555-5555-5555-555555555555', 'ailleurs@autre.fr')
on conflict (id) do nothing;
select set_config('test.uid', '55555555-5555-5555-5555-555555555555', false);
select set_config('test.jwt', '{"email":"ailleurs@autre.fr"}', false);
select creer_organisation('Autre maison');
set role cli;
select essai('un tiers ne voit rien dans la vue',
             (select count(*) from articles_vendeur) = 0);
reset role;

drop function essai(text, boolean);
select 'essais de rôles terminés' as resultat;
