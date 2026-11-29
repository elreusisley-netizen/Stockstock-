-- =====================================================================
--  Essais de comportement sur une base fraîchement installée.
--  Chaque bloc affiche « ok » ou lève une erreur qui arrête le script.
-- =====================================================================
\set ON_ERROR_STOP on

-- un rôle sans privilège de propriétaire : c'est le seul moyen de voir
-- les politiques d'isolation s'appliquer réellement
do $$ begin create role cli nologin; exception when duplicate_object then null; end $$;
grant usage on schema public, auth to cli;
grant select, insert, update, delete on all tables in schema public to cli;
grant usage, select on all sequences in schema public to cli;
grant execute on all functions in schema public, auth to cli;

-- trois comptes
insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'patron@client.fr'),
  ('22222222-2222-2222-2222-222222222222', 'vendeur@client.fr'),
  ('33333333-3333-3333-3333-333333333333', 'inconnu@ailleurs.fr')
on conflict (id) do nothing;

create or replace function essai(libelle text, reussi boolean)
returns void language plpgsql as $$
begin
  if reussi then raise notice 'ok    %', libelle;
  else raise exception 'ÉCHEC %', libelle; end if;
end $$;

-- ---------------------------------------------------------------------
--  1. le premier compte connecté devient propriétaire
-- ---------------------------------------------------------------------
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
select essai('le premier compte ouvre l''espace', creer_organisation('Boutique Durand') is not null);
select essai('il en est propriétaire',
             (select proprietaire from organisations limit 1) = '11111111-1111-1111-1111-111111111111');
select essai('il est administrateur',
             (select role from membres limit 1) = 'admin');

-- ---------------------------------------------------------------------
--  2. un inconnu ne peut pas créer d'espace
-- ---------------------------------------------------------------------
select set_config('test.uid', '33333333-3333-3333-3333-333333333333', false);
select set_config('test.jwt', '{"email":"inconnu@ailleurs.fr"}', false);
do $$
begin
  perform creer_organisation('Pirate');
  raise exception 'ÉCHEC un inconnu a pu créer un espace';
exception when others then
  if sqlerrm like '%Accès refusé%' then raise notice 'ok    un inconnu est refusé';
  else raise; end if;
end $$;
select essai('une seule organisation existe', (select count(*) from organisations) = 1);

-- ---------------------------------------------------------------------
--  3. invitation puis entrée du collaborateur
-- ---------------------------------------------------------------------
insert into invitations (organisation_id, email, role, cree_par)
select id, 'vendeur@client.fr', 'membre', proprietaire from organisations limit 1;

select set_config('test.uid', '22222222-2222-2222-2222-222222222222', false);
select set_config('test.jwt', '{"email":"vendeur@client.fr"}', false);
select essai('le collaborateur invité entre', rejoindre_par_invitation() is not null);
select essai('il est simple membre',
             (select role from membres where profil_id = '22222222-2222-2222-2222-222222222222') = 'membre');
select essai('l''invitation est consommée',
             (select count(*) from invitations where accepte_le is not null) = 1);
select essai('rejouer l''invitation ne donne rien', rejoindre_par_invitation() is null);

-- ---------------------------------------------------------------------
--  4. le propriétaire est intouchable
-- ---------------------------------------------------------------------
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
do $$
declare o uuid;
begin
  select id into o from organisations limit 1;
  begin
    perform retirer_membre(o, '11111111-1111-1111-1111-111111111111');
    raise exception 'ÉCHEC le propriétaire a pu être retiré';
  exception when others then
    if sqlerrm like '%propre accès%' or sqlerrm like '%propriétaire%'
      then raise notice 'ok    le propriétaire ne peut pas être retiré';
      else raise; end if;
  end;
  begin
    perform changer_role(o, '11111111-1111-1111-1111-111111111111', 'membre');
    raise exception 'ÉCHEC le propriétaire a pu être rétrogradé';
  exception when others then
    if sqlerrm like '%propre%' or sqlerrm like '%propriétaire%'
      then raise notice 'ok    le propriétaire reste administrateur';
      else raise; end if;
  end;
end $$;

-- un membre ne peut pas gérer les accès
do $$
declare o uuid;
begin
  select id into o from organisations limit 1;
  perform set_config('test.uid', '22222222-2222-2222-2222-222222222222', false);
  begin
    perform retirer_membre(o, '11111111-1111-1111-1111-111111111111');
    raise exception 'ÉCHEC un membre a pu gérer les accès';
  exception when others then
    if sqlerrm like '%administrateur%' then raise notice 'ok    un membre ne gère pas les accès';
    else raise; end if;
  end;
end $$;

-- ---------------------------------------------------------------------
--  5. catalogue, réglages, historique
-- ---------------------------------------------------------------------
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);

set role cli;
insert into produits (organisation_id, nom, echelle)
select id, 'Crème de jour', 'ml' from organisations limit 1;

insert into articles (organisation_id, produit_id, couleur, taille, statut, cout, date_achat)
select p.organisation_id, p.id, 'Nacré', '50 ml', 'stock', 12.50, current_date
from produits p limit 1;

insert into reglages (organisation_id, valeurs)
select id, '{"secteur":"cosmetique","configure":true,"devise":"€"}'::jsonb from organisations limit 1;
reset role;

select essai('un produit est créé', (select count(*) from produits) = 1);
select essai('un article est créé', (select count(*) from articles) = 1);
select essai('les deux axes sont enregistrés',
             (select couleur || ' / ' || taille from articles limit 1) = 'Nacré / 50 ml');
select essai('l''échelle libre est acceptée', (select echelle from produits limit 1) = 'ml');
select essai('les réglages sont lisibles',
             (select valeurs ->> 'secteur' from reglages limit 1) = 'cosmetique');
select essai('l''historique a enregistré les créations',
             (select count(*) from journal where action = 'creation') = 2);

update articles set prix = 29, statut = 'vendu', date_vente = current_date;
select essai('la vente est journalisée',
             (select count(*) from journal where action = 'modification') >= 1);
select essai('le diff contient le prix',
             (select count(*) from journal where action = 'modification' and diff ? 'prix') = 1);

-- une sortie sans motif doit être refusée
do $$
begin
  update articles set statut = 'sorti', motif = null;
  raise exception 'ÉCHEC une sortie sans motif est passée';
exception when check_violation then raise notice 'ok    une sortie exige un motif';
end $$;

-- ---------------------------------------------------------------------
--  6. sauvegarde
-- ---------------------------------------------------------------------
select essai('la sauvegarde s''exécute', faire_sauvegarde(null, 'manuelle') = 1);
select essai('elle contient le catalogue',
             (select jsonb_array_length(contenu -> 'produits') from sauvegardes limit 1) = 1);
select essai('elle contient les réglages',
             (select contenu -> 'reglages' ->> 'secteur' from sauvegardes limit 1) = 'cosmetique');

-- ---------------------------------------------------------------------
--  7. isolation : deux organisations ne se voient pas
--     (on ouvre l'instance pour pouvoir en créer une seconde)
-- ---------------------------------------------------------------------
update instance set ouverte = true;
select set_config('test.uid', '33333333-3333-3333-3333-333333333333', false);
select set_config('test.jwt', '{"email":"inconnu@ailleurs.fr"}', false);
select essai('en mode ouvert, un nouveau compte a son espace',
             creer_organisation('Autre maison') is not null);
select essai('deux organisations existent', (select count(*) from organisations) = 2);

set role cli;
select essai('le second ne voit aucun produit du premier',
             (select count(*) from produits) = 0);
select essai('le second ne voit aucun article du premier',
             (select count(*) from articles) = 0);
select essai('le second ne voit pas les réglages du premier',
             (select count(*) from reglages) = 0);
select essai('le second ne voit pas l''historique du premier',
             (select count(*) from journal) = 0);
select essai('le second ne voit pas les sauvegardes du premier',
             (select count(*) from sauvegardes) = 0);
select essai('le second ne voit qu''une organisation',
             (select count(*) from organisations) = 1);
reset role;

-- écriture croisée : le second essaie d'écrire dans l'espace du premier
do $$
declare cible uuid; pid uuid;
begin
  select o.id into cible from organisations o
   where o.proprietaire = '11111111-1111-1111-1111-111111111111';
  select id into pid from produits limit 1;
  set role cli;
  begin
    insert into produits (organisation_id, nom) values (cible, 'Intrusion');
    reset role;
    raise exception 'ÉCHEC écriture possible dans un autre espace';
  exception when insufficient_privilege then
    reset role;
    raise notice 'ok    écriture impossible dans un autre espace';
  end;
end $$;

select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
set role cli;
select essai('le premier retrouve bien ses données', (select count(*) from produits) = 1);
reset role;

-- ---------------------------------------------------------------------
--  8. photos : seul un membre peut écrire dans le dossier de son espace
-- ---------------------------------------------------------------------
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
do $$
declare mien uuid; autre uuid;
begin
  select id into mien from organisations where proprietaire = '11111111-1111-1111-1111-111111111111';
  select id into autre from organisations where id <> mien limit 1;
  perform essai('photo acceptée dans son propre dossier',
                photo_de_mon_organisation(mien::text || '/p1-abc.jpg'));
  perform essai('photo refusée dans le dossier d''un autre',
                not photo_de_mon_organisation(autre::text || '/p1-abc.jpg'));
  perform essai('chemin sans identifiant refusé',
                not photo_de_mon_organisation('libre/p1-abc.jpg'));
  perform essai('chemin vide refusé', not photo_de_mon_organisation(''));
end $$;

select essai('la colonne photo existe',
             (select count(*) from information_schema.columns
               where table_name = 'produits' and column_name = 'photo') = 1);
select essai('le seau photos est en place',
             (select count(*) from storage.buckets where id = 'photos') = 1);

drop function essai(text, boolean);
select 'essais terminés' as resultat;
