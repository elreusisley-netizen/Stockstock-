-- =====================================================================
--  Essais de la vente comme opération.
--  Les deux qui comptent : rejouer une vente ne vend pas deux fois, et
--  vendre plus que le stock échoue sans rien abîmer.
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

-- ------------------------------------------------- un patron, cinq articles
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
select creer_organisation('Boutique Kinshasa');

set role cli;
insert into produits (organisation_id, nom, echelle, prix_vente)
select id, 'Savon de Marseille', 'poids', 2500 from organisations limit 1;
insert into articles (organisation_id, produit_id, couleur, taille, statut, cout)
select p.organisation_id, p.id, 'Nature', '250 g', 'stock', 1200
from produits p, generate_series(1, 5);
reset role;
select essai('cinq articles en stock', (select count(*) from articles where statut = 'stock') = 5);

-- ---------------------------------------------- la vendeuse rejoint, puis vend
insert into invitations (organisation_id, email, role, cree_par)
select id, 'vendeuse@boutique.cd', 'vendeur'::role_membre, proprietaire from organisations limit 1;

select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"vendeuse@boutique.cd"}', false);
select essai('la vendeuse entre', rejoindre_par_invitation() is not null);

select essai('elle lit le prix au catalogue',
             (select prix_vente from produits_vendeur limit 1) = 2500);

do $$
declare org uuid; prod uuid; r jsonb;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;
  r := enregistrer_vente('aaaaaaaa-0000-0000-0000-000000000001', org, prod,
                         'Nature', '250 g', 2, 2500, 'Espèces', 'Cliente au comptoir');
  perform essai('la vente passe', (r ->> 'quantite')::int = 2);
  perform essai('le montant est juste', (r ->> 'montant')::numeric = 5000);
end $$;

select essai('il reste trois articles en stock',
             (select count(*) from articles where statut = 'stock') = 3);
select essai('deux articles sont vendus',
             (select count(*) from articles where statut = 'vendu') = 2);
select essai('le prix est inscrit sur les articles vendus',
             (select count(*) from articles where statut = 'vendu' and prix = 2500) = 2);
select essai('l''opération est enregistrée',
             (select count(*) from operations where type = 'vente') = 1);

-- -------------------------------- rejouer la même opération ne vend pas deux fois
do $$
declare org uuid; prod uuid; r jsonb;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;
  r := enregistrer_vente('aaaaaaaa-0000-0000-0000-000000000001', org, prod,
                         'Nature', '250 g', 2, 2500, 'Espèces', 'Cliente au comptoir');
  perform essai('le rejeu renvoie le même résultat', (r ->> 'quantite')::int = 2);
end $$;
select essai('le rejeu n''a rien vendu de plus',
             (select count(*) from articles where statut = 'stock') = 3);
select essai('une seule opération de vente existe',
             (select count(*) from operations where type = 'vente') = 1);

-- --------------------------------------------- vendre plus que le stock échoue
do $$
declare org uuid; prod uuid;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;
  begin
    perform enregistrer_vente('aaaaaaaa-0000-0000-0000-000000000002', org, prod,
                              'Nature', '250 g', 10, 2500, 'Espèces', null);
    raise exception 'ÉCHEC on a pu vendre plus que le stock';
  exception when others then
    if sqlerrm like '%Stock insuffisant%' then raise notice 'ok    vendre plus que le stock est refusé';
    else raise; end if;
  end;
end $$;
select essai('le stock est intact après le refus',
             (select count(*) from articles where statut = 'stock') = 3);
select essai('aucune opération fantôme',
             (select count(*) from operations) = 1);

-- ------------------------------------- la vendeuse ne peut pas annuler
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  begin
    perform annuler_vente('bbbbbbbb-0000-0000-0000-000000000001', org,
                          'aaaaaaaa-0000-0000-0000-000000000001', 'erreur');
    raise exception 'ÉCHEC une vendeuse a pu annuler une vente';
  exception when others then
    if sqlerrm like '%administrateur%' then raise notice 'ok    la vendeuse ne peut pas annuler';
    else raise; end if;
  end;
end $$;

-- ---------------------------------------- le patron annule, de façon traçable
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
do $$
declare org uuid; r jsonb;
begin
  select id into org from organisations limit 1;
  r := annuler_vente('bbbbbbbb-0000-0000-0000-000000000001', org,
                     'aaaaaaaa-0000-0000-0000-000000000001', 'erreur de saisie');
  perform essai('l''annulation remet deux articles', (r ->> 'remis')::int = 2);
end $$;
select essai('les cinq articles sont de nouveau en stock',
             (select count(*) from articles where statut = 'stock') = 5);
select essai('la vente n''a pas été effacée',
             (select count(*) from operations where type = 'vente') = 1);
select essai('l''annulation laisse sa trace',
             (select count(*) from operations where type = 'annulation') = 1);
select essai('le motif est conservé',
             (select charge ->> 'motif' from operations where type = 'annulation') = 'erreur de saisie');

-- -------------------------------------------- annuler deux fois est refusé
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  begin
    perform annuler_vente('bbbbbbbb-0000-0000-0000-000000000002', org,
                          'aaaaaaaa-0000-0000-0000-000000000001', 'encore');
    raise exception 'ÉCHEC double annulation acceptée';
  exception when others then
    if sqlerrm like '%déjà été annulée%' then raise notice 'ok    une vente ne s''annule pas deux fois';
    else raise; end if;
  end;
end $$;

-- ------------------------ et la vendeuse ne voit toujours aucun coût
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
set role cli;
select essai('la table articles lui reste fermée', (select count(*) from articles) = 0);
select essai('elle voit les cinq articles par la vue',
             (select count(*) from articles_vendeur) = 5);
reset role;

-- ------------------- elle ne lit que ses propres opérations
set role cli;
select essai('elle voit sa propre vente',
             (select count(*) from operations where auteur = '44444444-4444-4444-4444-444444444444') = 1);
select essai('elle ne voit pas l''annulation faite par le patron',
             (select count(*) from operations where type = 'annulation') = 0);
select essai('elle ne voit qu''une opération en tout',
             (select count(*) from operations) = 1);
reset role;

select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
set role cli;
select essai('le patron voit les deux opérations',
             (select count(*) from operations) = 2);
reset role;

drop function essai(text, boolean);
select 'essais de vente terminés' as resultat;
