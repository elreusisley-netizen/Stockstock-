-- =====================================================================
--  Essais de la gestion d'équipe.
--  Le point qui compte : désactiver un compte doit réellement lui
--  fermer la porte, pas seulement le griser dans une liste.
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
  ('22222222-2222-2222-2222-222222222222', 'admin@client.fr'),
  ('44444444-4444-4444-4444-444444444444', 'vendeuse@boutique.cd')
on conflict (id) do nothing;

create or replace function essai(libelle text, reussi boolean)
returns void language plpgsql as $$
begin
  if reussi then raise notice 'ok    %', libelle;
  else raise exception 'ÉCHEC %', libelle; end if;
end $$;

-- ------------------------------------------------------------- le patron
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
select creer_organisation('Boutique Centrale');
set role cli;
insert into produits (organisation_id, nom, echelle, prix_vente)
select id, 'Riz parfumé', 'poids', 3000 from organisations limit 1;
insert into articles (organisation_id, produit_id, taille, statut, cout)
select p.organisation_id, p.id, '1 kg', 'stock', 1500 from produits p, generate_series(1, 4);
reset role;

-- -------------------------------------------------- inviter avec un rôle
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  perform inviter(org, 'Vendeuse@Boutique.CD ', 'vendeur');
  perform essai('invitation créée avec le rôle vendeur',
    (select role::text from invitations where email = 'vendeuse@boutique.cd') = 'vendeur');
  perform essai('l''adresse est normalisée',
    (select count(*) from invitations where email = 'vendeuse@boutique.cd') = 1);

  begin
    perform inviter(org, 'pas-une-adresse', 'membre');
    raise exception 'ÉCHEC adresse invalide acceptée';
  exception when others then
    if sqlerrm like '%invalide%' then raise notice 'ok    une adresse invalide est refusée';
    else raise; end if;
  end;

  begin
    perform inviter(org, 'x@y.fr', 'patron');
    raise exception 'ÉCHEC rôle inventé accepté';
  exception when others then
    if sqlerrm like '%Rôle inconnu%' then raise notice 'ok    un rôle inventé est refusé';
    else raise; end if;
  end;
end $$;

-- ---------------------------------------------------- la vendeuse entre
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"vendeuse@boutique.cd"}', false);
select essai('elle rejoint l''espace', rejoindre_par_invitation() is not null);
select essai('avec le rôle vendeur',
  (select role::text from membres where profil_id = '44444444-4444-4444-4444-444444444444') = 'vendeur');
select essai('et elle est active',
  (select actif from membres where profil_id = '44444444-4444-4444-4444-444444444444'));

set role cli;
select essai('elle voit les quatre articles par la vue',
             (select count(*) from articles_vendeur) = 4);
reset role;

select noter_connexion();
select essai('sa dernière connexion est notée',
  (select derniere_connexion from profils
    where id = '44444444-4444-4444-4444-444444444444') is not null);

-- ------------------------------------------- le patron la désactive
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  perform definir_actif(org, '44444444-4444-4444-4444-444444444444', false);
end $$;
select essai('elle est marquée inactive',
  (select actif from membres where profil_id = '44444444-4444-4444-4444-444444444444') = false);
select essai('la date de désactivation est notée',
  (select desactive_le from membres
    where profil_id = '44444444-4444-4444-4444-444444444444') is not null);

-- --------------------- et la porte se referme réellement, pas à l'écran
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select essai('elle n''est plus membre aux yeux de la base',
             not est_membre((select id from organisations limit 1)));
set role cli;
select essai('la vue ne lui rend plus rien', (select count(*) from articles_vendeur) = 0);
select essai('le catalogue ne lui rend plus rien', (select count(*) from produits_vendeur) = 0);
select essai('elle ne voit plus son organisation', (select count(*) from organisations) = 0);
reset role;

do $$
declare org uuid; prod uuid;
begin
  select id into org from organisations limit 1;
  select id into prod from produits limit 1;
  begin
    perform enregistrer_vente('dddddddd-0000-0000-0000-000000000001', org, prod,
                              null, '1 kg', 1, 3000, 'Espèces', null);
    raise exception 'ÉCHEC un compte désactivé a pu vendre';
  exception when others then
    if sqlerrm like '%Accès refusé%' then raise notice 'ok    un compte désactivé ne peut plus vendre';
    else raise; end if;
  end;
end $$;

-- ------------------------------------------------------- réactivation
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  perform definir_actif(org, '44444444-4444-4444-4444-444444444444', true);
end $$;
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select essai('réactivée, elle redevient membre',
             est_membre((select id from organisations limit 1)));
set role cli;
select essai('et elle revoit ses quatre articles', (select count(*) from articles_vendeur) = 4);
reset role;

-- ----------------------------------------- ce qu'on ne peut pas faire
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  begin
    perform definir_actif(org, '11111111-1111-1111-1111-111111111111', false);
    raise exception 'ÉCHEC le patron s''est désactivé lui-même';
  exception when others then
    if sqlerrm like '%propre compte%' then raise notice 'ok    on ne se désactive pas soi-même';
    else raise; end if;
  end;
end $$;

do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  perform changer_role(org, '44444444-4444-4444-4444-444444444444', 'admin');
  perform essai('le patron peut promouvoir une vendeuse',
    (select role::text from membres where profil_id = '44444444-4444-4444-4444-444444444444') = 'admin');
  perform changer_role(org, '44444444-4444-4444-4444-444444444444', 'vendeur');
  perform essai('et la rétrograder',
    (select role::text from membres where profil_id = '44444444-4444-4444-4444-444444444444') = 'vendeur');
end $$;

-- une vendeuse ne gère pas les accès
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  begin
    perform definir_actif(org, '11111111-1111-1111-1111-111111111111', false);
    raise exception 'ÉCHEC une vendeuse a pu désactiver le patron';
  exception when others then
    if sqlerrm like '%administrateur%' then raise notice 'ok    une vendeuse ne gère pas les accès';
    else raise; end if;
  end;
  begin
    perform inviter(org, 'complice@ailleurs.fr', 'admin');
    raise exception 'ÉCHEC une vendeuse a pu inviter';
  exception when others then
    if sqlerrm like '%administrateur%' then raise notice 'ok    une vendeuse ne peut pas inviter';
    else raise; end if;
  end;
end $$;

drop function essai(text, boolean);
select 'essais d''équipe terminés' as resultat;
